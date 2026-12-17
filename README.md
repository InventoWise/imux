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

<!-- Screenshot: put a 2x PNG at docs/images/screenshot.png and uncomment.
<p align="center"><img src="docs/images/screenshot.png" width="900" alt="iMux window"></p>
-->

## Why iMux

Most terminals own your shells: close the window and the work is gone. tmux solves that, but asks you to learn prefix keys and `attach`/`detach`.

iMux is a GUI front end for tmux, connected through tmux **control mode** (`tmux -CC`). tmux remains the single source of truth for sessions, windows and panes; iMux stores no navigation state of its own. That means:

- **Nothing is lost when the app goes away.** Quit, relaunch, or install an update — sessions, panes and the programs running in them are still there.
- **It's the same tmux you already use.** Sessions created in iMux show up in `tmux ls` in any other terminal, and vice versa.
- **No tmux knowledge required.** Create, rename, split and close with the mouse and familiar shortcuts.

## Features

- **Session sidebar** grouped by project directory, with inline search (session, window and directory names).
- **Native terminal rendering** via [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm): links (⌘-click), search (⌘F), right-click menu, per-session command history.
- **Shell integration** (zsh / bash, opt-in): exit status and duration of every command, failed commands marked in the sidebar.
- **Ports view** (⇧⌘P): every TCP listener on the machine, which pane owns it, and one-click stop / restart when a port is already taken.
- **Runbook** (⇧⌘R): commands iMux has seen you run, grouped by project; start them again with one click, restore the last set of sessions after a reboot.
- **Quick launch** (⇧⌘K) and a Finder extension: *Open in iMux* on any folder.
- **In-app updates** with [Sparkle](https://sparkle-project.org); installed on quit so running sessions are never interrupted.
- English and Simplified Chinese UI; light and dark appearance.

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

## Contributing

Issues and pull requests are welcome — please read [CONTRIBUTING.md](CONTRIBUTING.md) first. Security problems: see [SECURITY.md](SECURITY.md).

## License

iMux is licensed under the [Apache License 2.0](LICENSE). The iMux name and icon are trademarks of InventoWise LLC and are not covered by the license — forks must ship under a different name and icon. Third-party notices are in [NOTICE](NOTICE).
