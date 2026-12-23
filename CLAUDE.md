# CLAUDE.md

iMux: a tmux-first GUI terminal for macOS. SwiftUI + SwiftTerm, connected through `tmux -CC`; **tmux is the single source of truth for sessions/windows/panes**, and iMux keeps no navigation state of its own.

Design: `docs/mux-design.md` (a `§N` in comments mostly refers to it). The design specs and plans (`docs/superpowers/{specs,plans}/`) and the phase retrospectives (`docs/phase*-notes.md`, `docs/port-forensics-notes.md`) were not published with the open-source release; references such as "spec 2026-10-16-…" in comments are kept as provenance.

## Commands

```bash
swift build                                                  # all targets (Swift 6, macOS 14+)
./scripts/run-app.sh [debug|release]                         # package .build/iMux.app and launch; an existing instance is Quit first
MUX_SOCKET=imux-dev .build/iMux.app/Contents/MacOS/iMux      # isolated socket; by default it connects to the user's real default server
swift run imux-spike doctor                                  # tmux path and version (minimum 3.3)
scripts/release.sh 0.2.0 --dry-run [--skip-tests]           # release rehearsal: universal + ad-hoc signing + appcast, no notarization or upload; drop --dry-run for a real release (DMG for people to download, zip for Sparkle; --dmg-only adds a DMG to an already-shipped version)
scripts/update-e2e.sh [--keep]                               # in-app update end to end (local appcast + isolated socket + e2e bundle id): T1 sessions survive, T2 Quit cleanup, T5 bad signature refused

swift test --filter 'TmuxCoreTests.TmuxEscapingTests'        # by type name, not by @Suite display name
swift test --filter 'PortWindowTests|PortPanelWhileOpenTests'
MUX_ACCEPT=1 swift test --filter ClaudeCodeAcceptance        # acceptance tests skipped by default
MUX_SOAK=1 swift test --filter IntegrationSuite               # Phase 0 soak tests skipped by default (about 2 minutes)
scripts/gate.sh [--dry-run]                                  # run the gate tier chosen from the changes (skip / quick / main / full)
scripts/soak.sh [minutes]                                    # release + RSS/CPU -> docs/soak-*.csv
scripts/capture-proc-fixtures.sh                             # process-table fixtures (isolated server + expect, no TTY needed; needs node: the environment of Apple-shipped binaries is invisible to other processes)
swift run imux-spike capture-procs --bench 100               # time of one collector round
```

Three gate tiers (spec 2026-10-24-imux-gate-tiers-design): `scripts/gate.sh [--level=auto|skip|quick|main|full] [--base=<ref>] [--dry-run]`. By default the tier is chosen automatically from the changes between `origin/main` and the working tree:

- Docs-only changes and prototypes (`spikes/`, outside the Swift package): skip. CI uses the same rule on pull requests to leave out the Swift build; pushes to main always run everything, because a newer push cancels the run in progress.
- UI / pure logic / PortForensics / unit tests: quick (build + all unit tests, about 10 seconds).
- Feature files guarded by end-to-end tests: main (additionally runs that area's end-to-end tests; area = `GateArea`: session / commandBook / shell / tmuxSetup).
- Core (TmuxCore, TmuxRender, test infrastructure, `Package.swift`, and the IMuxUI connection / pipeline / episode / model / rendering / keyboard-input files, listed in `CORE_IMUXUI` in `gate.sh`): full.

Run `scripts/gate.sh` when finishing a task, before committing. A release picks its tier from the changes since the previous tag via `release.sh` (`--full-tests` forces the full tier). Exit codes: 0 pass / 1 code is red / 2 environment problem. There is no lint/format. For long test runs use `swift test > log 2>&1`. `scripts/capture-fixture.sh` depends on `script(1)` and fails silently without a TTY; run it in a real terminal.

## Architecture

Targets: `TmuxCore` (protocol, no dependencies) -> `TmuxRender` (+ SwiftTerm) -> `IMuxUI` (+ `PortForensics`, `CommandBook`) -> `IMuxApp` (only `main.swift`). The GUI lives in a library so it can be tested headless.

- `PortForensics` depends only on Foundation (lsof/ps/docker -> pane).
- `CommandBook` depends only on Foundation (libproc process probing -> command entries; the rules are all pure functions).
- Collection: `CommandObserver` scans every 10 seconds -> `ObservationLedger` -> `CommandBookStore`.
- The sidebar icon's foreground process and the process tree are handled separately by `PaneProcessWatcher` (kqueue process events, coalesced per pane over 30 ms, keeps up in about 35 ms) and written into `PaneProcesses`; its lifecycle follows `CommandObserver.start/stop`. On the tmux snapshot side, `PaneStatusSubscription` (format subscription, <=1 s) is the fallback.
- `TmuxTestSupport` is for tests only; `IMuxSpikeCLI` is the Phase 0 protocol probe.

Pipeline:

- `TmuxDiscovery` (`MUX_TMUX_PATH` -> login shell `command -v tmux` -> candidate paths) -> on a PTY `tmux -L <socket> -CC attach-session` -> `ControlFrameDecoder` -> `ControlMessageParser`.
- Replies are paired FIFO (`TmuxCommandQueue`); events are broadcast by `TmuxEventDispatcher` (`AsyncStream`, single consumer).
- `IMuxSession` (`@MainActor`, with `+Episode`/`+Panes`/`+Sessions`/`+Windows`/`+Ports`): `%output` -> `PaneGroupController` -> `TerminalSink`; structure events -> `StateReconciler` -> `AppModel.apply`.
- Visibility uses `refresh-client -A '%pane:on/off'`.
- Switching windows is an **Episode**: create a new renderer -> close the stream -> `PaneStateRestorer` (capture-pane + formats) -> open the stream; panes do not share VT state.
- TmuxCore types are actors; the renderers / `IMuxSession` / `AppModel` / `CommandPipeline` run on the MainActor.

### Own state

iMux keeps no navigation state: the main area = the current window of the session selected in the sidebar (exactly 0 or 1 on screen), and several sessions on one screen use tmux panes (spec 2026-10-15). The UserDefaults `SessionGroups` of older versions is neither read, written nor deleted (so a rollback works).

tmux cannot tell what "iMux changed", so user options are used:

- `@imux_pinned`: a window pinned by an older version, handed back at startup by `healStalePins`. The hand-back uses `set -uw window-size`; never use `resize-window`, which leaves a window-level `manual` and from then on the window no longer follows `refresh-client -C`.
- `@imux_window_size_migrated`: server-global, the marker for the one-time removal of all window-level `window-size` settings.
- `@imux_detach_on_destroy`: turns off `detach-on-destroy` (otherwise `exit` takes the control connection with it); `applicationWillTerminate` restores it on Quit. Exiting must go through Quit; never send a signal.

### Settings page (`SettingsView`)

- An in-window overlay: left column with grouped navigation + search, right column with the content, an × at the top right, corner radius 10. `.sheet` is not used because the system sheet's corner radius is fixed at about 20 pt.
- Entry points: the "Settings" row at the bottom of the left column (opens a popover upward) and the app menu item "Settings… ⌘,". New settings go in as a new case of `SettingsPage`. "General" opens by default.
- Appearance (System / Light / Dark, `AppAppearance`) lives under General and is stored in UserDefaults `AppAppearance`; it is persisted only when `main.swift` injects it.
- "Switch to English when entering the terminal" (on by default, stored in UserDefaults `TerminalSwitchesToEnglishInput`, owner decision, 2026-10-28) is also under General. When keyboard focus lands in the terminal from elsewhere (`TerminalFocus.claim`; moving between panes does not count), `TerminalFocus.onEnterTerminal` -> `KeyboardInputSource.selectASCIILayout` is called. If the current source is an input method, it switches to the system's ASCII keyboard layout (ABC / US), once and without locking (`allowedInputSourceLocales` is not used: it would make typing Chinese in the terminal impossible). It cannot control the Chinese/English mode inside an input method. The hook is installed only when UserDefaults is injected, so tests never touch the developer machine's input method. SwiftTerm's `becomeFirstResponder` is public but not open, so it cannot be hooked there.
- Interface language (`AppLanguage`) is also here. It writes `AppleLanguages` of this app's domain (the same key as the per-app language in System Settings) and takes effect after a restart.
- Localization, see spec 2026-10-16-imux-localization-design: the string keys are the English source text, and the catalogs are in each target's `Localization/Localizable.xcstrings`. After adding / removing strings run `scripts/sync-strings.py [--translations translations.json]` (the compiler extracts the keys, the catalog is synced, the .lproj files are regenerated). Fetch strings with the in-module `L10n.tr` (the literal and `L10n.tr(` on the same line); never use `Bundle.module`. Convert ports and PIDs with `String(x)` before interpolating, otherwise they get thousands separators.

### Shell integration (`ShellIntegration.swift`, settings page "Shell Integration")

- Written only when the user clicks "Set up" / "Update Hook" / "Repair Hook" / "Remove Hook" (the UI wording names the object, "hook", and avoids a bare install / update / uninstall that could be confused with the app's own upgrade). It writes `~/.config/imux/shell-integration.{zsh,bash}` and appends / removes two fixed lines at the end of the rc file (backing it up to `<rc>.imux-backup` first). Which file is written is decided on the spot by `installTargets`: for zsh it asks `zsh -c` for `$ZDOTDIR`, for bash it checks whether the login file sources `.bashrc`. Dotfiles are not touched at any other time.
- Hint at the top of the terminal area (`ShellIntegrationHint`): not installed and `@imux_exit` empty in all panes -> "Set up"; dismissing it is stored in UserDefaults `ShellIntegrationHintDismissed`.
- When the hook file is an old version, a window overlay `ShellHookUpdatePrompt` pops up once after launch (same style as the settings page; clicking the scrim does not close it) describing the new features. Choices: "Update Now" (overwrites only the hook file, not the rc), "Later" (asked again at the next launch), "Skip This Version" (stored as the hook fingerprint `ShellIntegrationUpdateHintDismissed`). If the file is already new but opened panes still run the old hook, the same overlay offers "Apply Now".
- Clicking "Update Now" / "Apply Now" once stores UserDefaults `ShellHookAutoApply`; from then on launches update and reload silently without prompting (a pane that keeps running a program never returns to the prompt, so otherwise it would prompt at every launch).
- Open shells are reloaded by `ShellHookReloader`. The hook writes the pane option `@imux_hook` = `version:pid`; from version 2 it receives USR1 and sources itself. Earlier hooks are reloaded when idle by Ctrl-C + typing `source` on their behalf; busy ones wait until they return to the prompt. When changing the hook body, increment `ShellIntegrationShell.hookRevision`. After `completePane` finishes restoring the screen it calls `IMuxSession.onPaneRestored`, and an idle zsh receives USR1 to redraw the prompt, which fills in the OSC 133 markers.
- Disk state is checked only when `main.swift` injects `makeShellInstaller`.
- The hook body and the code blocks of `docs/shell-integration.md` are verified verbatim identical by tests; changing one requires changing the other.

### Per-session command history (spec 2026-10-24-imux-per-session-history-design, hook versions 4-5)

- The hook appends every command to `~/Library/Application Support/iMux/History/<socket>/<session name>.{zsh,bash}_history` (session name: `%` -> `%25`, `/` -> `%2F`; `IMUX_HISTORY_DIR` overrides it, used by tests) and reads it with `fc -R` / `history -r` before the first prompt. It cannot be read from the rc: the shell reads the global `HISTFILE` only after finishing the startup files, which would push the session history underneath it.
- The session name comes along with the `tmux set -p @imux_exit` done at every prompt, together with `display -p`.
- From hook version 5, when a zsh swaps in the hook inside an already-open shell, `fc -lI` back-fills the commands typed before the swap (`-I` excludes the ones read in).
- iMux only reads these files (`SessionHistory`); on rename it moves the files.
- The block title bar has a chevron (`SessionHistoryButton`) to the left of "lines": it lists the latest 50 commands and is searchable. Single click selects; double click / Return replaces what has already been typed on the command line (first `send-keys C-e C-u` to clear it, then `paste-buffer -p`). When the foreground is not a shell it only copies.

### Links in the terminal

- URLs (OSC 8 or SwiftTerm's implicit detection; only http/https, `Browsers.webURL`): hovering draws an underline (`LinkHover`; SwiftTerm's `.hover` mode is not used because it would open links on a click without Command). Command-hover shows a hand cursor and Command-click opens in the default browser. The topmost group of the context menu lists the local browsers (`Browsers.installed`: the LaunchServices http handlers, minus Alternate registrations / nested / cache-directory entries).
- From macOS 26 a window without `acceptsMouseMovedEvents` receives no mouseMoved, so the terminal view turns it on when it enters the window (same for the command-hover light background).
- The hand cursor is always `imuxHandCursor`: on macOS 15+ it is `pointerStyle(.link)` (SwiftUI takes over the cursor inside the host, so AppKit cursor rects stop working); on 14 it is still a cursor rect. Cursors inside native menus cannot be changed.

### Terminal search and the terminal context menu

- The terminal search field (`TerminalSearchField`, owner decision, 2026-10-26) is leftmost in the block title bar, focused with Command-F. It searches the focused pane renderer's content (screen + local scrollback, not tmux's whole history). `TerminalSearch` computes all matches in the visible area itself and `TerminalSearchOverlay` draws them (SwiftTerm has no highlight-all), recomputed on the same triggers as the command band. Return / Shift-Return jump with SwiftTerm's `findNext` / `findPrevious` and select.
- Terminal context menu (`TerminalMenu`, owner decision, 2026-10-26) reuses the items of the file browser's context menu (`FileCommands.commandGroups` / `PathMenu` / `showInFinder`): common commands (the three `ls` items for the current directory, greyed out when the foreground is not a shell), a "Command History" submenu (latest 20; choosing one = replace it into the command line without Return), Copy / Paste / Copy Path, Show in Finder. A right click first hands focus to that pane (`FocusClaimingTerminalView.menu(for:)`). Each context menu item carries an SF Symbol (`BlockMenuItem.icon`; a submenu is `submenu`).

### Command book

- File: `~/Library/Application Support/iMux/CommandBook.json` (`CommandBook-<socket>.json` for a non-default socket, mode 0600, single-writer lock `<file>.lock`). It is in memory by default; only `main.swift` using `CommandBookStore.persistent` persists it.

### Layout (windows)

- Every column runs from the top to the bottom of the window; there is no title bar and no bottom status bar (hints, letterbox and "connecting" became the `StatusPillView` at the bottom right of the terminal area).
- Left column (default width 300, draggable 200-400, width stored in UserDefaults `SidebarWidth`):
  - At the very top is the traffic-light row (`TitleBarView`): three icons for collapsing / expanding the sidebar, the port list and the runbook. The latter two carry the selected state and badges of the former sidebar rows: an amber dot for a port conflict, and the count of running runbook entries. That they fit at the narrowest sidebar width is pinned by a test of `minimumWidth`.
  - Below it are the search bar and the session groups (`SidebarView`, rearranged 2026-10-28 after Warp's vertical tabs; the former three menu-group rows and the Command-K jump panel were removed; there is no tab bar).
  - Search bar = magnifier + borderless input, filtering sessions in place (`SessionSearch.visible`: substring, case-insensitive, matching session name / window name / start directory and current directory; no reordering; groups without hits disappear, collapsed groups temporarily expand, and a hit only on a window name keeps just those child rows). Up/Down highlight, Return opens and clears, Esc first clears and then gives the keyboard back to the terminal. It has no shortcut (the block title bar has Command-F terminal search) and does not hook the `TerminalFocus` rename guard (that is per window; sharing it with inline rename would make them cancel each other).
  - The "+" at its right end = new session in `~` (`new-session -c ~`, owner decision, 2026-10-28); its context menu adds "New Session in Folder…".
  - The bottom row is the settings entry `SidebarSettingsMenu`; when there are commands stopped along with the terminal, the restart card `SidebarRestartCard` sits above it.
- Session groups:
  - Sessions are grouped by tmux's `#{session_path}` (`SessionSection`, no stored state). The home-directory group comes first and its title is written like the zsh prompt, `tester@mac ~` (`SessionSection.localHomeTitle`; the host name is the first segment of `gethostname` = `%m`); the others are ordered by directory name. `AppModel.sessions` is the flattened order, and Command-1..9 follow it.
  - The group header is small gray text, with a divider line between groups; session rows are not indented and have a single line of text (owner decision, 2026-10-28). Selection is a light fill + thin outline rounded card (it used to be a solid accent fill). The group header "+" = `new-session -c`.
  - Command-T carries no `-c`: tmux uses the start directory of the attached session (measured). The right click of the search-bar "+" / Command-O opens the system folder picker (`DirectoryPicker`, same starting point as Command-T) and then `new-session -c`.
  - Grouping does not follow `cd` (`SessionHome`). To change group, use the session context menu / the path bar's ⋮ item "Move to the Group of the Current Folder" = `attach-session -c`, which is done only for the session the control connection is attached to (doing it for another session would switch the connection over). When the current directory is outside the start directory, the path bar shows "Outside start folder".

### Runbook (main-area `RunbookView`)

Spec 2026-10-22-imux-runbook-main-view-design: it used to be the sidebar's second tab; now, like the port view, it replaces the terminal area. Command-Shift-R / the title-bar button / the menu item "Show Runbook" toggle it; the switch is `IMuxSession.isRunbookOpen` and is not persisted. The main area is a three-way choice via `IMuxSession+MainArea` (`showTerminal` / `openRunbook` / `openPorts`); every way back to the terminal calls `showTerminal`.

- Content is split into three scopes by purpose (spec 2026-10-22-imux-runbook-scopes-design, superseding the 2026-10-16 directory groups / others):
  - "Projects" = the `projects` in the data (called "Projects" in the UI since 2026-10-22; the code and data field are still named project): one card per group, with "start all".
  - "Frequent" (default) = pinned / >=2 times / manual / running.
  - "All".
  - With a query, the scope is ignored and everything is searched flat. The scope lives in `CommandBookCoordinator.runbookScope` (not persisted). The rules are pure functions in `RunbookLayout`.
- Row naming: the row's main text is the display name `CommandNaming.displayName` (a user-given name wins; otherwise inferred from the command: ssh writes host + remote command / forwarded port, scripts write the file name, others program + at most two arguments + `:port`). The edit box puts the name on the first line, pre-filled with the name currently shown; on save, a name that is still the auto-inferred one is not stored (`EntryEditorModel.titleToSave`).
- An entry has an optional multi-line note `note` (the key is not written when there is no note, and `schemaVersion` is not bumped); it is shown on the first line of the detail and is searchable.
- Directory is demoted to a "Folder" column (last component only); the row starts with just a status dot. Columns are hidden by the main-area width (`RunbookColumns`); column headers sort in three states; a single click selects and expands `RunbookDetailView`; double click / Return is the primary action; Up/Down change the selection.
- Auto-backup (spec 2026-10-18-imux-runbook-auto-backup-design):
  - It stores sessions, not command-table entries. When there are recoverable sessions a banner `RunbookRestoreBanner` appears under the toolbar (dismissing records that batch of names; it shows again when the batch changes).
  - The data is the `autoBackup` field, not inside `projects`; it can be cleared (undoable, from the banner's context menu).
  - The snapshot rule is the pure function `refreshedBackup`: an empty snapshot does not overwrite; sessions from before a change of server identity `pid:start_time` are marked `carried` and kept, otherwise the new server's first snapshot would wipe the backup.
  - Triggers hang only on `IMuxSession.onSnapshotApplied`, `CommandObserver.afterScan`, `stop()`, `saveBackupNow` (before upgrading tmux, before confirming a server restart); no timers are added.
  - Unrestored ones are kept per window (`BackupWindow.carried`: the default name `0` colliding, and only part being restored, both rely on it).
  - Restore goes through the launch panel: for a session of the same name that is already there only the missing windows are added; windows without a command only open a shell; a new session uses the original `session_path`, and when the first window's directory differs, `respawn-pane -k -c`.
- Launch entry points: "already running" = `running.activeEntryIDs` (stopping ones do not count) ∪ `RecentLaunches.pending` (within 15 seconds of launch, not yet recognized by a scan). When launching into an existing session, an idle window of the same name is reused (`IMuxSession.idleWindow`, the criterion `isIdleShell` is injected by the coordinator).
- Auto-restore (`CommandBookCoordinator+AutoRestore`, spec §5.0): "connected -> disconnected" reconnects automatically once; when there are no sessions, the structure is rebuilt from the backup (shells only, no commands; commands go through the restart card). It is done only when the previous server had >=2 sessions: with only 1 left the user may have closed it themselves, and the control stream cannot tell them apart (measured: both are `%sessions-changed` -> `%exit`). After the user confirms a server restart on the "version mismatch" page (`serverRestartRequested`), commands are restored along with the structure.
- The old keys `SidebarTab` and `CommandPanelOpen` are neither read, written nor deleted.

### Block title bar and windows

- The block title bar has only one × at the top right, always "Killing the session" (the same `KillSessionSheet` confirmation as the left-column context menu, Cancel is the default); there is no ⋮ menu.
- Command-W closes only the focused pane split off from another (`CloseTarget`); with only one pane left it beeps.
- The left-column context menu offers no "Add Window" (the main area shows only the current window, and an added one would push the old one out).
- One command, one session (spec 2026-10-24-imux-one-command-one-session-design): the target of `IMuxSession.launch` is the command's origin session (`run(entryID:)` takes `EntryOrigin.tmux`, not the currently selected one). If it has a reusable idle window (named after this command's window name or the origin window name), the command is typed into it; otherwise a new session named after the command is opened (`LaunchPlanner.sessionName` first replaces `.` and `:` with `_`; a duplicate gets `-2`). It never does `new-window` into an existing session; only restoring from the auto-backup (`restoresLayout`) adds windows as they were.
- Window child rows in the left column (created elsewhere) have a context menu with Rename / Move to a separate session / Close (confirm first if a program is running).
- When the foreground program does not read the keyboard, arrow keys are echoed as `^[[A`; the top of the terminal area then shows an explanation and suggestion (`RawEchoHint`: the criterion is that an escape-sequence key was just sent and the pane outputs a literal `^[[` within 1.5 seconds; shells / vim do not echo, so there are no false alarms; `ssh -N` alone gets a `-fN` suggestion).

### Finder "Open in iMux" (spec 2026-10-26-imux-finder-open-design)

- A Finder Sync extension `Extensions/FinderOpen/` (not a SwiftPM target; `make-app.sh` compiles it with swiftc into `Contents/PlugIns/iMuxFinderOpen.appex`). It must have the sandbox enabled, and signing goes inside-out without `--deep` on the app.
- It encodes the directory as `imux://open?path=` (`FolderOpenURL`, the same source file for the extension and the main app, which may depend only on Foundation) and hands it to the main app; `FolderOpenRequests` queues until tmux is connected and then calls `newSession(cwd:)`.
- To try a development build, first run `pluginkit -a .build/iMux.app/Contents/PlugIns/iMuxFinderOpen.appex && pluginkit -e use -i com.inventowise.imux.FinderOpen`.

### In-app update (spec 2026-10-16-imux-in-app-update)

- Sparkle lives only in the `IMuxUpdater` target (IMuxUI and the tests do not link it). IMuxUI has the protocol `AppUpdateDriver`, the policy `AppUpdatePolicy` and the state `AppUpdates` (the settings page "About iMux"; the app menu item "Check for iMux Updates…" = open that page and then check).
- Sparkle's standard window is not used (on multiple displays it ends up on another screen and looks hung): `SparkleUpdateDriver` implements `SPUUserDriver` itself, each step is an `AppUpdatePhase` shown in the version row `AppUpdateRow`; when a new version is found in the background the left column's "Settings" row ends with "New Version". Only `main.swift` injects `makeAppUpdates()`.
- Sparkle does not start when running from `.build/`, when `MUX_SOCKET` is not the default, or when `Info.plist` has no `SUFeedURL`/`SUPublicEDKey`.
- The public key is in `assets/update/SUPublicEDKey`; the EdDSA private key exists only in the release machine's keychain (account `imux`).
- `make-app.sh` injects the version and architecture from `VERSION`/`BUILD`/`UNIVERSAL` (universal = build the two architectures separately, then `lipo`; `--arch` with both architectures goes through xcbuild and needs the Metal toolchain).

### tmux not found / version issues

- iMux does not bundle tmux (a bundled one with a different version from the user's terminal tmux cannot connect to the same server).
- When the tmux found differs in version from the running server, the page is `.versionMismatch` (`TmuxVersionMismatch`). Measured symptoms are not `protocol version mismatch`: an old server + a new client's `-CC attach` hangs with no output, and a new server + an old client gives `server exited unexpectedly`. The way out is "Use tmux X": use the one matching the server for this run, or confirm and restart the server. End-to-end test: `MUX_OLD_TMUX=<old tmux> swift test --filter TmuxVersionMismatchAcceptance`.
- When tmux is unavailable, the recovery page gives, by `TmuxProblem` (not found / version too low / `-V` timed out + whether Homebrew exists, looking only at the two prefixes /opt/homebrew and /usr/local), copyable install / upgrade commands via the pure function `TmuxSetupAdvice`; the button is "Check Again" (= `reconnect`, finds tmux again, no restart needed).
- With Homebrew, "Install / Upgrade tmux" on the same page runs a fixed `brew install|upgrade tmux` by iMux itself (`TmuxInstallAction` + `TmuxInstallRunner`, streaming output, cancellable, automatic re-detection on success). Without Homebrew, "Install in Terminal…" writes a `.command` and hands it to Terminal (installing Homebrew needs a password, which iMux does not do for you).
- When tmux is unavailable, the app re-detects automatically when it returns to the foreground.
- The "no available sessions" page (trimmed 2026-10-24) offers only "Restore the Last N Sessions…" (when a backup exists; the list adds lost commands the backup did not cover; with no backup it is "restart the commands that were running last time…", `CommandBookCoordinator.RecoveryRestore`) and "New Session"; it has no "Reconnect": the app re-detects when it returns to the foreground (a session created by `tmux new` elsewhere gets connected), and does nothing while the launch panel is open.
- The tmux row of "About iMux": when tmux was installed by Homebrew (only /opt/homebrew and /usr/local are recognized) and `brew info` says there is a new version, it offers "Upgrade tmux" (`TmuxUpgrade`). It runs `brew upgrade tmux` in the visible session `imux-upgrade-tmux` (`remain-on-exit` set by the same command that creates the session; with `HOMEBREW_NO_INSTALL_CLEANUP=1` to keep the old version, so the "version mismatch" page can find the matching one in the Cellar); on success the session is closed and the view returns to where it was, on failure it is kept.
- The server row, when the server is older than the tmux on disk, explains that "it is replaced only after all sessions are closed" and offers "Restart tmux Server…" (2026-10-22): the list comes from the snapshot (`ServerRestartPlan.from`), with the same confirmation as the version-mismatch page; after confirming, `restartServerWhileConnected` records `serverRestartRequested` and sends `kill-server` through the pipeline without waiting for a reply; after the disconnect the coordinator reconnects automatically and restores commands along with the backup.
- tmux is re-found on every launch / reconnect; it is not cached.

### Port view (`PortsView`, spec 2026-10-16-imux-port-view-design)

- Toggled by the port-list button in the title bar / Command-Shift-P, replaces the terminal area (the terminal is only hidden, not rebuilt). It lists all TCP listeners (ascending by port number by default), and clicking a row expands the detail.
- Opening it from the port-conflict banner, or from the port-list button when there is a conflict, fills that port into the filter box (`PortForensicsModel.pendingFilter`).
- Services in a pane have "Stop (Ctrl-C)" / "Restart" (shared with memory reclaim through `stopPane`).
- Also: Command-Shift-K quick-launch overlay (`QuickLaunchView`), and the menu-bar "Command" menu (`CommandMenu`).
- File `schemaVersion` is 5 (5 added `autoBackup`; from 4 on "scenes" were renamed "projects", the field is `projects`, and reading an old file still accepts `scenes`).

## Invariants (violating them causes real bugs)

- **Never touch the default server.** Tests use `-L imux-*`, and cleanup goes through `TmuxSocketReaper` (enforces the `imux-` prefix, based on the process table). Never `pkill tmux` or kill processes by executable name. `list-sessions` exiting 0 with empty output = the server is alive with no sessions, not exited.
- **Commands go only through the pipeline.** Use the no-reply `IMuxSession.enqueue`, or `runDirect` when a reply is needed; do not add new direct calls on `client`. Having both paths once let a direct `-A on` overtake the pipeline's `-A off`, leaving the pane permanently black.
- **Disconnecting must not wait for a server reply** (the server may already be frozen).
- **Async code carries the epoch guard** `guard self.connectionEpoch == epoch`, and re-checks it before spawning a process / connection. The dispatcher is created anew for every connection, and subscribers must be registered before `start(consuming:)`, otherwise events are lost and tmux does not resend them. At the end of a test, call `session.invalidate()` synchronously and then `shutdown()`.
- No pane-level `resize-pane` (it squeezes neighbors to 1 column); `refresh-client -C` is given only for the episode's group. Do not use `detach-client -s <session>` (it cuts your own control connection).
- In formats, user fields (session/window names) go in the last cell, with a bounded number of splits. Do not hardcode external tool paths.
- Layout is read only through the control connection, and the client flag `new-layouts` is not set: since tmux 3.8, `#{window_layout}` for a one-shot command-line client defaults to JSON (`{"V":2,...}`) while `TmuxLayout.parse` accepts only the classic format (measured 2026-10-22).
- Parser / port fixtures must be captured for real, never hand-written: `scripts/capture-fixture.sh` -> `Tests/TmuxCoreTests/Fixtures/`; `scripts/capture-port-fixtures.sh` (with the redaction gate) -> `Tests/PortForensicsTests/Fixtures/`.
- **The collector does not pause when the window is occluded** (the opposite of the port panel); it must be `stop()`ped when tearing down.
- **Before connecting, only two one-shot tmux processes are allowed:** `firstSessionName` and `TmuxBootstrap`. The latter starts the server and must use the environment of `TmuxLocale.utf8Hardened`, otherwise all panes run in the C locale. The only exception is the version-mismatch page (`IMuxSession+VersionMismatch.swift`: the `-V` / `list-sessions` when looking for a matching tmux, the `list-panes` run only after the user clicks, and the `kill-server` after confirmation), which likewise goes through `BoundedSubprocess`.
- **Subprocesses never wait forever on the main thread.** Synchronous one-shot tmux commands go through `BoundedSubprocess` (wait for process exit, not pipe EOF): the tmux client hands stdout to the server to write directly, and when the server is frozen the write end stays open, so neither `readDataToEndOfFile` nor the timeout of `SystemProcessRunner` can cover it (measured with SIGSTOP).

## Testing

swift-testing only. A suite that starts a real tmux must be tagged `.tmux(area)` (`Tests/IMuxUITests/GateArea.swift`; the environment variable `MUX_GATE_AREAS` selects areas, unset = run all); an untagged one is turned red in the quick tier by the `MUX_TMUX_PATH` stand-in. A new source file that enters the connection / rendering path goes into `CORE_IMUXUI` of `gate.sh`; if an end-to-end test goes through it, it goes into the matching `AREA_*`. The Phase 0 soak tests (gate 3 flow control, gate 4 long-run stability) run only with `MUX_SOAK=1`.

- `TmuxCoreTests` / `PortForensicsTests`: fixture unit tests, can run in parallel.
- `TmuxIntegrationTests`: real tmux `imux-spike-<uuid>`; the parent suite `IntegrationSuite` is `.serialized` (the latency/soak tests measure whole-process resources).
- `IMuxUITests`: `IMuxSession` + `imux-ui-<uuid>`, one Harness per file.

As soon as the test process loads, `TestShellIsolation` (a C constructor) points `ZDOTDIR` at an empty temp directory: the zsh started by tests reads no developer dotfiles and writes no `~/.zsh_history` (verified by `ShellHistoryIsolationTests`). When setting `environment` for a subprocess, derive it from `ProcessInfo.processInfo.environment`; building it from scratch drops this. The login-shell probe of `TmuxDiscovery` likewise cannot read dotfiles: when tmux is not in the fallback paths, set `MUX_TMUX_PATH`.

For hangs / slowness, first check `pgrep -fl 'tmux -L imux-'`. `PortWindowTests` / `PortPanelWhileOpenTests` use wall-clock limits and turn randomly red under full parallel load: run that suite in isolation first; if it is still red, compare against a clean HEAD, and only when the two disagree is it a regression.

## Conventions

Comments, documentation and commit messages are written in English, with Conventional Commits. Chinese appears only in the localization catalogs, `README.zh-CN.md` and `site/zh/`. Comments record the "why" and measured evidence (tmux version, numbers); when behavior changes, change the comments with it, and a rotten comment is treated as a defect.
