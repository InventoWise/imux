//! Minimal core of tmux control mode (`-C` over pipes): line parser, command queue, output buffer.
//!
//! Two fundamental differences from the Swift version of iMux:
//! - A single `-C` with two pipes instead of a PTY with `-CC`: there is no DCS wrapper, so the whole class of
//!   "an `ESC \` inside a block is taken for the end of the stream" problems does not exist. Measured to work on
//!   tmux 3.6a; closing stdin detaches.
//! - Inside a block, only the `%end` / `%error` whose number and timestamp both match its `%begin` counts.

use std::collections::VecDeque;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::{oneshot, Mutex, Notify};

/// Diagnostic log with timestamps relative to process start (goes to stderr; bench-mac.sh saves it as the run log).
pub fn log(msg: &str) {
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    let t = START.get_or_init(std::time::Instant::now).elapsed();
    eprintln!("[{:>8.3}s] {msg}", t.as_secs_f64());
}

// MARK: - Parsing

#[derive(Debug, PartialEq)]
pub enum Msg {
    Begin { flags: u32 },
    End { error: bool },
    Data(Vec<u8>),
    Output { pane: u32, data: Vec<u8> },
    Exit,
    Notify(String),
}

#[derive(Default)]
pub struct Parser {
    /// (timestamp, command number) of the open block.
    block: Option<(u64, u64)>,
}

fn guard_fields(rest: &[u8]) -> Option<(u64, u64, u32)> {
    let s = std::str::from_utf8(rest).ok()?;
    let mut it = s.split(' ');
    Some((it.next()?.parse().ok()?, it.next()?.parse().ok()?, it.next()?.parse().ok()?))
}

impl Parser {
    pub fn parse(&mut self, line: &[u8]) -> Msg {
        if let Some((bts, bnum)) = self.block {
            // Inside a block everything is data, except **this block's own** terminator. Captured screen content
            // may well have a line that starts with `%end ` (measured: it enters the reply block verbatim).
            for (prefix, error) in [(&b"%end "[..], false), (&b"%error "[..], true)] {
                if let Some((ts, num, _)) = line.strip_prefix(prefix).and_then(guard_fields) {
                    if ts == bts && num == bnum {
                        self.block = None;
                        return Msg::End { error };
                    }
                }
            }
            return Msg::Data(line.to_vec());
        }
        if let Some((ts, num, flags)) = line.strip_prefix(b"%begin ").and_then(guard_fields) {
            self.block = Some((ts, num));
            return Msg::Begin { flags };
        }
        if let Some(rest) = line.strip_prefix(b"%output %") {
            if let Some(sp) = rest.iter().position(|&b| b == b' ') {
                if let Some(pane) = std::str::from_utf8(&rest[..sp]).ok().and_then(|s| s.parse().ok()) {
                    return Msg::Output { pane, data: unescape(&rest[sp + 1..]) };
                }
            }
        }
        // With pause-after on, tmux sends this form instead: `%extended-output %<pane> <age> ... : <data>`
        if let Some(rest) = line.strip_prefix(b"%extended-output %") {
            let sp = rest.iter().position(|&b| b == b' ');
            let sep = rest.windows(3).position(|w| w == b" : ");
            if let (Some(sp), Some(sep)) = (sp, sep) {
                if let Some(pane) = std::str::from_utf8(&rest[..sp]).ok().and_then(|s| s.parse().ok()) {
                    return Msg::Output { pane, data: unescape(&rest[sep + 3..]) };
                }
            }
        }
        if line.starts_with(b"%exit") {
            return Msg::Exit;
        }
        Msg::Notify(String::from_utf8_lossy(line).into_owned())
    }
}

/// In `%output`, bytes below space and the backslash are escaped as `\ooo` (three octal digits).
pub fn unescape(s: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(s.len());
    let mut i = 0;
    while i < s.len() {
        if s[i] == b'\\' && s.len() - i >= 4 && s[i + 1..i + 4].iter().all(|c| (b'0'..=b'7').contains(c)) {
            out.push(((s[i + 1] - b'0') << 6) | ((s[i + 2] - b'0') << 3) | (s[i + 3] - b'0'));
            i += 4;
        } else {
            out.push(s[i]);
            i += 1;
        }
    }
    out
}

// MARK: - Target and configuration

#[derive(Clone, Debug)]
pub enum Target {
    Local,
    Wsl(String),
    Ssh(String),
}

#[derive(Clone, Debug)]
pub struct Config {
    pub target: Target,
    pub socket: String,
    pub session: String,
    pub shell: Vec<String>,
    pub kill_on_exit: bool,
    pub autobench: bool,
    pub out_path: String,
    tmux_path: String,
}

fn env(key: &str) -> Option<String> {
    std::env::var(key).ok().filter(|v| !v.is_empty())
}

impl Config {
    pub fn from_env() -> Config {
        let target = match env("IMUX_SPIKE_TARGET") {
            Some(t) if t.starts_with("wsl:") => Target::Wsl(t[4..].to_string()),
            Some(t) if t.starts_with("ssh:") => Target::Ssh(t[4..].to_string()),
            _ => Target::Local,
        };
        let local = matches!(target, Target::Local);
        let socket = env("IMUX_SPIKE_SOCKET").unwrap_or_else(|| {
            if local { format!("imux-tauri-{}", std::process::id()) } else { "imux-tauri".into() }
        });
        let shell = env("IMUX_SPIKE_SHELL")
            .unwrap_or_else(|| if local { "/bin/zsh -f".into() } else { "bash --norc --noprofile".into() })
            .split_whitespace()
            .map(String::from)
            .collect();
        // A GUI process often has no Homebrew in PATH (learned in the Swift version's TmuxDiscovery).
        let tmux_path = env("IMUX_SPIKE_TMUX").unwrap_or_else(|| {
            ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"]
                .into_iter()
                .find(|p| std::path::Path::new(p).exists())
                .unwrap_or("tmux")
                .to_string()
        });
        Config {
            target,
            socket,
            session: env("IMUX_SPIKE_SESSION").unwrap_or_else(|| "spike".into()),
            shell,
            // The auto-generated local socket contains the pid, so the next launch cannot reconnect to it: not killing
            // the server would leave an orphan.
            kill_on_exit: env("IMUX_SPIKE_KILL_ON_EXIT").as_deref() == Some("1")
                || (local && env("IMUX_SPIKE_SOCKET").is_none()),
            autobench: env("IMUX_SPIKE_AUTOBENCH").as_deref() == Some("1"),
            out_path: env("IMUX_SPIKE_OUT").unwrap_or_else(|| "bench-result.json".into()),
            tmux_path,
        }
    }

    pub fn describe(&self) -> String {
        match &self.target {
            Target::Local => format!("local -L {}", self.socket),
            Target::Wsl(d) => format!("wsl:{d} -L {}", self.socket),
            Target::Ssh(h) => format!("ssh:{h} -L {}", self.socket),
        }
    }

    /// Local, WSL and SSH differ only in the command prefix. All three get an explicit UTF-8 locale; otherwise tmux
    /// expands non-ASCII names and paths to underscores (learned in the Swift version's TmuxLocale).
    pub fn tmux(&self, args: &[&str]) -> Command {
        let mut cmd = match &self.target {
            Target::Local => {
                let mut c = Command::new(&self.tmux_path);
                if std::env::var("LC_ALL").is_err() && std::env::var("LC_CTYPE").is_err() {
                    c.env("LC_CTYPE", "en_US.UTF-8");
                }
                c
            }
            Target::Wsl(distro) => {
                let mut c = Command::new("wsl.exe");
                c.args(["-d", distro, "--exec", "env", "LANG=C.UTF-8", "tmux"]);
                c
            }
            Target::Ssh(host) => {
                let mut c = Command::new("ssh");
                c.args(["-T", host, "env", "LANG=C.UTF-8", "tmux"]);
                c
            }
        };
        cmd.args(["-L", &self.socket]).args(args);
        #[cfg(windows)]
        {
            // No console window when a GUI process spawns a console program.
            cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        }
        cmd
    }

    async fn run(&self, args: &[&str]) -> Result<std::process::Output, String> {
        let fut = self.tmux(args).stdin(Stdio::null()).output();
        match tokio::time::timeout(Duration::from_secs(10), fut).await {
            Ok(Ok(out)) => Ok(out),
            Ok(Err(e)) => Err(format!("spawning tmux failed: {e}")),
            Err(_) => Err("tmux did not return within 10 seconds".into()),
        }
    }

    /// Create the session if it does not exist (with `-f /dev/null`, which only affects a newly started server, so the
    /// user's configuration does not influence the benchmark).
    pub async fn bootstrap(&self, cols: u16, rows: u16) -> Result<(), String> {
        if self.run(&["has-session", "-t", &self.session]).await?.status.success() {
            return Ok(());
        }
        let (c, r) = (cols.to_string(), rows.to_string());
        let mut args = vec!["-f", "/dev/null", "new-session", "-d", "-s", &self.session, "-x", &c, "-y", &r];
        args.extend(self.shell.iter().map(String::as_str));
        let out = self.run(&args).await?;
        if out.status.success() {
            Ok(())
        } else {
            Err(format!("creating the session failed: {}", String::from_utf8_lossy(&out.stderr).trim()))
        }
    }

    pub async fn kill_server_if_owned(&self) {
        if self.kill_on_exit && self.socket.starts_with("imux-") {
            let _ = self.run(&["kill-server"]).await;
        }
    }
}

// MARK: - Output buffer

/// The read loop writes into it, the push task takes from it. `in_flight` is the number of bytes sent to the frontend
/// that xterm has not finished writing. When buffered + in flight exceeds the high-water mark we stop reading the pipe:
/// output then piles up on the tmux side, which pauses the pane if pause-after is on, so backpressure reaches the
/// program that produces the output.
/// One per pane: with several panes each one batches and applies backpressure on its own, so heavy output in one pane
/// does not hold up pushing for the others.
pub struct OutBuf {
    buf: StdMutex<Vec<u8>>,
    pub in_flight: AtomicU64,
    drained: Notify,
    /// New data arrived, or everything in flight has been written (wakes self-clocked pushing, see `Push::SelfClock`
    /// in main.rs). Uses `notify_one`: while the push task is busy the signal is kept as a permit and is not lost.
    pub wake: Notify,
}

const HIGH_WATER: u64 = 8 << 20;
const LOW_WATER: u64 = 2 << 20;

impl OutBuf {
    pub fn new() -> OutBuf {
        OutBuf { buf: StdMutex::new(Vec::new()), in_flight: AtomicU64::new(0), drained: Notify::new(), wake: Notify::new() }
    }
    fn pending(&self) -> u64 {
        self.buf.lock().unwrap().len() as u64 + self.in_flight.load(Ordering::Relaxed)
    }
    fn push(&self, data: &[u8]) {
        self.buf.lock().unwrap().extend_from_slice(data);
        self.wake.notify_one();
    }
    fn replace(&self, data: Vec<u8>) {
        *self.buf.lock().unwrap() = data;
        self.wake.notify_one();
    }
    pub fn is_empty(&self) -> bool {
        self.buf.lock().unwrap().is_empty()
    }
    pub fn take(&self) -> Vec<u8> {
        std::mem::take(&mut *self.buf.lock().unwrap())
    }
    pub fn ack(&self, n: u64) {
        let prev = self.in_flight.try_update(Ordering::Relaxed, Ordering::Relaxed, |v| Some(v.saturating_sub(n)));
        if n > 0 && prev.is_ok_and(|v| v <= n) {
            self.wake.notify_one();
        }
        if self.pending() < LOW_WATER {
            self.drained.notify_waiters();
        }
    }
    /// Stop reading for at most 3 seconds. If the ack count ever drifts (lost ack, frontend reload), an unbounded wait
    /// would stop the read loop forever and hang the whole connection: better to skip backpressure once than to hang.
    async fn wait_below_high(&self) {
        let start = std::time::Instant::now();
        while self.pending() > HIGH_WATER {
            if start.elapsed() > Duration::from_secs(3) {
                log(&format!(
                    "backpressure wait exceeded 3 s, giving up this round: buf+in_flight={} in_flight={}",
                    self.pending(),
                    self.in_flight.load(Ordering::Relaxed)
                ));
                return;
            }
            let notified = self.drained.notified();
            if self.pending() <= HIGH_WATER {
                break;
            }
            let _ = tokio::time::timeout(Duration::from_millis(200), notified).await;
        }
    }
}

// MARK: - Connection

type Reply = Result<Vec<Vec<u8>>, String>;

#[derive(Clone, Copy)]
enum Kind {
    Plain,
    Capture,
    Cursor,
}

struct Pending {
    tx: Option<oneshot::Sender<Reply>>,
    kind: Kind,
}

pub struct Conn {
    stdin: Mutex<Option<ChildStdin>>,
    pending: StdMutex<VecDeque<Pending>>,
    closed: AtomicBool,
    child: StdMutex<Option<Child>>,
    pub out: Arc<OutBuf>,
    /// Panes subscribed in addition to the active one (used by the 4-pane benchmark).
    extra: StdMutex<Vec<(u32, Arc<OutBuf>)>>,
    bench_window: StdMutex<Option<String>>,
    active_pane: AtomicU32,
    window: StdMutex<String>,
    /// While restoring, drop `%output` of the active pane: it predates the capture and is already in the snapshot.
    restoring: AtomicBool,
    pub lines_read: AtomicU64,
}

const NO_PANE: u32 = u32::MAX;
const TIMEOUT: Duration = Duration::from_secs(5);

/// One command per line. tmux treats a newline as several commands; an empty line makes the control client `%exit`;
/// a leading `#` is a comment and produces no reply block. All three misalign or hang the FIFO pairing (measured).
fn validate(cmd: &str) -> Result<(), String> {
    if cmd.trim().is_empty() || cmd.contains(['\n', '\r']) || cmd.trim_start().starts_with('#') {
        return Err(format!("refusing to send an invalid command: {cmd:?}"));
    }
    Ok(())
}

impl Conn {
    pub async fn connect(cfg: &Config) -> Result<Arc<Conn>, String> {
        let mut child = cfg
            .tmux(&["-C", "attach-session", "-t", &cfg.session])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| format!("spawning tmux -C failed: {e}"))?;
        let stdin = child.stdin.take().ok_or("no stdin")?;
        let stdout = child.stdout.take().ok_or("no stdout")?;
        let conn = Arc::new(Conn {
            stdin: Mutex::new(Some(stdin)),
            pending: StdMutex::new(VecDeque::new()),
            closed: AtomicBool::new(false),
            child: StdMutex::new(Some(child)),
            out: Arc::new(OutBuf::new()),
            extra: StdMutex::new(Vec::new()),
            bench_window: StdMutex::new(None),
            active_pane: AtomicU32::new(NO_PANE),
            window: StdMutex::new(String::new()),
            restoring: AtomicBool::new(true),
            lines_read: AtomicU64::new(0),
        });
        tauri::async_runtime::spawn(Conn::read_loop(conn.clone(), stdout));
        conn.send("display-message -p imux-ready").await.map_err(|e| format!("handshake failed: {e}"))?;
        Ok(conn)
    }

    /// Registering the waiter and writing the command happen under one lock, so waiters are in the order of the writes.
    async fn write(&self, cmds: &[(&str, Kind)], want_reply: bool) -> Result<Vec<oneshot::Receiver<Reply>>, String> {
        for (cmd, _) in cmds {
            validate(cmd)?;
        }
        let mut stdin = self.stdin.lock().await;
        if self.closed.load(Ordering::Acquire) {
            return Err("connection closed".into());
        }
        let w = stdin.as_mut().ok_or("connection closed")?;
        let mut rxs = Vec::new();
        let mut payload = String::new();
        {
            let mut pending = self.pending.lock().unwrap();
            for (cmd, kind) in cmds {
                let tx = if want_reply {
                    let (tx, rx) = oneshot::channel();
                    rxs.push(rx);
                    Some(tx)
                } else {
                    None
                };
                pending.push_back(Pending { tx, kind: *kind });
                payload.push_str(cmd);
                payload.push('\n');
            }
        }
        if let Err(e) = w.write_all(payload.as_bytes()).await {
            drop(stdin);
            self.close(&format!("write failed: {e}"));
            return Err(format!("write failed: {e}"));
        }
        Ok(rxs)
    }

    /// Every command has a timeout. A timeout does **not** remove the waiter from the queue: its reply will arrive
    /// sooner or later and is dequeued as usual, so FIFO alignment is unaffected.
    pub async fn send(&self, cmd: &str) -> Result<Vec<Vec<u8>>, String> {
        let rx = self.write(&[(cmd, Kind::Plain)], true).await?.pop().unwrap();
        match tokio::time::timeout(TIMEOUT, rx).await {
            Ok(Ok(r)) => r,
            Ok(Err(_)) => Err("connection closed".into()),
            Err(_) => {
                log(&format!("command timed out: {cmd}"));
                Err(format!("command timed out: {cmd}"))
            }
        }
    }

    /// Does not wait for the reply (keys go here: while heavy output is queued, a key must not wait behind a reply).
    pub async fn send_nowait(&self, cmd: &str) -> Result<(), String> {
        self.write(&[(cmd, Kind::Plain)], false).await.map(|_| ())
    }

    pub async fn setup(&self, session: &str) -> Result<(String, String), String> {
        let reply = self.send(&format!("display-message -p -t {session} '#{{window_id}} #{{pane_id}}'")).await?;
        let line = String::from_utf8_lossy(reply.first().ok_or("no reply")?).into_owned();
        let mut it = line.split(' ');
        let window = it.next().unwrap_or_default().to_string();
        let pane = it.next().unwrap_or_default().to_string();
        let pane_num: u32 = pane.trim_start_matches('%').parse().map_err(|_| format!("cannot parse pane: {line}"))?;
        *self.window.lock().unwrap() = window.clone();
        self.active_pane.store(pane_num, Ordering::Release);
        Ok((window, pane))
    }

    /// Report the size per window (replaces the `resize-window` pinning an older Swift version used).
    pub async fn resize(&self, cols: u16, rows: u16) -> Result<(), String> {
        let window = self.window.lock().unwrap().clone();
        self.send(&format!("refresh-client -C {cols}x{rows}")).await?;
        if !window.is_empty() {
            self.send(&format!("refresh-client -C {window}:{cols}x{rows}")).await?;
        }
        Ok(())
    }

    /// The capture and the cursor query are written back to back; the read loop handles the replies in stream order
    /// (see `complete`).
    pub async fn restore(&self) -> Result<(), String> {
        let pane = format!("%{}", self.active_pane.load(Ordering::Acquire));
        self.restoring.store(true, Ordering::Release);
        let capture = format!("capture-pane -p -e -S -2000 -t {pane}");
        let cursor = format!("display-message -p -t {pane} '#{{cursor_x}} #{{cursor_y}}'");
        let rxs = self.write(&[(&capture, Kind::Capture), (&cursor, Kind::Cursor)], true).await?;
        for rx in rxs {
            match tokio::time::timeout(TIMEOUT, rx).await {
                Ok(Ok(Ok(_))) => {}
                Ok(Ok(Err(e))) => return Err(e),
                _ => return Err("restore timed out".into()),
            }
        }
        Ok(())
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    /// `pane` = None means the active pane.
    pub fn out_for(&self, pane: Option<u32>) -> Option<Arc<OutBuf>> {
        match pane {
            None => Some(self.out.clone()),
            Some(p) if p == self.active_pane.load(Ordering::Acquire) => Some(self.out.clone()),
            Some(p) => self.extra.lock().unwrap().iter().find(|(id, _)| *id == p).map(|(_, o)| o.clone()),
        }
    }

    /// Output from before the subscription is not replayed (the benchmark only looks at what comes after).
    pub fn subscribe(&self, pane: u32) -> Arc<OutBuf> {
        let out = Arc::new(OutBuf::new());
        self.extra.lock().unwrap().push((pane, out.clone()));
        out
    }

    /// For the benchmark: open a new window, tile n panes in it and return the pane numbers.
    pub async fn open_bench_panes(&self, session: &str, shell: &[String], n: u32) -> Result<Vec<u32>, String> {
        let shell = shell.join(" ");
        let first = self.send(&format!("new-window -d -P -F '#{{window_id}} #{{pane_id}}' -t {session}: {shell}")).await?;
        let line = String::from_utf8_lossy(first.first().ok_or("no reply")?).into_owned();
        let (window, pane) = line.split_once(' ').ok_or_else(|| format!("cannot parse window: {line}"))?;
        *self.bench_window.lock().unwrap() = Some(window.to_string());
        let mut panes = vec![pane.to_string()];
        for _ in 1..n {
            let r = self.send(&format!("split-window -d -P -F '#{{pane_id}}' -t {window} {shell}")).await?;
            panes.push(String::from_utf8_lossy(r.first().ok_or("no reply")?).into_owned());
            self.send(&format!("select-layout -t {window} tiled")).await?;
        }
        panes.iter().map(|p| p.trim_start_matches('%').parse().map_err(|_| format!("cannot parse pane: {p}"))).collect()
    }

    pub async fn close_bench_panes(&self) {
        self.extra.lock().unwrap().clear();
        let window = self.bench_window.lock().unwrap().take();
        if let Some(window) = window {
            let _ = self.send_nowait(&format!("kill-window -t {window}")).await;
        }
    }

    pub async fn send_input(&self, pane: Option<u32>, data: &[u8]) -> Result<(), String> {
        let pane = pane.unwrap_or_else(|| self.active_pane.load(Ordering::Acquire));
        for chunk in data.chunks(256) {
            let hex: Vec<String> = chunk.iter().map(|b| format!("{b:02x}")).collect();
            self.send_nowait(&format!("send-keys -H -t %{pane} {}", hex.join(" "))).await?;
        }
        Ok(())
    }

    async fn read_loop(conn: Arc<Conn>, stdout: ChildStdout) {
        let mut rd = BufReader::with_capacity(1 << 16, stdout);
        let mut parser = Parser::default();
        let mut line = Vec::with_capacity(4096);
        let mut block: Option<(bool, Vec<Vec<u8>>)> = None;
        loop {
            line.clear();
            match rd.read_until(b'\n', &mut line).await {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            while matches!(line.last(), Some(b'\n' | b'\r')) {
                line.pop();
            }
            conn.lines_read.fetch_add(1, Ordering::Relaxed);
            match parser.parse(&line) {
                // Lowest bit of flags = this client sent the command; the block tmux emits by itself on attach has 0.
                Msg::Begin { flags } => block = Some((flags & 1 == 1, Vec::new())),
                Msg::Data(d) => {
                    if let Some((_, lines)) = block.as_mut() {
                        lines.push(d);
                    }
                }
                Msg::End { error } => {
                    if let Some((true, lines)) = block.take() {
                        conn.complete(lines, error);
                    }
                }
                // Backpressure waits only for the buffer just written: a backlog in another pane must not stop this one.
                Msg::Output { pane, data } => {
                    if pane == conn.active_pane.load(Ordering::Acquire) {
                        if !conn.restoring.load(Ordering::Acquire) {
                            conn.out.push(&data);
                            conn.out.wait_below_high().await;
                        }
                    } else {
                        let out = conn.extra.lock().unwrap().iter().find(|(id, _)| *id == pane).map(|(_, o)| o.clone());
                        if let Some(out) = out {
                            out.push(&data);
                            out.wait_below_high().await;
                        }
                    }
                }
                Msg::Exit => break,
                Msg::Notify(_) => {}
            }
        }
        log(&format!("read loop ended after {} lines", conn.lines_read.load(Ordering::Relaxed)));
        conn.close("tmux control connection ended");
    }

    /// Runs in the read loop, in stream order: `%output` before the capture reply has been dropped, and the snapshot is
    /// written here; forwarding resumes only after the cursor reply, so every later `%output` is newer than the snapshot.
    fn complete(&self, lines: Vec<Vec<u8>>, error: bool) {
        let Some(p) = self.pending.lock().unwrap().pop_front() else { return };
        if !error {
            match p.kind {
                Kind::Plain => {}
                Kind::Capture => {
                    let mut screen = b"\x1bc".to_vec(); // RIS: clear the screen and reset modes
                    for (i, l) in lines.iter().enumerate() {
                        if i > 0 {
                            screen.extend_from_slice(b"\r\n");
                        }
                        screen.extend_from_slice(l);
                    }
                    self.out.replace(screen);
                }
                Kind::Cursor => {
                    let s = lines.first().map(|l| String::from_utf8_lossy(l).into_owned()).unwrap_or_default();
                    let mut it = s.split(' ').filter_map(|v| v.parse::<u32>().ok());
                    if let (Some(x), Some(y)) = (it.next(), it.next()) {
                        self.out.push(format!("\x1b[{};{}H", y + 1, x + 1).as_bytes());
                    }
                    self.restoring.store(false, Ordering::Release);
                }
            }
        }
        if let Some(tx) = p.tx {
            let _ = tx.send(if error {
                Err(String::from_utf8_lossy(&lines.concat()).into_owned())
            } else {
                Ok(lines)
            });
        }
    }

    /// Disconnecting does not wait for the server: closing stdin detaches (with -C over pipes, EOF means exit).
    pub fn close(&self, _why: &str) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        let waiting: Vec<Pending> = self.pending.lock().unwrap().drain(..).collect();
        for p in waiting {
            if let Some(tx) = p.tx {
                let _ = tx.send(Err("connection closed".into()));
            }
        }
        if let Ok(mut stdin) = self.stdin.try_lock() {
            stdin.take();
        }
        if let Some(mut child) = self.child.lock().unwrap().take() {
            let _ = child.start_kill();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn end_lookalike_inside_block_is_data() {
        let mut p = Parser::default();
        assert_eq!(p.parse(b"%begin 1700000000 42 1"), Msg::Begin { flags: 1 });
        // screen content that happens to start with %end; the number does not match, so it is data
        assert_eq!(p.parse(b"%end 1 2 1"), Msg::Data(b"%end 1 2 1".to_vec()));
        assert_eq!(p.parse(b"%output %1 hi"), Msg::Data(b"%output %1 hi".to_vec()));
        assert_eq!(p.parse(b"%end 1700000000 42 1"), Msg::End { error: false });
        assert!(matches!(p.parse(b"%output %1 hi"), Msg::Output { pane: 1, .. }));
    }

    #[test]
    fn osc8_terminator_inside_block_is_data() {
        let mut p = Parser::default();
        p.parse(b"%begin 1 7 1");
        let link = b"\x1b]8;;http://example.com\x1b\\LINK\x1b]8;;\x1b\\ after";
        assert_eq!(p.parse(link), Msg::Data(link.to_vec()));
        assert_eq!(p.parse(b"%error 1 7 1"), Msg::End { error: true });
    }

    #[test]
    fn unescape_octal() {
        assert_eq!(unescape(b"\\033[1mA\\134\\015\\012"), b"\x1b[1mA\\\r\n".to_vec());
        assert_eq!(unescape(b"tail\\03"), b"tail\\03".to_vec());
    }

    #[test]
    fn validate_rejects_framing_breakers() {
        assert!(validate("").is_err());
        assert!(validate("rename-window a\nb").is_err());
        assert!(validate("# comment").is_err());
        assert!(validate("display-message -p ok").is_ok());
    }

    /// Uses a fixture really captured for the Swift version (`-CC` form; the DCS wrapper is stripped, then fed line by line).
    #[test]
    fn real_fixture_blocks_balance() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../Tests/TmuxCoreTests/Fixtures/basic_session.txt");
        let raw = std::fs::read(path).expect("read fixture");
        let body = raw.strip_prefix(b"\x1bP1000p").unwrap_or(&raw);
        let mut p = Parser::default();
        let (mut begins, mut ends, mut outputs) = (0, 0, 0);
        for line in body.split(|&b| b == b'\n') {
            let line = line.strip_suffix(b"\r").unwrap_or(line);
            match p.parse(line) {
                Msg::Begin { .. } => begins += 1,
                Msg::End { .. } => ends += 1,
                Msg::Output { .. } => outputs += 1,
                _ => {}
            }
        }
        assert!(begins > 0 && begins == ends, "begin {begins} / end {ends}");
        assert!(outputs > 0);
    }
}
