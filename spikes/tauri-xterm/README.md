# Prototype: Tauri v2 + Rust core + xterm.js

This is the prototype behind [iMux for Windows](../../docs/windows.md). It answers one question: is Tauri, a Rust core and xterm.js fast and stable enough to carry a tmux terminal on Windows and on macOS?

**It tests the pipeline, it is not a product.** It shows the active pane of one session. There is no sidebar, no grouping and no split panes.

```
xterm.js (WebGL)  <-- Tauri Channel (binary, batched) -- Rust core -- pipes --  tmux -C
      | onData -> invoke('send_input') -> send-keys -H                          (local / wsl.exe / ssh)
```

Four design decisions in the Rust core are tested along the way:

- The transport is `tmux -C` over two pipes, with no PTY and no DCS wrapper.
- Inside a reply block, only the `%end` whose number and timestamp both match its `%begin` counts.
- Commands with CR/LF, empty commands and commands starting with `#` are refused. Every command has a timeout, and a timed-out command stays in the queue, so FIFO pairing stays aligned.
- Restoring a pane cuts in stream order: `%output` before the capture reply is dropped, everything after it is fed as usual.

## Pass criteria (set before measuring)

The latency budget comes from the iMux design; the other limits are judgment calls. They are written down here so that the conclusion could not be fitted to the results.

| # | Platform | Check | Pass line |
|---|---|---|---|
| 1 | Mac | Key echo (send → xterm has written → next frame) | p50 ≤ 15 ms, p99 ≤ 40 ms |
| 2 | Mac | Throughput: `seq 1 2500000` (about 18.9 MB) | Frame interval p95 ≤ 33 ms, no stall > 250 ms; record MB/s |
| 3 | Mac | Ctrl+C during heavy output, until the new prompt is usable | ≤ 1000 ms |
| 4 | Mac | Idle memory (app + WebKit helper processes) | ≤ 250 MB |
| 5 | Mac | By hand: Chinese input method (candidate window position, committed text), CJK/emoji alignment, copy and paste, ⌘ shortcuts | No blocking problem |
| 6 | Windows | `-C` handshake over `wsl.exe` pipes; Chinese and emoji display correctly (bytes pass through unchanged) | Must pass |
| 7 | Windows | Same as 1–3 | Same |
| 8 | Windows | tmux session still there 30 s and 5 min after closing the app (WSL persistence) | Must pass; if not, a keep-alive has to be designed |

**How the results decide:**

- Mac 1–5 and Windows 6–8 all pass → one code base (Tauri on every platform) is feasible.
- Windows passes, Mac 1 or 5 does not → share the Rust core, keep the native shell on the Mac.
- Windows 6 or 8 does not pass → solve transport or persistence on Windows first, then discuss the rest.

## Running it

You need Rust (stable), Bun ≥ 1.3 and tmux ≥ 3.3 (local on the Mac; inside the WSL distribution on Windows).

```bash
bun install
bunx tauri build --no-bundle          # output: src-tauri/target/release/imux-spike(.exe)
```

**Automatic benchmark on the Mac.** It uses an isolated socket and `zsh -f`, and kills its own tmux server at the end. A window opens for about a minute.

```bash
./bench-mac.sh                        # writes bench-results/mac-*.json
```

**By hand:** run the binary and click "Run benchmark" at the top right. For criterion 5, go through the list in the table.

```bash
./src-tauri/target/release/imux-spike     # isolated socket; kills its server on exit
```

**Windows** (PowerShell; tmux must already be installed in the WSL distribution). The script builds, runs the benchmark, then tests persistence. Before you run it, close Docker Desktop, VS Code and every WSL terminal, because they keep WSL awake and hide the persistence problem. Use your own distribution's name from `wsl -l -q`:

```powershell
powershell -ExecutionPolicy Bypass -File .\windows-check.ps1 -Distro Ubuntu
```

Or step by step:

```powershell
$env:IMUX_SPIKE_TARGET = "wsl:Ubuntu"
.\src-tauri\target\release\imux-spike.exe   # click "Run benchmark"; the result goes to bench-result.json
# Persistence (criterion 8): close the app, then run this once after 30 seconds and once after 5 minutes
wsl -d Ubuntu --exec tmux -L imux-tauri ls
```

[docs/windows.md](../../docs/windows.md#with-a-windows-pc-and-wsl2-no-code-needed) says what to include when you report results.

Environment variables:

| Variable | Default | Effect |
|---|---|---|
| `IMUX_SPIKE_TARGET` | `local` | `local` / `wsl:<distribution>` / `ssh:<host>` |
| `IMUX_SPIKE_SOCKET` | local: `imux-tauri-<pid>`, otherwise `imux-tauri` | tmux `-L` |
| `IMUX_SPIKE_SESSION` | `spike` | Created if it does not exist |
| `IMUX_SPIKE_SHELL` | local: `/bin/zsh -f`, otherwise `bash --norc --noprofile` | Command for a new session (reads no dotfiles, writes no history) |
| `IMUX_SPIKE_KILL_ON_EXIT` | on for a local automatic socket, otherwise unset | `1` kills the server on exit (only for sockets with the `imux-` prefix) |
| `IMUX_SPIKE_AUTOBENCH` | unset | `1` runs the benchmark once connected, writes the result and quits |
| `IMUX_SPIKE_OUT` | `bench-result.json` | Result path |
| `IMUX_SPIKE_TMUX` | first of `/opt/homebrew/bin`, `/usr/local/bin`, `PATH` | Path of the local tmux |
| `IMUX_SPIKE_PUSH` | self-clocked | `tick` = the original push every 8 ms (control only) |
| `IMUX_SPIKE_TIMER1MS` | unset | `1` calls `timeBeginPeriod(1)` on Windows (control only, the real implementation will not use it) |
| `IMUX_SPIKE_ACK` | `write` | `frame` = the frontend collects acks until the next frame (candidate fix for several panes, not verified on Windows) |
| `IMUX_SPIKE_MULTIPANE` | unset | `1` adds a run with 4 panes producing output at once |

## Results

[`bench-results/`](bench-results) holds the raw data of the four Windows runs quoted in [docs/windows.md](../../docs/windows.md) (`windows-wsl1-20261031-selfclock-1` to `-4`; the memory note in them was translated, nothing else was changed). The raw files of the other runs below are not published.

### Mac (2026-10-15)

- Setup: macOS 26 (Darwin 25.6), tmux 3.6a, Tauri 2.12.4, xterm.js 6.0.0 + WebGL, terminal 154x43, release build (10.8 MB executable).
- 8 runs. The last 5 ran at a system load of 12–27 (a full test suite was running on the same machine), so the numbers are on the conservative side.

| # | Check | Range over 8 runs | Pass line | Verdict |
|---|---|---|---|---|
| 1 | Key echo, written | p50 7–8 ms, p99 10–17 ms | — | — |
| 1 | Key echo, to next frame | p50 10–11 ms, p99 20–27 ms, max 33 ms | p50 ≤ 15, p99 ≤ 40 | **Pass** |
| 2 | Throughput | 13.6–14.2 MB/s; frame interval p95 19–20 ms, max 38 ms; 0 frames > 100 ms | p95 ≤ 33, none > 250 ms | **Pass** |
| 3 | Ctrl+C during heavy output, until the prompt is usable | 53–62 ms | ≤ 1000 ms | **Pass** |
| 4 | Idle memory (app + WebKit) | 240–248 MB | ≤ 250 MB | **Barely passes** |
| — | Memory after the throughput test | 378–575 MB (WebContent grows, before GC) | — | Risk, see below |
| 6 (local) | UTF-8 passes through unchanged (local pipes) | 6/6 passed | Must pass | **Pass** |
| 5 | Chinese input method, fonts, copy and paste | Not tested, needs a person | No blocking problem | **Open** |

**Stability:**

- The first version hung in two consecutive runs and was killed by the 5-minute limit. There was no log at the time, so the cause cannot be established.
- Reading the code turned up two definite bugs, both fixed:
  - the connection was registered after the restore snapshot, so the earliest acks were swallowed by "not connected yet";
  - the wait that stops reading had no upper bound, so once the ack count drifted, reading stopped forever.
- With phase logging added, 6 consecutive runs had 0 hangs. The hangs are consistent with these two bugs, but it is not proven that the bugs caused them.

**Memory is the main cost:**

- About 245 MB idle, more than 3 times a running instance of the Swift app (10 sessions, 74 MB RSS).
- After heavy output, WebContent grows to 230–400 MB.
- How memory grows with several panes on screen was not measured.

### Windows (2026-10-30)

- Setup: Windows 11 ARM64 virtual machine on Parallels 20.2 (host: M4 Pro, macOS 26), WSL **1** + Ubuntu 24.04, tmux 3.4, WebView2 (Edge 144), Rust 1.99.1 (aarch64-pc-windows-msvc), terminal 154x45, release build (8.4 MB executable).
- Why WSL1: this virtual machine cannot start WSL2. With nested virtualization turned on in Parallels, the Windows system log still shows Hyper-V-Hypervisor event 43 (the hypervisor failed to start; EL2 is not present), and installing a distribution fails with `HCS_E_HYPERV_NOT_INSTALLED`.
- Both columns below use the original push every 8 ms, before the switch to self-clocked pushing described further down.

| # | Check | As it was (3 runs) | With `timeBeginPeriod(1)` (2 runs) | Pass line | Verdict |
|---|---|---|---|---|---|
| 6 | `-C` handshake, UTF-8 unchanged (`wsl.exe` pipes) | Passed | Passed | Must pass | **Pass** |
| 7 | Key echo, written | p50 17–19 ms | p50 9–10 ms | — | — |
| 7 | Key echo, to next frame | p50 31–32 ms, p99 36–52 ms | p50 14–15 ms, p99 35–37 ms | p50 ≤ 15, p99 ≤ 40 | Fails as it was, **passes with the fix** |
| 7 | Throughput (about 21 MB) | 7.5–9.1 MB/s; frame interval p95 17.3–17.6 ms, 0 frames > 100 ms | 8.1–8.4 MB/s, frame interval p95 17.4 ms | p95 ≤ 33, none > 250 ms | **Pass** |
| 7 | Ctrl+C during heavy output, until the prompt is usable | 80–90 ms | 74–78 ms | ≤ 1000 ms | **Pass** |
| — | Bare IPC round trip (empty `invoke`) | p50 0.9 ms, p99 2.1–2.5 ms | Same | — | Not the bottleneck |
| — | Idle memory (app + 6 WebView2 processes) | About 370 MB working set, about 145 MB private | — | — | Cost |
| 8 | tmux still there after closing the app | WSL1: server still there 22 minutes after the app exited (`wsl.exe` was called several times in between, so this is not a clean idle test) | — | Must pass | **Not tested on WSL2** |
| 5 | Chinese input method, glyph alignment, copy and paste | — | — | No blocking problem | **Open, by hand** |

**Why the echo was over the limit, taken apart step by step:**

- Transport only (PowerShell sends `send-keys` through `wsl.exe --exec tmux -C` and reads until the `%output` with `q`): p50 2.2 ms, p99 39.9 ms; command round trip p50 2.7 ms. WSL is not the bottleneck.
- Bare IPC round trip: p50 0.9 ms. WebView2's IPC is not the bottleneck either; the common claim that Tauri's IPC is slow on Windows does not hold here.
- Push interval changed from 8 ms to 1 ms: the echo did not change (written p50 18 ms) and throughput even fell to 4.6–7.7 MB/s. The Windows timer resolution of about 15.6 ms quantizes both intervals to the same tick.
- With `timeBeginPeriod(1)`: written p50 fell to 9–10 ms and next frame to 14–15 ms. Most of what remains is the 8 ms batching interval itself, so the real implementation should push at once when there is data and nothing in flight, and batch per frame when busy.

**Conclusion:** by the rules above, Windows 6 and 7 pass (7 needs that one-line fix) and 8 is untested on WSL2. The data channel, which had been the main worry about Tauri, was no obstacle on WebView2, so the Windows version uses Tauri. Still missing: criterion 8 and performance on an x64 machine with WSL2, and criterion 5 by hand on Windows.

**Pitfalls met on the way:**

- Bun installed by winget only has the `bun` alias, so `windows-check.ps1` uses `bun x`.
- The Windows build needs `src-tauri/icons/icon.ico`. It was generated from `assets/icon/imux-icon-1024.png` with `bun x tauri icon`.
- In a Parallels virtual machine, `prlctl exec` silently runs nothing when the `-EncodedCommand` is too long. Put long scripts in a shared folder and run them with `-File`.
- Windows PowerShell 5 decodes a script without a BOM in the system code page, so `windows-check.ps1` is kept ASCII-only.

### Self-clocked pushing (2026-10-31)

The measurements should cover the way the real implementation will push output, so two things changed:

- **Self-clocked pushing, now the default:** push as soon as there is data and no batch in flight; when xterm has written the batch it acks, and the next one goes out. `timeBeginPeriod(1)` is gone. The original push every 8 ms remains as `IMUX_SPIKE_PUSH=tick` and `timeBeginPeriod(1)` as `IMUX_SPIKE_TIMER1MS=1`, both as controls only.
- **A benchmark with 4 panes producing output at once (`IMUX_SPIKE_MULTIPANE=1`, off by default):** opens a new tmux window with 4 tiled panes, 4 xterms subscribe to one each, all run `seq 1 2000000`, and meanwhile key echo is measured in the active pane. The first Windows version leaves split panes out, so this check matters once they are built.

**One pane (what the first version needs):**

| Platform | Push | Runs | Echo written p50 | Echo to next frame p50 / p99 | Throughput | Frame interval p95 | Ctrl+C |
|---|---|---|---|---|---|---|---|
| Mac | Self-clocked | 3 | 1 ms | 2–4 / 19–21 ms | 16.4–17.3 MB/s | 18 ms | 55–71 ms |
| Mac | 8 ms timer | 3 | 8 ms | 10 / 18–19 ms | 17.1–17.7 MB/s | 20 ms | 53–59 ms |
| Windows, WSL1 | Self-clocked, **no** `timeBeginPeriod` | 4 | 4.1–4.7 ms | 5.6–6.6 / 26–42.5 ms | 2.0–7.0 MB/s | 17.6–84.4 ms | 94–494 ms |
| Windows, WSL1 | 8 ms timer + `timeBeginPeriod(1)` | 2 | 13.9–14.4 ms | 19.2–19.6 / 38.5–44.1 ms | 8.2–8.4 MB/s | 17.4–17.6 ms | 94–96 ms |

- The Mac rows are the 6 runs at a system load of 14–18. Later runs at a load of 47–82 (other programs had taken all cores) are not comparable and were left out.
- Echo: self-clocking is clearly better on both platforms. On Windows, without touching the global timer, it is 3 times as fast as the timer version with `timeBeginPeriod(1)`. The rule for criterion 7 (p50 ≤ 15, p99 ≤ 40) was "at least 2 of 3 runs meet it and no run has p99 > 60". On WSL1, 3 of 4 runs met it and the worst p99 was 42.5 ms, so it counts as a pass.
- Throughput and Ctrl+C: on Windows, 2 of the 4 self-clocked runs were clearly worse (run 2: 2.0 MB/s, 5 frames > 250 ms; run 4: Ctrl+C 494 ms), and the control runs of the same session were not. This cannot be told apart from jitter of the virtual machine (in the same batch, the third control run timed out and the run after it could not connect), so **no cause is assigned**. Runs on x64 with WSL2 need to look at this.
- One Mac run with the 8 ms timer timed out in the UTF-8 check, the other 2 were fine. Keys go through `send-keys`, which has nothing to do with how output is pushed; the cause was not found.

**Several panes (postponed, findings kept):**

- On Windows with WSL1, self-clocking is clearly worse with 4 panes: total throughput 1.9–3.4 MB/s (control 5.6), longest frame 128–585 ms (control 31–66), echo p99 under load 37–332 ms (control 38–114). On the Mac the two are level (about 18–19.5 MB/s).
- Number of batches (Mac): with 4 panes, acking right after each write gives about 17,000–21,000 batches, the timer version 2,000–5,700. The guess is that the batches are too small and the WebView main thread is spent on messages.
- Acking once per frame was tried (`IMUX_SPIKE_ACK=frame`, at most one batch per pane per frame). In the Mac run at low load everything met its target (4 panes 18.45 MB/s, longest frame 24 ms, echo p99 under load 19 ms, idle echo p50 1 ms). It could not be measured on Windows. Continue from here when split panes are built.

**Open problem in the virtual machine:** after a benchmark run timed out and was killed, `tmux -L imux-tauri new-session` inside WSL1 kept failing with `server exited unexpectedly`, and no later run could connect. This was not investigated.
