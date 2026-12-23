# Contributing to iMux

Thanks for your interest! This document covers how to build, test and send changes. Issues and pull requests may be written in English or Chinese.

## Before you start

- **Bugs:** open an issue with the template. Include macOS version, `tmux -V`, iMux version, and steps to reproduce.
- **Features or larger changes:** open an issue first so we can agree on the approach before you write code. iMux deliberately stays small; some ideas will be declined because they conflict with the design below.
- **Windows version:** see [docs/windows.md](docs/windows.md) for the plan, the current status and the tasks that are open now.

## Design principles (please read)

- **tmux is the only source of truth** for sessions, windows and panes. iMux does not keep its own navigation state. If a feature needs to remember something about a tmux object, store it as a tmux user option (`@imux_*`), not in UserDefaults.
- **All tmux commands go through the control-mode pipeline** (`IMuxSession.enqueue` / `runDirect`). Do not spawn extra tmux clients; two paths racing each other has caused real bugs.
- **Never touch the user's default tmux server in tests.** Tests use sockets named `imux-*`.
- **Disconnects never wait for the server**, and async work is guarded by the connection epoch.

[CLAUDE.md](CLAUDE.md) is the detailed engineering handbook with the full list of invariants and their reasons; it is also what AI coding agents read. Some notes reference design specs that were not published with the source.

## Build and run

```bash
swift build
./scripts/run-app.sh                                         # bundle and launch .build/iMux.app
MUX_SOCKET=imux-dev .build/iMux.app/Contents/MacOS/iMux      # isolated tmux socket
```

## Tests

Tests use **swift-testing** only.

```bash
scripts/gate.sh               # tier chosen from your diff against origin/main
scripts/gate.sh --level=quick # build + all unit tests, no tmux (~10 s)
scripts/gate.sh --level=full  # everything, serial
swift test --filter 'TmuxCoreTests.TmuxEscapingTests'        # by type name
```

- A suite that starts a real tmux must be tagged `.tmux(<area>)` (see `Tests/IMuxUITests/GateArea.swift`); untagged ones fail the quick tier on purpose.
- Parser and port fixtures must be **captured from real tools**, never hand-written: `scripts/capture-fixture.sh` (needs a real terminal) and `scripts/capture-port-fixtures.sh` (redacts secrets and your username automatically).
- If tests hang, check for leftover servers: `pgrep -fl 'tmux -L imux-'`.

## Localization

UI strings use English source keys. After adding or removing strings, run `scripts/sync-strings.py` and add the Simplified Chinese translation. Use `L10n.tr` inside a module, not `Bundle.module`.

## Pull requests

- One logical change per PR, with tests for behavior changes.
- [Conventional Commits](https://www.conventionalcommits.org/) (`fix:`, `feat:`, `refactor:`, `docs:`, `chore:`).
- Comments explain *why*, ideally with the measured evidence (tmux version, numbers). Update comments when behavior changes.
- CI must be green.

## License of contributions

By submitting a contribution you agree that it is licensed under the [Apache License 2.0](LICENSE), as described in section 5 of the license. No CLA is required.
