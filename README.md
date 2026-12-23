<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a></p>

<p align="center">
  <img src="assets/icon/imux-icon-1024.png" width="128" alt="iMux icon">
</p>

<h1 align="center">iMux</h1>

<p align="center">
  <b>tmux without learning tmux.</b><br>
  A native macOS terminal whose sessions live in tmux — quit, crash or update the app and every shell keeps running.
</p>

<p align="center">
  <a href="https://github.com/InventoWise/imux-releases/releases/latest">Download</a> ·
  <a href="https://imux.iboto.org">Website</a>
</p>

---

<p align="center">
  <img src="docs/images/en/window.png" width="900" alt="iMux window: sessions grouped by project on the left, a running dev server on the right"><br>
  <sub>Illustrations drawn from the real interface, with made-up projects.</sub>
</p>

## Why iMux

Most terminals own your shells: close the window and the work is gone. tmux solves that, but asks you to learn prefix keys and `attach`/`detach`.

iMux is a GUI front end for tmux, connected through tmux **control mode** (`tmux -CC`). tmux remains the single source of truth for sessions, windows and panes; iMux stores no navigation state of its own. That means:

- **Nothing is lost when the app goes away.** Quit, relaunch, or install an update — sessions, panes and the programs running in them are still there.
- **It's the same tmux you already use.** Sessions created in iMux show up in `tmux ls` in any other terminal, and vice versa.
- **No tmux knowledge required.** Create, rename, split and close with the mouse and familiar shortcuts.

## Features

<table>
<tr>
<td width="50%" valign="top">
<img src="docs/images/en/status.png" alt="See which terminal needs you">
<h4>See which terminal needs you</h4>
The sidebar marks failed commands, programs that quit, errors printed by a server that is still running, and memory per session (from 100MB; red from 1GB).
</td>
<td width="50%" valign="top">
<img src="docs/images/en/ports.png" alt="Find out who holds a port">
<h4>Find out who holds a port</h4>
When a port is already in use, iMux finds the program, its folder and its terminal. Go there, stop it or restart it. All listeners: <kbd>⇧⌘P</kbd>.
</td>
</tr>
<tr>
<td width="50%" valign="top">
<img src="docs/images/en/scripts.png" alt="Run package.json scripts from a menu">
<h4>Run package.json scripts from a menu</h4>
Right-click the terminal, a session or a folder to list the scripts. pnpm, yarn, bun or npm is picked for you, and iMux asks before stopping a running program.
</td>
<td width="50%" valign="top">
<img src="docs/images/en/runbook.png" alt="Bring everything back after a restart">
<h4>Bring everything back after a restart</h4>
The Runbook (<kbd>⇧⌘R</kbd>) remembers the servers, tunnels and watchers you run, with their folders. Rebuild your sessions and start the commands again.
</td>
</tr>
<tr>
<td width="50%" valign="top">
<img src="docs/images/en/files.png" alt="Browse files without cd and ls">
<h4>Browse files without cd and ls</h4>
Click the path above the terminal. Search, sort, show hidden files, send the terminal to a folder, or right-click a file to view, follow or edit it.
</td>
<td width="50%" valign="top">
<img src="docs/images/en/mouse.png" alt="Use the mouse like in any Mac app">
<h4>Use the mouse like in any Mac app</h4>
Selecting text copies it. ⌘-click opens links, <kbd>⌘F</kbd> highlights every match, and clicking in the command you are typing moves the cursor (with the optional shell hook).
</td>
</tr>
</table>

### Hand a terminal to your coding agent

Right-click a session, choose **Copy tmux api ($8)** and paste it to Codex, Claude Code or any agent that can run shell commands. It works in that terminal with ordinary tmux commands; you see every line and can step in at any time. The ID stays the same when you rename the session.

<p align="center"><img src="docs/images/en/agent.png" width="900" alt="Hand a terminal to your coding agent"></p>

### Also included

- **Sidebar search** by session, window and folder name; **quick launch** (<kbd>⇧⌘K</kbd>) for any saved command.
- **Command history per session**, plus exit code and duration of every command, with the optional zsh / bash hook.
- **Open in iMux** from the Finder right-click menu.
- **Switches to English input** when you enter the terminal with a Chinese input method on.
- **Asks before it ends anything**: killing a session lists the programs that will stop, and Cancel is the default.
- **Secrets stay out of the Runbook**: tokens and passwords passed as options are removed before a command is saved.
- **Explains `^[[A`**: when a program is not reading the keyboard, iMux says which one and how to end it.
- **In-app updates** with [Sparkle](https://sparkle-project.org), installed on quit so running sessions are never interrupted.
- Native rendering via [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm); English and Simplified Chinese; light and dark.

## How it compares

If your current terminal already does what you need, keep it. This is where they differ.

| | iMux | iTerm2 | Warp | Wave | macOS Terminal |
|---|---|---|---|---|---|
| **You quit the app** | Programs keep running | ⌘Q stops them by default; they survive a crash or an update, or when started in `tmux -CC` | Windows, tabs and recent output come back; running programs do not | Local programs run while Wave is open; durable sessions cover SSH | Programs are stopped |
| **Your Mac restarts** | Sessions and folders are rebuilt; commands start again when you confirm | Windows and their contents come back | Windows, tabs and recent output come back; saved tab configs can run commands | Saved workspaces come back with tabs, layout and history | macOS can reopen the windows |
| **tmux** | Built on it, no commands to learn | Native windows after you type `tmux -CC` | Runs as an ordinary program | Runs as an ordinary program | Runs as an ordinary program |
| **A port is taken** | Names the program, folder and terminal; stop or restart it there | — | — | Process list with signals, no ports | — |
| **package.json scripts** | Listed in the right-click menu | — | — | — | — |
| **Built-in AI** | None; hand a terminal to your own agent | AI chat with your own key | Yes, a built-in agent | Yes, with your own key | — |
| **Runs on** | macOS 14+ | macOS | macOS, Windows, Linux | macOS, Windows, Linux | macOS |
| **Account and source** | No account; open source | No account; open source | Account optional; open source client | No account; open source | Part of macOS |

**Pick something else if**

- you want AI built into the terminal: **Warp** or **Wave**
- you work on Windows or Linux: **Warp** or **Wave** ([iMux for Windows](docs/windows.md) is planned, not available yet)
- you know tmux and want every option to be adjustable: **iTerm2**

<sub>Checked against official documentation on December 22, 2026. “—” means those documents do not describe such a feature. Sources: <a href="https://iterm2.com/documentation-restoration.html">iTerm2 restoration</a>, <a href="https://iterm2.com/documentation-tmux-integration.html">iTerm2 tmux</a>, <a href="https://docs.warp.dev/terminal/sessions/session-restoration/">Warp sessions</a>, <a href="https://docs.warp.dev/terminal/windows/tab-configs/">Warp tab configs</a>, <a href="https://docs.waveterm.dev/durable-sessions">Wave sessions</a>, <a href="https://docs.waveterm.dev/widgets">Wave widgets</a>, <a href="https://support.apple.com/guide/terminal/change-profiles-shell-settings-trmlshll/mac">Apple Terminal</a>. Something out of date? <a href="https://github.com/InventoWise/imux/issues">Tell us</a>.</sub>

## Requirements

- macOS 14 Sonoma or later (Apple silicon and Intel)
- tmux 3.3 or later — iMux uses the tmux on your machine and does not bundle one: `brew install tmux`. If tmux is missing or too old, iMux shows the exact command to install or upgrade it.

## Install

Download `iMux-<version>.dmg` from the [latest release](https://github.com/InventoWise/imux-releases/releases/latest), open it and drag iMux into Applications. Builds are signed with a Developer ID and notarized by Apple.

## Build from source

Developed and tested with Xcode 26.3 (Swift 6.2). Older Swift 6 toolchains may work but are not tested.

```bash
git clone https://github.com/InventoWise/imux.git
cd imux
swift build
./scripts/run-app.sh            # bundles .build/iMux.app and launches it
```

`run-app.sh` connects to your real default tmux server. To experiment without touching it, use an isolated socket:

```bash
MUX_SOCKET=imux-dev .build/iMux.app/Contents/MacOS/iMux
```

Builds from `.build/` never check for updates.

## Tests

```bash
scripts/gate.sh                 # picks the right tier from your diff (docs-only → skip, UI/logic → unit tests, core → everything)
swift test --filter 'TmuxCoreTests.TmuxEscapingTests'
```

End-to-end suites start real tmux servers on private sockets named `imux-*`; they never touch your default server. See [CONTRIBUTING.md](CONTRIBUTING.md) for details.

## Architecture

```
TmuxCore      control-mode protocol: frame decoder, parser, command queue, event dispatcher (no dependencies)
TmuxRender    tmux output → SwiftTerm
PortForensics lsof / ps / docker → which pane owns a port (Foundation only)
CommandBook   process observation → runbook entries (Foundation only, pure rules)
IMuxUI        SwiftUI app: connection, sidebar, panes, settings (a library, so it can be tested headless)
IMuxUpdater   Sparkle integration
IMuxApp       main.swift only
```

Design notes: [docs/mux-design.md](docs/mux-design.md) · Shell hooks: [docs/shell-integration.md](docs/shell-integration.md) · Release notes: [docs/release-notes](docs/release-notes)

## Windows version: help wanted

iMux runs on macOS only today. A Windows app that connects to tmux inside WSL is planned: a prototype has been measured, and the product itself has not been started. [The plan and current status](docs/windows.md) lists what is done, what comes next and what you can pick up.

You don't have to write code. The result we need most is whether tmux survives on **WSL2** after every window is closed, which takes a Windows PC and a few commands. Rust, Tauri and xterm.js experience is just as welcome.

## Contributing

Issues and pull requests are welcome — please read [CONTRIBUTING.md](CONTRIBUTING.md) first. Security problems: see [SECURITY.md](SECURITY.md).

## License

iMux is licensed under the [Apache License 2.0](LICENSE). The iMux name and icon are trademarks of InventoWise LLC and are not covered by the license — forks must ship under a different name and icon. Third-party notices are in [NOTICE](NOTICE).
