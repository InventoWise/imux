import { Terminal } from '@xterm/xterm';
import { FitAddon } from '@xterm/addon-fit';
import { WebglAddon } from '@xterm/addon-webgl';
import { Channel, invoke } from '@tauri-apps/api/core';

interface ConnectInfo {
  target: string;
  session: string;
  window: string;
  pane: string;
  autobench: boolean;
  push: string;
  timer_1ms: boolean;
  ack: string;
  multipane: boolean;
}

/** Unknown until connected; set from the reply to `connect`. */
let ackPerFrame = false;

const statusEl = document.getElementById('status')!;
const benchBtn = document.getElementById('bench') as HTMLButtonElement;

const term = new Terminal({
  fontFamily: 'Menlo, "SF Mono", Consolas, "PingFang SC", "Microsoft YaHei", monospace',
  fontSize: 13,
  scrollback: 5000,
});
const fit = new FitAddon();
term.loadAddon(fit);
term.open(document.getElementById('term')!);

let renderer = 'dom';
try {
  const gl = new WebglAddon();
  gl.onContextLoss(() => gl.dispose());
  term.loadAddon(gl);
  renderer = 'webgl';
} catch (e) {
  console.warn('WebGL unavailable, falling back to the DOM renderer', e);
}
fit.fit();

// MARK: - Output: binary chunks from the Channel go straight into xterm; once written we ack
// (the Rust side uses the acks for backpressure and self-clocked pushing)

type Watcher = (chunk: string) => void;

/** One per pane: xterm instance, Channel, bytes written, watchers waiting for output. `pane` undefined = the active pane. */
class PaneSink {
  readonly watchers = new Set<Watcher>();
  readonly channel = new Channel<ArrayBuffer | number[]>();
  bytesWritten = 0;
  /** Batches received: with self-clocking, batches that are too small spend the WebView main thread on messages. */
  batches = 0;
  private readonly decoder = new TextDecoder();
  private ackPending = 0;
  private ackScheduled = false;

  private ack(n: number) {
    if (!ackPerFrame) {
      void invoke('ack', { n, pane: this.pane });
      return;
    }
    this.ackPending += n;
    if (this.ackScheduled) return;
    this.ackScheduled = true;
    requestAnimationFrame(() => {
      this.ackScheduled = false;
      const m = this.ackPending;
      this.ackPending = 0;
      void invoke('ack', { n: m, pane: this.pane });
    });
  }

  constructor(readonly term: Terminal, readonly pane?: number) {
    this.channel.onmessage = (msg) => {
      const bytes = msg instanceof ArrayBuffer ? new Uint8Array(msg) : Uint8Array.from(msg);
      this.batches++;
      this.term.write(bytes, () => {
        this.bytesWritten += bytes.length;
        this.ack(bytes.length);
        if (this.watchers.size > 0) {
          const text = this.decoder.decode(bytes, { stream: true });
          for (const w of [...this.watchers]) w(text);
        }
      });
    };
  }

  send(data: string) {
    return invoke('send_input', { data, pane: this.pane });
  }

  /** Wait until the text written to xterm satisfies `pred`; returns the times of "written" and "first frame after that". */
  waitFor(pred: (acc: string) => boolean, timeoutMs: number): Promise<{ written: number; painted: number }> {
    return new Promise((resolve, reject) => {
      let acc = '';
      const w: Watcher = (s) => {
        acc = (acc + s).slice(-8192);
        if (!pred(acc)) return;
        const written = performance.now();
        this.watchers.delete(w);
        clearTimeout(timer);
        void nextFrame().then((painted) => resolve({ written, painted }));
      };
      const timer = setTimeout(() => {
        this.watchers.delete(w);
        reject(new Error('timed out'));
      }, timeoutMs);
      this.watchers.add(w);
    });
  }
}

const main_ = new PaneSink(term);

term.onData((data) => void main_.send(data));
term.onResize(({ cols, rows }) => void invoke('resize', { cols, rows }));
window.addEventListener('resize', () => fit.fit());

// MARK: - Benchmark

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const nextFrame = () => new Promise<number>((r) => requestAnimationFrame(() => r(performance.now())));

function stats(xs: number[]) {
  const s = [...xs].sort((a, b) => a - b);
  const q = (p: number) => s[Math.min(s.length - 1, Math.floor(p * s.length))] ?? NaN;
  const r = (v: number) => Math.round(v * 100) / 100;
  return { n: s.length, p50: r(q(0.5)), p95: r(q(0.95)), p99: r(q(0.99)), max: r(s[s.length - 1] ?? NaN) };
}

const send = (data: string) => main_.send(data);
const waitFor = (pred: (acc: string) => boolean, timeoutMs: number) => main_.waitFor(pred, timeoutMs);
const log = (msg: string) => void invoke('log', { msg });

/** Two Chinese characters and an emoji: the text the octal escapes in `utf8Bench` print. */
const UTF8_PROBE = '\u4e2d\u6587\u{1f600}';

/** Criterion 6: non-ASCII bytes pass through unchanged. The command contains only octal escapes (its echo is pure
 *  ASCII), so receiving UTF8_PROBE can only come from program output, which proves the output direction is not
 *  rewritten; the input direction is covered by `send-keys -H`. */
async function utf8Bench() {
  const done = waitFor((acc) => acc.includes(UTF8_PROBE), 5000);
  await send("printf '\\344\\270\\255\\346\\226\\207\\360\\237\\230\\200\\n'\r");
  try {
    await done;
    return { ok: true };
  } catch {
    return { ok: false };
  }
}

/** Bare IPC round trip (frontend -> empty Rust command -> frontend), to split echo latency into "IPC" and "the rest". */
async function invokeBench(rounds: number) {
  const xs: number[] = [];
  for (let i = 0; i < rounds; i++) {
    const t0 = performance.now();
    await invoke('ack', { n: 0 });
    xs.push(performance.now() - t0);
  }
  return stats(xs);
}

/** Ends early once `stop` is true (in the 4-pane benchmark, after the load finishes it is no longer "under load"). */
async function latencyBench(rounds: number, stop: () => boolean = () => false) {
  const written: number[] = [];
  const painted: number[] = [];
  for (let i = 0; i < rounds && !stop(); i++) {
    const t0 = performance.now();
    const done = waitFor((acc) => acc.includes('q'), 3000);
    await send('q');
    const t = await done;
    written.push(t.written - t0);
    painted.push(t.painted - t0);
    await sleep(15);
    if (i % 40 === 39) {
      await send('\x15'); // Ctrl+U clears the line
      await sleep(80);
    }
  }
  await send('\x15');
  return { written: stats(written), painted: stats(painted) };
}

async function throughputBench() {
  await sleep(300);
  const frames: number[] = [];
  let last = performance.now();
  let running = true;
  const loop = (t: number) => {
    frames.push(t - last);
    last = t;
    if (running) requestAnimationFrame(loop);
  };
  requestAnimationFrame(loop);
  const b0 = main_.bytesWritten;
  const n0 = main_.batches;
  const t0 = performance.now();
  // The end marker is written in two halves so that the echo of the command line itself does not match.
  const done = waitFor((acc) => acc.includes('__BENCH_DONE__'), 180_000);
  await send("seq 1 2500000; printf '__BENCH_''DONE__\\n'\r");
  const t = await done;
  running = false;
  const ms = t.painted - t0;
  const bytes = main_.bytesWritten - b0;
  return {
    bytes,
    ms: Math.round(ms),
    mb_per_s: Math.round((bytes / 1048576 / (ms / 1000)) * 100) / 100,
    batches: main_.batches - n0,
    frame_ms: stats(frames),
    frames_over_100ms: frames.filter((f) => f > 100).length,
    frames_over_250ms: frames.filter((f) => f > 250).length,
  };
}

async function ctrlCBench() {
  await send('seq 1 1000000000\r');
  await sleep(2000);
  const t0 = performance.now();
  const done = waitFor((acc) => acc.includes('__CC_OK__'), 60_000);
  await send('\x03');
  await sleep(50);
  await send("printf '__CC''_OK__\\n'\r");
  const t = await done;
  return { ms_to_prompt: Math.round(t.painted - t0) };
}

/** Multi-pane benchmark: 4 xterms in one window, each subscribed to one pane, all 4 panes running `seq` at once;
 *  meanwhile it measures key echo in the active pane. The panes open in a new tmux window (control mode still
 *  receives %output of every pane in the session), so the layout of the active pane is untouched. */
async function multiPaneBench(n: number, lines: number) {
  const grid = document.getElementById('grid')!;
  const panes = await invoke<number[]>('bench_open_panes', { n });
  grid.hidden = false;
  const sinks: PaneSink[] = [];
  try {
    for (const pane of panes) {
      const cell = document.createElement('div');
      grid.appendChild(cell);
      const t = new Terminal({ fontFamily: term.options.fontFamily, fontSize: 10, scrollback: 1000 });
      const f = new FitAddon();
      t.loadAddon(f);
      t.open(cell);
      try {
        t.loadAddon(new WebglAddon());
      } catch {
        /* fall back to the DOM renderer */
      }
      f.fit();
      const sink = new PaneSink(t, pane);
      await invoke('subscribe_pane', { pane, onOutput: sink.channel });
      sinks.push(sink);
    }
    await sleep(800); // let the 4 shells start
    const frames: number[] = [];
    let last = performance.now();
    let running = true;
    const loop = (t: number) => {
      frames.push(t - last);
      last = t;
      if (running) requestAnimationFrame(loop);
    };
    requestAnimationFrame(loop);
    const b0 = sinks.reduce((a, s) => a + s.bytesWritten, 0);
    const n0 = sinks.reduce((a, s) => a + s.batches, 0);
    const t0 = performance.now();
    let loadDone = false;
    const all = Promise.all(sinks.map((s) => s.waitFor((acc) => acc.includes('__MP_DONE__'), 180_000)));
    void all.then(() => (loadDone = true), () => (loadDone = true));
    await Promise.all(sinks.map((s) => s.send(`seq 1 ${lines}; printf '__MP''_DONE__\\n'\r`)));
    await sleep(300);
    const latency = await latencyBench(150, () => loadDone);
    const ends = await all;
    running = false;
    const ms = Math.max(...ends.map((e) => e.painted)) - t0;
    const bytes = sinks.reduce((a, s) => a + s.bytesWritten, 0) - b0;
    return {
      panes: n,
      lines_per_pane: lines,
      bytes,
      ms: Math.round(ms),
      mb_per_s: Math.round((bytes / 1048576 / (ms / 1000)) * 100) / 100,
      batches: sinks.reduce((a, s) => a + s.batches, 0) - n0,
      frame_ms: stats(frames),
      frames_over_100ms: frames.filter((f) => f > 100).length,
      frames_over_250ms: frames.filter((f) => f > 250).length,
      // `n` is the number of echo rounds finished before the load ended; too few (< 50) means the load ran too fast
      // and these echo numbers do not represent "under load".
      latency_under_load_ms: latency,
    };
  } finally {
    await invoke('bench_close_panes');
    for (const s of sinks) s.term.dispose();
    grid.replaceChildren();
    grid.hidden = true;
  }
}

async function runBench(info: ConnectInfo) {
  benchBtn.disabled = true;
  const result: Record<string, unknown> = {
    when: new Date().toISOString(),
    target: info.target,
    renderer,
    user_agent: navigator.userAgent,
    size: `${term.cols}x${term.rows}`,
    push: info.push,
    timer_1ms: info.timer_1ms,
    ack: info.ack,
  };
  const phase = (name: string) => {
    statusEl.textContent = `Benchmark: ${name}…`;
    log(`phase ${name}`);
  };
  try {
    phase('idle memory');
    await sleep(1500);
    result.mem_idle = await invoke('mem_snapshot', { label: 'idle' });
    phase('UTF-8');
    result.utf8 = await utf8Bench();
    phase('IPC');
    result.invoke_rtt = await invokeBench(200);
    phase('key echo');
    result.latency_ms = await latencyBench(200);
    phase('throughput');
    result.throughput = await throughputBench();
    result.mem_after_throughput = await invoke('mem_snapshot', { label: 'after_throughput' });
    phase('Ctrl+C');
    result.ctrl_c = await ctrlCBench();
    if (info.multipane) {
      phase('4 panes at once');
      result.multi_pane = await multiPaneBench(4, 2_000_000);
    }
  } catch (e) {
    result.error = String(e);
    log(`benchmark failed: ${String(e)}`);
  }
  const path = await invoke<string>('report', { json: JSON.stringify(result, null, 2) });
  statusEl.textContent = `Benchmark done -> ${path}`;
  benchBtn.disabled = false;
  if (info.autobench) await invoke('quit');
}

async function main() {
  log(`frontend ready ${renderer} ${term.cols}x${term.rows}`);
  try {
    const info = await invoke<ConnectInfo>('connect', { onOutput: main_.channel, cols: term.cols, rows: term.rows });
    ackPerFrame = info.ack === 'frame';
    statusEl.textContent = `${info.target} · ${info.session} ${info.window} ${info.pane} · ${renderer} · ${info.push}`;
    term.focus();
    benchBtn.onclick = () => void runBench(info);
    if (info.autobench) void runBench(info);
  } catch (e) {
    statusEl.textContent = `Connection failed: ${String(e)}`;
    log(`Connection failed: ${String(e)}`);
    // In automatic mode a failed connection must also write a result and exit, not sit there until the time limit kills it.
    if (await invoke<boolean>('autobench')) {
      await invoke('report', { json: JSON.stringify({ when: new Date().toISOString(), error: `Connection failed: ${String(e)}` }) });
      await invoke('quit');
    }
  }
}

void main();
