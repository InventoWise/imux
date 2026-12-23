# iMux for Windows: plan and status

**Status on December 22, 2026: prototype measured, product not started. There is nothing to install yet, and no release date.**

We want to build it, and help is welcome. [How you can help](#how-you-can-help) lists work you can pick up today; some of it needs no Windows machine and some of it needs no code.

## The approach

- **It connects to tmux inside WSL.** tmux does not run natively on Windows. As on the Mac, tmux owns every session, window and pane, and iMux only draws them.
- **It is a separate app, not a port of the Swift code.** The macOS interface is SwiftUI and AppKit, which do not exist on Windows. The Windows app will use [Tauri 2](https://tauri.app) with a Rust core and [xterm.js](https://xtermjs.org). The Mac app stays in Swift.
- **It talks to tmux over two pipes**: `wsl.exe -d <distro> --exec tmux -C attach`. The Mac app uses `tmux -CC` on a PTY. `-C` works over plain pipes, which avoids ConPTY, because ConPTY re-renders the terminal stream on the way through.
- **Both apps follow one protocol description.** The Rust core reads the same captured fixtures as the Swift tests (`Tests/TmuxCoreTests/Fixtures/`), so the two implementations cannot drift apart unnoticed.

## Where we are

| Step | What it delivers | Status |
|---|---|---|
| Prototype | One pane, end to end: xterm.js ← Tauri ← Rust ← `wsl.exe` ← tmux | **Done** (October 2026), measured on macOS and on Windows 11 ARM64 with WSL1 |
| 1. WSL2 check | Proof that sessions survive on WSL2 and that typing is fast enough on an x64 PC | **Next.** Blocked: we have no x64 Windows machine with WSL2 |
| 2. Rust core | Protocol, command queue, state and pane restore, tested against real tmux | Not started. Most of it can be written on macOS or Linux |
| 3. Alpha | An app usable every day: sidebar, terminal, reconnect, Windows shortcuts | Not started |
| 4. Beta | Installer, updates, ports view, rebuilding sessions after a restart | Not started |

Step 1 decides whether the rest goes ahead as planned. If WSL2 stops tmux while iMux is closed, "your programs keep running" would not be true on Windows, and that has to be solved first.

The prototype's source is in [`spikes/tauri-xterm`](../spikes/tauri-xterm), with build steps, all measurements and the raw data of the Windows runs below. It is a test of the pipeline, not the start of the product.

### What the prototype measured

Windows 11 ARM64 in a virtual machine, WSL1, Ubuntu 24.04, tmux 3.4, one pane:

| Check | Target | Result |
|---|---|---|
| Control mode through `wsl.exe`, UTF-8 intact | must pass | Passed |
| Key press to next frame | p50 ≤ 15 ms, p99 ≤ 40 ms | p50 5.6–6.6 ms, p99 26–42.5 ms: 3 of 4 runs met the target |
| Heavy output (about 21 MB) | frame interval p95 ≤ 33 ms | 17.6–84.4 ms: uneven, and 1 of 4 runs dropped to 2.0 MB/s. Cause unknown; the virtual machine may be part of it |
| Ctrl+C during heavy output | ≤ 1000 ms | 94–494 ms |
| tmux still running after the app closes | must pass | Still there after 22 minutes on **WSL1**. **Not tested on WSL2** |
| Memory when idle | no target set on Windows | About 370 MB working set, including WebView2 |
| Input methods, CJK alignment, copy and paste | no blocking problem | Not tested |

With four panes producing output at once, the prototype was much slower on Windows. That is why the first version leaves split panes out.

## What the first version will do

**Planned**

- Find the WSL distribution and its tmux, and explain what to install when something is missing
- Sidebar with sessions grouped by folder, search, and the windows of each session
- Terminal with search, clickable links, copy and paste, and Windows Terminal-style shortcuts
- Reconnect after sleep, and rebuild sessions and folders when the tmux server is gone
- A ports view: which pane holds a port, jump to it, stop it with Ctrl-C

**Later**

- Split panes side by side. The first version shows the active pane and how many others there are; tmux keeps them all running
- Runbook, shell hook, per-session command history, File Explorer menu
- SSH hosts, and Linux as a desktop platform

**Not planned for the first version:** PowerShell or cmd sessions without WSL. [psmux](https://github.com/psmux/psmux) describes itself as a native Windows multiplexer that speaks tmux's control-mode protocol. We have not tried it; a report on how well it works with `-C` would be useful.

## How you can help

Comment on an existing issue or [open one](https://github.com/InventoWise/imux/issues/new/choose) with a title starting with `Windows:` before you start, so two people don't do the same work. English and Chinese are both fine.

### With a Windows PC and WSL2, no code needed

**Does tmux survive on WSL2?** This is the result we need most. WSL [shuts down idle distributions](https://learn.microsoft.com/windows/wsl/wsl-config) after 15 seconds by default (`instanceIdleTimeout`), and we don't know whether a running tmux server counts as idle.

1. Install tmux in your distribution. Close Docker Desktop, VS Code and every WSL terminal, because they keep WSL awake and hide the problem.
2. In PowerShell, with your distribution's name (`wsl -l -v` lists them, and shows whether it is version 2):

   ```powershell
   wsl.exe -d Ubuntu-24.04 --exec tmux -L imux-test new-session -d -s keepalive "sleep 7200"
   ```

3. Wait without running any `wsl` command. Try 30 seconds, 5 minutes and 20 minutes, starting from step 2 each time.
4. Check. The first command does not start WSL, so it shows whether the distribution was still running:

   ```powershell
   wsl.exe -l --running
   wsl.exe -d Ubuntu-24.04 --exec tmux -L imux-test ls
   ```

   `keepalive` in the second output means it survived. `no server running` means it did not.
5. Clean up. This only touches the test server:

   ```powershell
   wsl.exe -d Ubuntu-24.04 --exec tmux -L imux-test kill-server
   ```

Report both outputs for each wait, plus `wsl --version`, your Windows version, and the contents of `%UserProfile%\.wslconfig` if you have one.

**Run the prototype.** This takes no coding either, but you need Rust with the MSVC toolchain and Bun 1.3 or later on Windows, and tmux 3.3 or later in the distribution. It measures typing and output speed, which we have only for WSL1 so far, and then checks whether tmux is still there 30 seconds and 5 minutes after the app has closed. Close Docker Desktop, VS Code and every WSL terminal first, then in PowerShell:

```powershell
git clone https://github.com/InventoWise/imux.git
cd imux\spikes\tauri-xterm
powershell -ExecutionPolicy Bypass -File .\windows-check.ps1 -Distro Ubuntu-24.04
```

A window opens for about a minute and closes by itself; do not type into it. Attach the new `bench-results\windows-<time>.json` and the script's output to your issue, with your processor and the same version details as above. An x64 PC with WSL2 helps most. To clean up afterwards:

```powershell
wsl.exe -d Ubuntu-24.04 --exec tmux -L imux-tauri kill-server
```

**Also useful:** which distribution and tmux version you use at work. Ubuntu 22.04 ships tmux 3.2a, below our current minimum of 3.3, and we need to know how many people that would leave out.

### On macOS or Linux, with code

- **Pipe fixtures.** The current fixtures were captured with `-CC` on a PTY. Add a `--pipe` option to `scripts/capture-fixture.sh` that captures the same scenarios with `tmux -C` over pipes. Fixtures must come from a real tmux, never be written by hand.
- **The Rust core.** Start with the line decoder and the message parser, tested against the existing fixtures. [`Sources/TmuxCore`](../Sources/TmuxCore) is the reference, and the invariants in [CLAUDE.md](../CLAUDE.md) apply to it too. Please agree on the crate layout in an issue before writing it.

### With Tauri, xterm.js or Windows experience

- How xterm.js in WebView2 behaves with Chinese, Japanese and Korean input methods, and with double-width text and emoji
- Reading the list of WSL distributions reliably, including on Windows in other languages, where `wsl -l -q` prints UTF-16
- Keeping several busy terminals smooth in one WebView2 window

Large pull requests for the interface are too early: step 1 can still change the design. See [CONTRIBUTING.md](../CONTRIBUTING.md) for how changes are reviewed.
