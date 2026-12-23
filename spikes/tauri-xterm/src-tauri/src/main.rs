#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod mem;
mod tmux;

use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tauri::ipc::{Channel, InvokeResponseBody};
use tauri::{AppHandle, Manager, RunEvent, State};
use tokio::sync::Mutex;

struct AppState {
    cfg: tmux::Config,
    conn: Mutex<Option<Arc<tmux::Conn>>>,
    push: Push,
    timer_1ms: bool,
}

/// Push strategy (`IMUX_SPIKE_PUSH`).
#[derive(Clone, Copy, PartialEq)]
enum Push {
    /// Default, and what the real implementation will use: push as soon as there is data and no batch in flight,
    /// then push the next batch once xterm has written this one and acked. When idle, an echo waits for no timer;
    /// when busy, the batch size grows with the frontend's processing time, which amounts to batching per frame.
    SelfClock,
    /// The prototype's original "push every 8 ms", kept only as a control: the default Windows timer resolution is
    /// about 15.6 ms, so this loop (even at 1 ms) really ticks about every 15.6 ms (measured 2026-10-30, see README).
    Tick,
}

impl Push {
    fn from_env() -> Push {
        match std::env::var("IMUX_SPIKE_PUSH").as_deref() {
            Ok("tick") => Push::Tick,
            _ => Push::SelfClock,
        }
    }
    fn name(self) -> &'static str {
        match self {
            Push::SelfClock => "selfclock",
            Push::Tick => "tick8ms",
        }
    }
}

/// Push anyway when a batch in flight has gone unacked for this long: a lost ack (frontend reload, failed invoke)
/// must not stop pushing forever.
const ACK_GRACE: Duration = Duration::from_millis(250);

fn spawn_flusher(push: Push, conn: Arc<tmux::Conn>, out: Arc<tmux::OutBuf>, channel: Channel<InvokeResponseBody>) {
    // Exit once the connection was dropped (this is the only strong reference left) or closed.
    let gone = |c: &Arc<tmux::Conn>| Arc::strong_count(c) == 1 || c.is_closed();
    let counter = out.clone();
    let send = move |bytes: Vec<u8>| {
        counter.in_flight.fetch_add(bytes.len() as u64, Ordering::Relaxed);
        channel.send(InvokeResponseBody::Raw(bytes)).is_ok()
    };
    tauri::async_runtime::spawn(async move {
        match push {
            Push::Tick => {
                let mut tick = tokio::time::interval(Duration::from_millis(8));
                tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                loop {
                    tick.tick().await;
                    let bytes = out.take();
                    if bytes.is_empty() {
                        if gone(&conn) {
                            break;
                        }
                        continue;
                    }
                    if !send(bytes) {
                        break;
                    }
                }
            }
            Push::SelfClock => {
                let mut sent_at = Instant::now();
                loop {
                    let idle = out.in_flight.load(Ordering::Relaxed) == 0;
                    if !out.is_empty() && (idle || sent_at.elapsed() > ACK_GRACE) {
                        sent_at = Instant::now();
                        if !send(out.take()) {
                            break;
                        }
                        continue;
                    }
                    if gone(&conn) {
                        break;
                    }
                    // New data, or everything in flight acked, wakes this up; the timeout only serves to check that
                    // the connection is still there, and ACK_GRACE.
                    let _ = tokio::time::timeout(ACK_GRACE, out.wake.notified()).await;
                }
            }
        }
    });
}

#[derive(serde::Serialize)]
struct ConnectInfo {
    target: String,
    session: String,
    window: String,
    pane: String,
    autobench: bool,
    push: &'static str,
    timer_1ms: bool,
    /// When the frontend acks (`IMUX_SPIKE_ACK`): `write` = as soon as xterm has written; `frame` = collected until
    /// the next frame, which with self-clocking means at most one batch per pane per frame.
    ack: String,
    /// With `IMUX_SPIKE_MULTIPANE=1` the benchmark ends with 4 panes producing output at once (off by default: the
    /// first version has no split panes).
    multipane: bool,
}

#[tauri::command]
async fn connect(
    state: State<'_, AppState>,
    on_output: Channel<InvokeResponseBody>,
    cols: u16,
    rows: u16,
) -> Result<ConnectInfo, String> {
    let cfg = &state.cfg;
    tmux::log(&format!("connect {} {cols}x{rows}", cfg.describe()));
    cfg.bootstrap(cols, rows).await.inspect_err(|e| tmux::log(&format!("bootstrap failed: {e}")))?;
    let conn = tmux::Conn::connect(cfg).await.inspect_err(|e| tmux::log(&format!("attach failed: {e}")))?;
    // Register before anything else: the frontend acks as soon as the restored snapshot reaches it, and if we
    // register too late that ack is swallowed by "not connected yet" and in_flight stays too high forever
    // (a bug in the first version).
    *state.conn.lock().await = Some(conn.clone());
    tmux::log("attached");

    // Accumulated output goes to the frontend as one binary chunk instead of one IPC call per %output line.
    spawn_flusher(state.push, conn.clone(), conn.out.clone(), on_output);

    let (window, pane) = conn.setup(&cfg.session).await.inspect_err(|e| tmux::log(&format!("setup failed: {e}")))?;
    conn.resize(cols, rows).await.inspect_err(|e| tmux::log(&format!("resize failed: {e}")))?;
    conn.restore().await.inspect_err(|e| tmux::log(&format!("restore failed: {e}")))?;
    tmux::log(&format!("ready {window} {pane}"));
    Ok(ConnectInfo {
        target: cfg.describe(),
        session: cfg.session.clone(),
        window,
        pane,
        autobench: cfg.autobench,
        push: state.push.name(),
        timer_1ms: state.timer_1ms,
        ack: std::env::var("IMUX_SPIKE_ACK").unwrap_or_else(|_| "write".into()),
        multipane: std::env::var("IMUX_SPIKE_MULTIPANE").as_deref() == Ok("1"),
    })
}

async fn current(state: &State<'_, AppState>) -> Result<Arc<tmux::Conn>, String> {
    state.conn.lock().await.clone().ok_or_else(|| "not connected yet".to_string())
}

#[tauri::command]
async fn send_input(state: State<'_, AppState>, data: String, pane: Option<u32>) -> Result<(), String> {
    current(&state).await?.send_input(pane, data.as_bytes()).await
}

#[tauri::command]
async fn bench_open_panes(state: State<'_, AppState>, n: u32) -> Result<Vec<u32>, String> {
    current(&state).await?.open_bench_panes(&state.cfg.session, &state.cfg.shell, n).await
}

#[tauri::command]
async fn subscribe_pane(
    state: State<'_, AppState>,
    pane: u32,
    on_output: Channel<InvokeResponseBody>,
) -> Result<(), String> {
    let conn = current(&state).await?;
    let out = conn.subscribe(pane);
    spawn_flusher(state.push, conn, out, on_output);
    Ok(())
}

#[tauri::command]
async fn bench_close_panes(state: State<'_, AppState>) -> Result<(), String> {
    current(&state).await?.close_bench_panes().await;
    Ok(())
}

#[tauri::command]
async fn resize(state: State<'_, AppState>, cols: u16, rows: u16) -> Result<(), String> {
    current(&state).await?.resize(cols, rows).await
}

#[tauri::command]
async fn ack(state: State<'_, AppState>, n: u64, pane: Option<u32>) -> Result<(), String> {
    if let Some(out) = current(&state).await?.out_for(pane) {
        out.ack(n);
    }
    Ok(())
}

#[tauri::command]
fn mem_snapshot(label: String) -> serde_json::Value {
    mem::snapshot(&label)
}

#[tauri::command]
async fn report(state: State<'_, AppState>, json: String) -> Result<String, String> {
    let path = state.cfg.out_path.clone();
    std::fs::write(&path, &json).map_err(|e| format!("writing {path} failed: {e}"))?;
    println!("{json}");
    Ok(path)
}

#[tauri::command]
async fn quit(app: AppHandle) {
    tmux::log("quit");
    app.exit(0);
}

#[tauri::command]
fn log(msg: String) {
    tmux::log(&format!("[js] {msg}"));
}

#[tauri::command]
fn autobench(state: State<'_, AppState>) -> bool {
    state.cfg.autobench
}

// Control only (`IMUX_SPIKE_TIMER1MS=1`): the default Windows timer resolution is about 15.6 ms, which quantizes the
// `Push::Tick` loop to about one tick every 15.6 ms. Measured (2026-10-30, Windows 11 ARM64 VM, WSL1): key echo to
// next frame is p50 31 ms / p99 52 ms without it, and p50 14–15 / p99 35–37 with a 1 ms timer. The real
// implementation uses `Push::SelfClock` and leaves the global timer alone (changing it raises the power draw of the
// whole machine and alters system-wide state).
#[cfg(windows)]
#[link(name = "winmm")]
extern "system" {
    fn timeBeginPeriod(u: u32) -> u32;
}

fn main() {
    let timer_1ms = cfg!(windows) && std::env::var("IMUX_SPIKE_TIMER1MS").as_deref() == Ok("1");
    #[cfg(windows)]
    if timer_1ms {
        unsafe {
            timeBeginPeriod(1);
        }
    }
    mem::baseline();
    let cfg = tmux::Config::from_env();
    let push = Push::from_env();
    tmux::log(&format!("push {} timeBeginPeriod(1) {timer_1ms}", push.name()));
    let app = tauri::Builder::default()
        .manage(AppState { cfg, conn: Mutex::new(None), push, timer_1ms })
        .invoke_handler(tauri::generate_handler![
            connect, send_input, resize, ack, mem_snapshot, report, quit, log, autobench,
            bench_open_panes, subscribe_pane, bench_close_panes
        ])
        .build(tauri::generate_context!())
        .expect("tauri failed to start");
    app.run(|handle, event| {
        if let RunEvent::Exit = event {
            tmux::log("RunEvent::Exit, cleaning up");
            let state = handle.state::<AppState>();
            tauri::async_runtime::block_on(async {
                if let Some(conn) = state.conn.lock().await.take() {
                    conn.close("quit");
                }
                state.cfg.kill_server_if_owned().await;
            });
        }
    });
}
