> Historical design document (v0.3, 2026). Parts are outdated; the code and CLAUDE.md are authoritative. Code comments cite its sections as §N.

# iMux — tmux-first GUI Terminal Workspace

## Product and Technical Design Document v0.3

**Positioning:**
A desktop application that uses **tmux as the single persistence engine for Session / Window / Pane**, while offering a modern GUI terminal experience.

Core idea:

> **tmux without learning tmux.**

Users do not need to remember any tmux commands such as `tmux ls`, `attach`, `Ctrl+B` or `split-window`.

iMux provides:

* Session Sidebar
* Workspace / Group
* GUI Tabs
* GUI Split Panes
* Native Terminal Rendering
* Session Persistence
* Mouse operation
* Rename / Create / Kill
* Multiple windows / multiple displays
* Later: Windows + WSL
* Later: Remote SSH + tmux

iMux **does not reimplement a multiplexer**; all long-running state still belongs to tmux.

---

# 0. Revision Notes

## v0.3 (2026-08-10) — Phase 0 measurements written back

The Phase 0 protocol spike is complete: 18 tasks, 82 tests all green, all four gates met, verdict **GO**. Full data is in [phase0-go-no-go.md](phase0-go-no-go.md).

The implementation uncovered **12 protocol facts that this document had not recorded**, 6 of which would cause functional defects. All the key points follow (see the Go/No-Go report for the detailed table):

| Section | Fact to know |
| --- | --- |
| §8 | control mode **must run on a PTY** (a pipe fails with `tcgetattr failed`); and `cfmakeraw` must be used to turn off line-discipline echo, otherwise the parser reads the commands it sent itself |
| §9 | The output as a whole is wrapped in DCS (`ESC P 1000 p` … `ESC \`), with CRLF line endings; the **command number of `%begin` is field 2**; **a command output line can start with `%`** (that is what a pane id looks like), so the parser must track block context, otherwise a `list-panes` result is swallowed line by line |
| §9 | At the moment of attach tmux sends an **unsolicited block (flags=0)**, while command replies have flags=1. Without telling them apart the first waiter is stolen and every later reply is off by one |
| §9 | Writing a command out must complete **synchronously within the same critical section** as registering its waiter. Throwing the write into a stray Task lets concurrent commands arrive in a different order than they were registered, which breaks FIFO matching |
| §11 | `saved_cursor_x/y` returns an **empty string** rather than `0` on a new pane |
| §12 | kill-window emits **`%unlinked-window-close`**, not `%window-close`; `%layout-change` carries **three** arguments |
| §14 | SwiftTerm's default `regionalIndicatorWidth` **differs** from tmux's wcwidth; it must be set explicitly to `.narrow`, otherwise the cursor is misplaced on emoji/CJK lines |
| §15 | `%output` is raw byte passthrough, while `capture-pane` is a **semantic re-render** by tmux (measured: tmux normalizes `\033[0m` into `\033[39m`). Fidelity comparison must compare the **rendered cell state**, not bytes |
| §15 | **Any capture-based rebuild must be atomic with respect to the delta stream** (close the stream → rebuild → reopen the stream). Measured: attaching Claude Code shifted the whole screen by one line, and the root cause was the pump still feeding `%output` during the rebuild |
| §16.7 | Shift+Enter **does not need** server-side `extended-keys on` — measured to insert a newline correctly when it is off too. The "one-click enable" in §59.1 is downgraded to optional |
| §18 | **`%pause` never fired** in measurements — the client consumes fast enough (lag 1–2 ms). The recovery logic was driven and verified by **injecting** `.pause` (1200+ deltas withheld, 0 leaked); "under what load tmux pauses" has still not been observed |
| §12 | **`client.events` is a unicast AsyncStream** — multiple consumers split the events (measured: 10 commands split 8/4). The GUI's renderer / reconciler / flow controller are three independent subscribers and must fan out through `TmuxEventDispatcher` |
| §28 | The repository's default `* text=auto` normalizes the CRLF in fixtures; it must be excluded with `.gitattributes` |
| §28 | The test framework is **Swift Testing**, not XCTest. Integration tests must be wrapped in one `@Suite(.serialized)` parent suite — `.serialized` applies recursively to descendants; otherwise the default parallelism pollutes the two measurement gates, latency and memory |
| §60 | Measured p50 **0.56 ms** / p99 **1.39 ms**; this section's 15/40 ms judgment values have about 27x margin. Following this section's own guidance, the table should be adjusted from measurements, not chased as targets |


## v0.2.1 (2026-08-09) — Revised from measured data

While writing the Phase 0 implementation plan, a round of real probing on tmux 3.6a + SwiftTerm 1.16.0 led to three rewrites based on measurements:

| Section | Change | Basis |
| --- | --- | --- |
| §15.3 | Rewritten from a "list of four non-faithful items" into **one predictive rule**: `%output` is raw byte passthrough (measured), while `capture-pane` is a tmux re-render, so **everything tmux's screen model does not track cannot be restored at attach** | Measured: private modes / truecolor / DEC 2026 all pass through `%output` unchanged |
| §60 | The three latency numbers are explicitly marked `[judgment]` rather than measured thresholds, with the note "after measuring, change the table instead of chasing the numbers" | 15 ms / 40 ms were originally reasonable values I picked, yet read like facts in the document |
| §61 | Added a status column (measured / to measure) and backfilled 3 rows of measured conclusions; the risk surface narrowed from "all cutting-edge features" to the **DCS class**; recorded the pitfall that SwiftTerm's `regionalIndicatorWidth` default differs from tmux | CSI-layer passthrough already verified |

Unchanged: the core bet, decisions D1–D3, the conclusions of §58/§59. **All three changes demote "judgments that read like facts" to judgments and promote a "list" to a rule — none is an architecture change.**

## v0.2 (2026-08-08) — Revised after a first-principles review

This version was revised after a first-principles review. Core conclusion: **the product positioning and the core bet of tmux-as-engine are unchanged, and no REWORK is needed**; all revisions concentrate on two deep waters: protocol fidelity and shared-state semantics.

**New sections:**

| Section | Content |
| --- | --- |
| §58 | Multi-client and shared-state semantics (window geometry / focus are server-side shared state) |
| §59 | Host environment compatibility and version policy (the user's `.tmux.conf` is a hostile environment) |
| §60 | Input latency budget and measurement (the architectural fact of no local echo) |
| §61 | Terminal feature passthrough matrix (rendering ceiling = tmux's forwarding ability) |

The former §58 "one-sentence definition" moves to §62.

**Rewritten sections:** §13 (visibility-driven subscription), §15 (attach state rebuild spec), §16 (input channel), §18 (flow control day-one).

**Revised sections:** §1 §2 §4 §5 §8 §9 §11 §12 §17 §19 §21 §23 §24 §27 §28 §29 §33 §35 §39 §40 §43 §46 §47 §50 §52 §53 §54 §57.

**Key decision records:**

* **D1 Multi-client strategy** (§58): the control client subscribes to all windows of a session; the GUI's active tab/pane is local state, synced lazily; V1 forbids two native windows on the same session; v2 unlocks it with mirror mode or session groups.
* **D2 Host config strategy** (§59): keep using the default tmux server (the soul of the product is discovering existing sessions) + startup config lint + targeted `set-option` overrides on sessions created by iMux; config files are read-only.
* **D3 Version policy** (§59): minimum supported tmux 3.3; CI matrix 3.3–3.6; the tmux binary is not bundled.

**Risk ranking correction** (§54): P0 = ① attach state rebuild fidelity ② multi-client geometry / focus semantics ③ keyboard protocol chain; the Control Mode parser drops from "highest risk" to P1 (a deterministic problem; fixture-driven work necessarily converges).

**Phase 0 gains a quantified Go/No-Go** (§47); acceptance gains Case 0 / 8 / 9 (§53).

---

# 1. Product Problem

The biggest problem with traditional tmux is not lack of capability, but:

1. Sessions are invisible.
2. You must remember commands.
3. After the terminal is closed you have to `tmux ls` again.
4. With many sessions you cannot tell which belongs to which project.
5. Windows / Panes can only be operated through shortcuts.
6. tmux's UI itself belongs to CLI/TUI thinking.
7. Modern terminals such as Warp / Wave have a GUI, but reinvent their own workspace/session model and add AI, Blocks, Notebook, file management and many other features, making the product heavier and heavier.
8. **(New in v0.2)** Long-running AI agents (Claude Code / Codex, etc.) turn "close the terminal but the task keeps running, come back and look any time" from an advanced need into a common one — tmux solves exactly this, yet is the tool with the worst visibility.

iMux's goal is not to replace the shell, but:

> **To present the tmux state that already exists directly, in the manner of a modern desktop GUI.**

---

# 2. Core Product Principles

## 2.1 tmux is the single source of running state (v0.2 revision)

The following entities must map directly to tmux:

| iMux | tmux |
| ---------------- | -------------- |
| Session | Session |
| Tab | Window |
| Split Pane | Pane |
| Terminal Process | Process inside the Pane |
| Active Tab | Current Window (see the correction below) |
| Active Split | Active Pane (see the correction below) |

**v0.2 correction:** the last two rows do not hold in multi-client scenarios — current window / active pane is **session-level global state**, shared by all attached clients. Therefore iMux's Active Tab / Active Pane is **per-client local GUI state**, synced **lazily** with the tmux side according to the §58 policy (`select-window` / `select-pane` are sent only when input gets focus), rather than being directly equal.

iMux does not keep its own:

* terminal session
* tab hierarchy
* pane hierarchy
* process hierarchy

Otherwise a `iMux state ≠ tmux state` problem will inevitably appear.

**v0.2 boundary clarification:** this principle holds fully for **structure** (session/window/pane); for the **terminal state inside a pane** (the VT state machine) it holds only after attach — each pane's renderer is itself a derived state machine, and its initial value at attach time must be rebuilt explicitly, see §15.

tmux's own official model is Session → Window → Pane; a Session can be attached/detached, and a Window contains multiple Panes.

## 2.2 Workspace is a layer iMux adds itself

tmux has no Workspace/Project Group concept that fits this product's needs.

iMux adds:

```text
Workspace
    ↓
Session
    ↓
Window
    ↓
Pane
```

For example:

```text
InventoWise
├── inventory
│   ├── editor
│   │   ├── claude
│   │   └── shell
│   └── server
│
└── scraper

AI Experiments
├── ragflow
├── mempalace
└── prototype
```

A Workspace is only GUI metadata. It must not affect the original tmux Session structure.

---

# 3. Final UX

Main interface:

```text
┌─────────────────────────────────────────────────────────────────┐
│ iMux                                                −  □  ×      │
├─────────────────┬───────────────────────────────────────────────┤
│ WORKSPACES      │ editor │ server │ database │ +              │
│                 ├───────────────────────────────────────────────┤
│ ▼ InventoWise   │                                               │
│   ● inventory   │ $ claude                                      │
│   ○ scraper     │                                               │
│   ○ ebay-tools  │ Implementing authentication...                │
│                 │                                               │
│ ▼ AI            │─────────────────────┬─────────────────────────│
│   ○ ragflow     │                     │                         │
│   ○ experiments │ pnpm dev            │ docker compose logs     │
│                 │                     │                         │
│ ▼ Personal      │ localhost:3000      │ postgres ready          │
│   ○ dotfiles    │                     │                         │
│                 │                     │                         │
│ + New Session   │                     │                         │
├─────────────────┴─────────────────────┴─────────────────────────┤
│ ● tmux connected · inventory · 3 tabs · 4 panes                │
└─────────────────────────────────────────────────────────────────┘
```

The only concepts the user sees are:

```text
Workspace
Session
Tab
Pane
```

The default UI does not show:

```text
tmux attach
tmux ls
window index
pane id
Ctrl+B
```

These are implementation details.

---

# 4. Core Interaction

## Session

Click a Sidebar Session:

```text
inventory
```

Behavior:

```text
switch-client -t $SESSION_ID
```

The GUI automatically refreshes that Session's:

* Windows
* Panes
* active window
* active pane

## New Session

GUI:

```text
Session name
[ inventory-api ]

Directory
[ ~/Projects/inventory ]

Workspace
[ InventoWise ▼ ]

Create
```

Behind the scenes:

```text
new-session -d -s inventory-api -c ~/Projects/inventory
```

**(v0.2 addition)** Right after creation, run the iMux session initialization (see §21 / §59.1):

```text
set-option -t $N @imux_id <UUID>
set-option -t $N history-limit 50000
```

Then switch to the new Session.

## Tab

A top-level Tab = a tmux Window.

Click: `select-window -t @WINDOW_ID` (lazy-sending policy in §58.1)
Add: `new-window`
Rename: `rename-window`
Close: `kill-window`

---

# 5. Split Pane (v0.2 revision)

GUI Split:

```text
┌───────────────┐
│               │
│               │
└───────────────┘
```

Click `Split Right` → `split-window -h`
Click `Split Down` → `split-window -v`
Drag the divider → `resize-pane`
Close → `kill-pane`
Focus → `select-pane`

The user never needs to use the tmux prefix.

**v0.2 key correction:** pane geometry is **server-side shared state measured in cells**. The GUI renders tmux's layout (`#{window_layout}`), not a split tree of its own; the real interaction model of dragging a divider is "pixel displacement → cell delta → `resize-pane` → wait for `%layout-change` → redraw from the new layout". The feel engineering (quantized snapping, optimistic preview) is in §58.3.

iTerm2's tmux native integration has already proven that this mapping works: iTerm2's native split, resize, new tab, close and other GUI operations are translated directly into tmux's split-window, resize-pane, new-window and so on.

iMux should adopt the same basic model, but make Session browsing, Workspace and a modern Sidebar the heart of the product rather than hidden features.

---

# 6. Core Architecture

```text
┌─────────────────────────────────────────────┐
│                SwiftUI UI                   │
│                                             │
│ Sidebar │ Tabs │ Pane Grid │ Settings       │
└───────────────────┬─────────────────────────┘
                    │
             App State Store
                    │
       ┌────────────┼────────────┐
       │            │            │
       ▼            ▼            ▼
 Workspace      Tmux State    UI State
 Metadata
                    │
             TmuxController
                    │
        ┌───────────┼─────────────┐
        │           │             │
        ▼           ▼             ▼
 CommandQueue   EventParser   InputRouter
        │           │             │
        └───────────┼─────────────┘
                    │
             ControlClient
                    │
                tmux -CC
                    │
              tmux server
                    │
       ┌────────────┼────────────┐
       │            │            │
    Session      Window        Pane
                                  │
                                  ▼
                            running shell
```

**(v0.2 addition)** Besides the per-window ControlClient, add one server-level **Observer Client** responsible for global state (the session list, activity flags) and for de-duplicating global events such as `%sessions-changed` when there are multiple windows. See §23.

---

# 7. Why Use tmux Control Mode

Do not implement it this way:

```text
SwiftTerm
   ↓
PTY
   ↓
tmux attach
```

Because what you get is:

```text
GUI
 ↓
Terminal
 ↓
tmux TUI
 ↓
tmux Pane
```

In the end that is just "tmux running inside a GUI terminal". It cannot really deliver:

* GUI Tab
* GUI Split
* GUI Session Tree
* Native drag/resize

The correct model:

```text
GUI
 ↓
tmux Control Mode
 ↓
Pane output
 ↓
Terminal Renderer
```

tmux Control Mode is a text protocol designed specifically for such GUI clients, and was originally created so that iTerm2 could map tmux panes to the GUI. Control Mode can send standard tmux commands and notifies the client of state changes through asynchronous `%...` notifications.

---

# 8. ControlClient (v0.2 revision)

Create:

```swift
protocol TmuxControlClient {
    func connect(sessionID: String?) async throws
    func disconnect() async
    func send(_ command: TmuxCommand) async throws -> TmuxResponse
    var events: AsyncStream<TmuxEvent> { get }
}
```

macOS implementation:

```text
Process
 ↓
tmux binary
 ↓
-CC
 ↓
attach-session
```

**tmux discovery (v0.2 revision):** do not hard-code paths. Resolve through the user's login shell first:

```text
$SHELL -lc 'command -v tmux'
```

This covers Homebrew (arm64/x86), MacPorts, nix and other install methods; the following paths are only a fallback:

```text
/opt/homebrew/bin/tmux
/usr/local/bin/tmux
/usr/bin/tmux
```

**(New in v0.2)** Right after connecting, query `#{version}` for version gating (minimum 3.3, see §59.2); detect client/server version mismatch and guide the user per §59.2 (see §59.2 for the measured symptom, which is not `protocol version mismatch`).

---

# 9. Command Response Parser (v0.2 revision: pipelined)

Control Mode command response:

```text
%begin ...
...
%end ...
```

Failure:

```text
%begin ...
...
%error ...
```

Design:

```swift
struct TmuxResponse {
    let commandID: Int
    let output: [String]
}

enum TmuxCommandResult {
    case success(TmuxResponse)
    case failure(TmuxError)
}
```

**v0.2 correction: the CommandQueue must be pipelined, not one command at a time.** tmux processes commands in order and replies in order, and `%begin` carries a command number that can be used for verification. So the correct model is:

```text
Commands are written back to back (no waiting)
      ↓
FIFO continuation queue
      ↓
Match in order: %begin → collect → %end/%error
      ↓
Resume the corresponding continuation
```

A strict "send one, wait for one" model suffers head-of-line blocking when resize storms + output floods + state refreshes pile up. Keystroke batching is in §16.3.

Do not rely on the default output format. The official tmux recommendation is to use `-F` with `list-sessions`, `list-windows` and `list-panes` to produce a machine-readable format you define yourself.

---

# 10. Always Use tmux IDs

Do not use session name / window index / pane index as runtime identifiers.
Use:

```text
$1     Session
@4     Window
%12    Pane
```

Data model:

```swift
struct TmuxSession: Identifiable {
    let id: String       // $1
    var name: String
}

struct TmuxWindow: Identifiable {
    let id: String       // @4
    let sessionID: String
    var name: String
}

struct TmuxPane: Identifiable {
    let id: String       // %12
    let windowID: String
}
```

A tmux Session / Window / Pane ID is unique and does not change for the lifetime of the corresponding entity; the official Control Mode documentation also explicitly recommends that clients use these IDs rather than names or indexes.

---

# 11. Initial State Synchronization (v0.2 revision)

Immediately after connecting, run:

```text
list-sessions
list-windows -a
list-panes -a
```

Recommended formats:

```text
list-sessions -F
#{session_id}|#{session_name}|#{session_attached}|#{session_activity}

list-windows -a -F
#{session_id}|#{window_id}|#{window_index}|#{window_name}|#{window_active}|#{window_layout}

list-panes -a -F
#{session_id}|#{window_id}|#{pane_id}|#{pane_index}|#{pane_active}|#{pane_width}|#{pane_height}|#{pane_current_path}|#{pane_current_command}|#{pane_title}|#{cursor_x}|#{cursor_y}|#{alternate_on}|#{wrap_flag}|#{cursor_flag}|#{insert_flag}|#{keypad_cursor_flag}|#{keypad_flag}|#{origin_flag}|#{scroll_region_upper}|#{scroll_region_lower}|#{saved_cursor_x}|#{saved_cursor_y}|#{mouse_any_flag}|#{mouse_standard_flag}|#{mouse_button_flag}|#{mouse_all_flag}|#{mouse_sgr_flag}
```

**v0.2 changes:** `list-windows` adds `window_layout` (the source of the §50 split tree); `list-panes` adds all the VT mode bits — they are inputs to the §15 attach state rebuild, not optional.

The parser must not depend on the human-readable default format.

---

# 12. Event Model (v0.2 revision)

At minimum handle:

```swift
enum TmuxEvent {
    case sessionChanged
    case sessionRenamed
    case sessionsChanged
    case windowAdded
    case windowClosed
    case windowRenamed
    case activeWindowChanged
    case activePaneChanged
    case layoutChanged        // new in v0.2: %layout-change
    case paneOutput
    case panePaused
    case exited
}
```

Control Mode sends:

```text
%window-add
%window-close
%window-renamed
%session-changed
%sessions-changed
%window-pane-changed
%session-window-changed
%layout-change
%output
%pause / %continue
%exit
```

and other events.

After receiving a structure-change event, do not attempt complex incremental guessing. Recommended:

```text
event
 ↓
debounce 20–50ms
 ↓
re-list the affected entity
 ↓
diff state
 ↓
publish UI
```

**(New in v0.2) Feedback-loop protection:** commands iMux sends itself also trigger events → events trigger a re-list → which may trigger more. Coalesce with a generation counter / dirty flag, so a self-triggered refresh within the same generation runs only once.

Simple and stable, and it avoids state drift.

---

# 13. Terminal Output (v0.2 rewrite: visibility-driven subscription)

The core pipeline is unchanged:

```text
tmux pane
   ↓
%output %12 ...
   ↓
ControlParser
   ↓
decode tmux escaping (octal)
   ↓
Data
   ↓
TerminalRenderer
```

**v0.2 first principle: pay only for panes that can be seen.**

Control mode pushes the output of **all** panes in **all** windows of the attached session. iMux does not consume all of it; it uses `refresh-client -A` to control the subscription per pane:

```text
Visible pane (current tab, on screen):
    refresh-client -A '%N:on'   → stream %output → SwiftTerm

Invisible pane (other tabs / occluded):
    refresh-client -A '%N:off'  → close the stream
    When it becomes visible → full rebuild per §15 (capture + mode bits)
    Activity state → window activity/bell/silence flags drive the sidebar badge (§29)
```

Corollaries:

* Memory and CPU grow linearly with the number of **visible** panes, independent of the total number of panes — §52's "100 panes" goes from an extreme optimization to something met naturally
* The cost of switching tabs = one capture round trip (milliseconds)
* Hidden panes need no SwiftTerm engine instance (a further corollary of the §43 engine/view separation)

Every visible Pane owns its own renderer state; different Panes never share terminal state:

```swift
final class PaneTerminalSession {
    let paneID: String
    let terminal: Terminal
}
```

**Threading model (v0.2 addition):** output decoding is done on a background actor and fed to the main-thread TerminalView in frame-aligned (vsync) batches.

---

# 14. Terminal Renderer: SwiftTerm

Recommended for macOS V1:

```text
SwiftUI
+
AppKit NSViewRepresentable
+
SwiftTerm TerminalView
```

SwiftTerm already provides:

* VT100 / Xterm emulation
* macOS AppKit `TerminalView`
* Unicode
* 256 / TrueColor
* mouse
* resize
* search
* hyperlinks
* graphics
* optional Metal rendering

And TerminalView can be connected to a custom data source; running a local PTY is not mandatory.

Therefore:

```text
tmux Control Mode
      ↓
   Data
      ↓
SwiftTerm Terminal
      ↓
TerminalView
```

Do not implement your own VT parser.

---

# 15. Initial Pane Rendering (v0.2 rewrite: attach state rebuild spec)

When the GUI attaches to a tmux Session that has been running for hours, it cannot just wait for future `%output`.

Two kinds of state must be rebuilt: the **screen content** and the **VT state machine**. v0.1 covered only the former — this is the project's number-one correctness risk (§54 P0-1). The core insight: each per-pane SwiftTerm instance is itself a "second state machine"; after attach it follows along automatically by parsing the `%output` stream, but **the initial value at the moment of attach must be rebuilt explicitly**.

## 15.1 Screen content

Use capture-pane (with colors and attributes):

```text
capture-pane -p -e -t %12
```

If history is needed:

```text
capture-pane -p -e -S -2000 -t %12
```

**Three-stage injection for alt-screen panes (a key detail):** if `#{alternate_on}` = 1 (vim / htop is running):

```text
1. First feed the primary screen history into SwiftTerm's main buffer
2. Synthesize the "enter alternate screen" sequence (smcup)
3. Then feed the captured current content of the alt screen
4. Position the cursor by cursor_x / cursor_y
```

That way, when the application later leaves the alt-screen, the content restored on the main screen is correct. An implementation that skips steps 1–2 gives itself away on "attach to vim → quit vim".

## 15.2 VT state machine rebuild

From the mode bits queried in §11, synthesize the corresponding escape sequences and inject them into the renderer:

| State | tmux format | Injected sequence |
| --- | --- | --- |
| alternate screen | `alternate_on` | smcup / rmcup |
| auto wrap | `wrap_flag` | DECAWM |
| cursor visibility | `cursor_flag` | DECTCEM |
| application cursor keys | `keypad_cursor_flag` | DECCKM |
| application keypad | `keypad_flag` | DECKPAM |
| insert mode | `insert_flag` | IRM |
| origin mode | `origin_flag` | DECOM |
| scroll region | `scroll_region_upper/lower` | DECSTBM |
| mouse modes | the `mouse_*_flag` family | DECSET 1000/1002/1003/1006 |
| saved cursor | `saved_cursor_x/y` | DECSC position |
| title | `pane_title` | OSC 0 |

(The effect of DECCKM on **input** is handled on the tmux side — `send-keys` named keys are encoded per the pane's current mode, a hidden dividend of §16.2; the rebuild here is only so the renderer behaves consistently.)

## 15.3 Fidelity layers and the non-fidelity rule (v0.2.1 rewritten from measurements)

First, a measured fact that determines the logic of this whole section:

> **`%output` is raw byte passthrough of the pane PTY, not a tmux re-render.**
> Measured (tmux 3.6a): a made-up private mode `\033[?9999h`, truecolor `\033[38;2;12;34;56m`,
> and synchronized output `\033[?2026h` all passed through `%output` unchanged.

This yields two paths with different fidelity:

```text
live stream:     app → pane PTY raw bytes → %output → renderer            high fidelity
attach rebuild:  tmux screen model → capture-pane regenerates sequences → renderer   lossy
```

`capture-pane` outputs **tmux's own re-render of the screen**, not the bytes the application originally wrote. Therefore the boundary of non-fidelity is not an enumerable list but a rule:

> **Anything tmux's own screen model does not track cannot be restored at attach.**

This rule is more predictive than a list — when you meet a state you have not seen before you can infer the conclusion directly, without waiting for it to cause trouble.

By this rule, what is currently known to fall on the unrecoverable side (written into the test baseline and exempt in golden comparison):

* charset shift (SO/SI, G0/G1 designation)
* custom tab stops (HTS)
* kitty keyboard protocol stack depth
* the full attributes saved by DECSC (beyond the position)
* **private modes tmux does not understand** — the live stream can pass them through, but an attach rebuild has no way of knowing they were ever enabled

Conversely, everything for which tmux's model **has** a corresponding field (every item in the table in §15.2) is recoverable, which is the reason that table exists.

When a real counterexample turns up, first decide which side of the rule it falls on, then decide whether to add a workaround.

## 15.4 Procedure

**Ordering constraint (v0.3 measured addition): the rebuild must be atomic with respect to the delta stream.**

```text
Stop feeding deltas for this pane
 ↓
capture + mode-bit rebuild
 ↓
Resume feeding deltas
```

Without this, the `%output` the pump has already written becomes the starting point of the capture, and the whole screen shifts. This is
two instances of the same principle as the pause resync in §18 — **any capture-based rebuild must close the stream first**.
In measurements, attaching Claude Code shifted the whole screen by one line, and this was the root cause.

## 15.4.1 Steps

```text
Pane becomes visible
 ↓
capture content / history (three-stage)
 ↓
Inject the mode-bit sequences (15.2)
 ↓
Position the cursor
 ↓
refresh-client -A '%N:on' starts live %output
```

## 15.5 Verification

Must test: shell / vim / neovim / htop / Claude Code / Codex / npm progress / docker logs.

Verify in particular:

* the completeness of the initial screen when attaching to a running TUI
* correctness of scroll wheel / mouse operations **immediately** after attach (a direct check of the mode-bit rebuild)
* correct main-screen content after a TUI leaves the alt-screen (a direct check of the three-stage injection)

**Golden-screen comparison harness (must be built in Phase 0, §47):** the same script runs through two paths, "direct PTY → SwiftTerm" and "tmux -CC → SwiftTerm", with a cell-by-cell diff; the difference must be empty, or fall entirely within the 15.3 list. This is the only way to expose this class of bug early.

---

# 16. Keyboard Input (v0.2 rewrite)

User input cannot be written directly to the tmux Control Mode stdin, because stdin is the tmux command channel.

## 16.1 Text: always hex

```text
send-keys -H -t %12 68 65 6c 6c 6f
```

**Do not use `send-keys -l "string"` + hand-written escaping.** `;` is the tmux command separator, and quotes / braces each have semantics; escaping bugs can never be exhausted. `-H` trades about 3x the bytes for eliminating a whole class of risk; `-l` is kept only as a debugging path.

## 16.2 Special keys: named keys

```text
send-keys -t %12 Enter
send-keys -t %12 C-c
send-keys -t %12 Up
```

A named key is encoded by tmux into the correct sequence according to the pane's **current mode** (such as DECCKM) — keep this channel and do not encode arrow keys on the client.

## 16.3 Batching

Consecutive keystrokes within the same UI tick (≤ 8 ms) are merged into one `send-keys`, reducing command storms; batching must not introduce perceptible latency (budget in §60).

## 16.4 Paste

```text
set-buffer (chunk large content; very large pastes can be written to disk and load-buffer'd)
 ↓
paste-buffer -p -t %12
```

`-p` lets tmux decide whether to wrap in bracketed paste depending on whether the application enabled it. **Do not assemble paste out of send-keys.**

## 16.5 IME

Composition (marked text) stays entirely in the client's NSTextInputClient layer; only the committed string goes through 16.1. Tests: CJK input, dead keys, candidate window positioning.

## 16.6 Mouse (inside a TUI)

Mouse events for vim / htop and the like are encoded by the client as X10/SGR sequences → `send-keys -H`. Whether to send, and which encoding, depends on the pane mouse mode the client tracks (initial value from §15.2, maintained afterwards by parsing the `%output` stream).

## 16.7 Extended keys (a Claude Code dependency)

Claude Code / modern TUIs use CSI u / modifyOtherKeys (such as Shift+Enter). The chain:

```text
iMux (named key / hex) → tmux (needs server-side extended-keys enabled, see §59.1) → application
```

Phase 0 must measure the whole chain (§47) — the real dependency behind the acceptance criterion "Claude Code works" is here.

## 16.8 Interface

```swift
protocol TerminalInputEncoder {
    func text(_ value: String, pane: PaneID)      // -H hex
    func key(_ key: TerminalKey, pane: PaneID)    // named key
    func paste(_ value: String, pane: PaneID)     // buffer channel
    func mouse(_ event: MouseEvent, pane: PaneID) // SGR encoding, mode-gated
}
```

---

# 17. Resize (v0.2 revision)

When the SwiftTerm Pane size changes:

```text
GUI geometry
 ↓
calculate cols/rows
 ↓
resize-pane
```

Also update the Control Client terminal size:

```text
refresh-client -C <size>
```

**(v0.2 addition)** The `-C` argument syntax has two forms across versions, `W,H` and `WxH`; handle both (version gating in §59.2).

Resize needs debouncing: 50–100 ms, to avoid sending hundreds of commands while dragging a divider. Cell quantization and multi-client semantics are in §58.

---

# 18. High-Output Flow Control (v0.2 rewrite: enabled from day one)

For example `docker logs` / `npm build` / `cargo build` / `yes` can produce large amounts of output.

v0.1 planned to "design the interface, not enable it yet". **v0.2 reverses this: enable it on day one.**

Reason: `%pause → resync → continue` is an independent **state-recovery path**. A low-frequency path is unreliable — if it is not normally exercised, it will run for the first time, and fail on the spot, the day a user first runs `yes`. Make the recovery path a regular path.

Enable:

```text
refresh-client -f pause-after=N
```

N is the "client lag in seconds" threshold, tuned by measurement against high-frequency-redraw TUIs such as Claude Code (starting at 1–2 s).

**Atomic resync** after receiving `%pause %12`:

```text
Freeze feeding for this pane
 ↓
capture-pane (including the §15.2 mode-bit re-check)
 ↓
Replace the renderer content
 ↓
refresh-client -A '%12:continue'
 ↓
Resume feeding
```

No visible flicker is allowed throughout (acceptance §53 Case 8).

Supporting measures:

* monitor the lag watermark via the age field (milliseconds) of `%extended-output`
* invisible panes go straight to `-A off` and do not take part in pause (§13)
* slow-reader integration tests (artificially slowing the consumer) go into §28

---

# 19. Scrollback Policy (v0.2 revision)

This borrows heavily from Kova. Kova's experience is:

> Not letting the WebView/xterm keep unlimited history, and handing history over to tmux, avoids continuously growing client memory in long-running agent sessions.

iMux adopts the same design. Principle:

```text
tmux = canonical scrollback
renderer = visible viewport + limited cache
```

V1: renderer history of 2k–5k lines.

When the user scrolls up to the top: `capture-pane -S ...` loads history in pages.

**(New in v0.2) Two preconditions:**

1. **`history-limit` dependency:** tmux defaults to only **2000 lines** — "hand history entirely to tmux" requires iMux to run `set-option history-limit 50000` on the sessions it creates (§59.1; memory order of magnitude ≈ line width × line count × pane count, adjustable in settings). The option only takes effect on **newly created panes**; the history depth of existing external panes is not under our control, and `capture -S` is best effort.
2. **Anchored viewport:** while the user scrolls up to look at history, newly arriving `%output` must not move the viewport; following resumes when they return to the bottom.

Do not let SwiftTerm keep hundreds of thousands of lines of output for a long time.

---

# 20. Workspace Metadata

SQLite:

```text
workspaces
  id UUID
  name TEXT
  sort_order INTEGER
  created_at
  updated_at

session_metadata
  session_key TEXT
  workspace_id UUID
  display_name TEXT?
  project_path TEXT?
  color TEXT?
  pinned BOOLEAN
  last_seen_at          -- v0.2: doubles as the GC criterion for orphan entries
  snapshot JSON?        -- v0.2: latest structure snapshot (§35), the same data pipeline as §11
```

tmux itself can store `@mux_workspace` / `@imux_id` via user options (Control Mode officially allows custom user options on session/window/pane).

But do not rely on tmux options alone: after a tmux server restart the user options disappear with it. **SQLite is the durable source of Workspace metadata.**

---

# 21. Session Identity (v0.2 revision)

At runtime: `tmux session_id` (`$N`). Long term: `iMux UUID`.

When a Session is created:

```text
set-option -t $1 @imux_id UUID
```

SQLite: `imux_id / session_name / project_path / workspace / snapshot`.

Discovering a tmux Session created externally:

```text
No @imux_id
 ↓
iMux generates a UUID automatically
 ↓
Write it back to tmux
 ↓
Add it to Uncategorized
```

**(New in v0.2) Reconcile rules after a server restart:** the server disappears → all `$id`s are reset and all `@imux_id`s are lost → orphan rows appear in SQLite. Handling:

* an orphan entry shows in the Sidebar as "Offline (recoverable)", carrying the latest snapshot information (§35), with a one-click rebuild
* heuristic matching by name + path is **only a hint** ("this may be the original inventory"), and never merges automatically — a wrong merge hurts more than no merge

---

# 22. External tmux Changes
Users may still modify Sessions through iTerm2 / the tmux CLI / SSH / plugins.

iMux must assume:

> tmux can always be modified externally.

So the UI must not consider its own State authoritative. Pattern:

```text
Command
 ↓
optimistic UI (optional)
 ↓
tmux event
 ↓
state reconciliation
```

tmux is the source of truth.

---

# 23. Main Window and Control Client (v0.2 revision)

Recommended:

```text
One iMux native window = one tmux Control Client
```

A Client is attached to one Session at a time. The Sidebar switches Sessions with `switch-client` instead of destroying the whole ControlClient.

That way `Window A → inventory` and `Window B → ragflow` can coexist, naturally supporting multiple displays.

**(New in v0.2) Observer Client:** **server-level global state** such as the session list and activity flags is provided by a single shared Observer Client (or any existing client designated to double as one), which de-duplicates global events such as `%sessions-changed` and broadcasts them to each window. With zero sessions no client is available, so it degrades to CLI polling (`tmux list-sessions`, noting that it does not start a server).

---

# 24. Multiple Displays / Multiple Windows (v0.2 revision)

V1.1: `Right Click Session → Open in New Window`.

```text
Monitor 1                      Monitor 2
┌──────────────────────┐      ┌──────────────────────┐
│ inventory            │      │ ragflow              │
│ editor │ server      │      │ claude │ docker      │
└──────────────────────┘      └──────────────────────┘
```

Each native window has its own `TmuxControlClient` and can attach to a different Session.

**v0.2 constraint (decision D1): V1 forbids opening the same Session in two native windows** — window geometry and the current window are server-side shared state, so two windows inevitably fight (see §58). For a session already open in another window, the Sidebar shows "Focus existing window" instead of opening another. The v2 unlock options (mirror mode / session groups) are in §58.1.

---

# 25. No Cross-Session Split

V1 does not support:

```text
Pane A → Session A
Pane B → Session B
```

in the same Tab. Because it would break the very clean correspondence `Tab = tmux Window`, `Pane = tmux Pane`.

If it is genuinely needed in the future, a `Dashboard View` can be added: it can render several Sessions at once, but it no longer maps to a single tmux Window.

---

# 26. macOS Tech Stack

V1:

```text
Swift
SwiftUI
AppKit
SwiftTerm
SQLite
Process / Foundation
Swift Concurrency
```

Not needed:

```text
Electron / Tauri / React / Node / PTY server / xterm.js / WebView
```

This keeps the macOS version lightweight and native.

---

# 27. macOS Project Structure (v0.2 revision)

```text
iMux/
├── App/
│   ├── IMuxApp.swift
│   └── AppEnvironment.swift
│
├── Features/
│   ├── Workspace/
│   ├── Sessions/
│   ├── Tabs/
│   ├── Panes/
│   ├── Terminal/
│   └── Settings/
│
├── Tmux/
│   ├── TmuxController.swift
│   ├── TmuxControlClient.swift
│   ├── TmuxObserverClient.swift        # v0.2: server-level global state (§23)
│   ├── TmuxCommand.swift
│   ├── TmuxCommandQueue.swift          # v0.2: pipelined FIFO (§9)
│   ├── TmuxParser.swift
│   ├── TmuxEvent.swift
│   ├── TmuxState.swift
│   ├── TmuxDiscovery.swift
│   ├── TmuxConfigLint.swift            # v0.2: host config check (§59.1)
│   └── TmuxEscaping.swift
│
├── Terminal/
│   ├── PaneTerminalSession.swift
│   ├── PaneVisibilityCoordinator.swift # v0.2: subscription switch + capture rebuild (§13/§15)
│   ├── SwiftTermView.swift
│   ├── TerminalInputEncoder.swift
│   └── TerminalResizeCoordinator.swift
│
├── Domain/
│   ├── Workspace.swift
│   ├── Session.swift
│   ├── Window.swift
│   └── Pane.swift
│
├── Persistence/
│   ├── Database.swift
│   ├── WorkspaceRepository.swift
│   └── SessionMetadataRepository.swift
│
└── Tests/
    ├── ControlProtocolTests/
    ├── ParserTests/
    ├── StateTests/
    ├── FidelityHarness/                # v0.2: golden-screen comparison (§15.5)
    └── Fixtures/
```

---

# 28. The Parser Must Be Fixture-driven (v0.2 revision)

The Control Mode parser is one of the high-risk points (v0.2 correction: a deterministic problem, downgraded to P1, see §54).

Save real output:

```text
Tests/Fixtures/
    basic_session.txt
    rename_window.txt
    split_pane.txt
    high_output.txt
    unicode.txt
    disconnect.txt
    pause_resume.txt              # v0.2
    layout_change.txt             # v0.2
    protocol_version_mismatch.txt # v0.2
    server_killed.txt             # v0.2
```

Then parse the fixtures with **Swift Testing** (`import Testing` / `@Test` / `#expect`). Do not start a real tmux for all parser tests.

Also build a small set of Integration Tests that use a real tmux server. **(New in v0.2) chaos tests** must include:

* `kill -9` on the tmux server (mid-stream disconnect)
* `SIGSTOP` on the server (simulating sleep)
* slow reader (artificially slowing the consumer to trigger the pause path)
* `%exit` with various reasons

The golden-screen fidelity harness belongs to the integration layer, see §15.5 / §47.

---

# 29. Session Sidebar (v0.2 revision)

Sidebar row:

```text
● inventory        ⚡
  ~/Projects/inventory
  3 tabs
```

States:

```text
● currently viewed
◉ attached elsewhere
○ detached
```

**(New in v0.2) Activity badges:** based on tmux window flags (activity / bell / silence), showing "new output / alert / gone quiet". The data comes for free from the §11 polling and events, and **this is a core visibility feature for agent workflows (long Claude Code tasks)**, entirely within the product boundary — it is visibility, not an AI feature.

Context Menu:

```text
Open
Open in New Window     (becomes Focus Window when the session is already open in a window, see §24)
Rename
Move to Workspace
Pin
New Tab
Detach
Kill Session
```

**(New in v0.2) Copy guidelines:** users do not understand the difference between detach and kill, and the wording of the two actions directly decides whether the core value can be perceived:

* Close / Detach → **"Close window (programs keep running in the background)"**
* Kill → **"Terminate Session (stops all programs in it)"**, confirmation required

---

# 30. Tab Bar

Tab: `editor │ server │ database │ +`

Supports: click / rename / close / reorder / new / keyboard shortcut.

V1 does not require drag reorder; V1.1 uses `move-window`.

---

# 31. Pane UX

Each Pane:

Hover toolbar: `Split Right / Split Down / Zoom / Close`

Right click: `Rename / Restart? / Copy / Paste / Clear / Split / Close`

Do not show the toolbar permanently, to avoid taking up terminal space.

**(v0.2 addition)** Selection and copying are done entirely on the client (SwiftTerm native) and **never enter tmux copy-mode** — copy-mode would disturb the views of other attached clients. `pane_dead` (the `remain-on-exit` scenario) needs a clear UI: show "Process exited [Restart] [Close]".

---

# 32. Search

V1: search Sessions (`Cmd+K` or Sidebar search). Scope: Workspace / Session / Window.

Do not build a complex command palette. V2 may add searching tmux scrollback.

---

# 33. App Launch Behavior (v0.2 revision)

```text
Detect tmux ($SHELL -lc 'command -v tmux', §8)
 ↓
Version check (≥3.3, otherwise guide an upgrade, §59.2)
 ↓
Config lint (warn on fatal items such as destroy-unattached, §59.1)
 ↓
Check tmux server
 ↓
list sessions
 ↓
load SQLite workspace metadata
 ↓
merge (including orphan reconcile, §21)
 ↓
display sidebar
```

If there are no Sessions:

```text
No sessions yet
[ Create your first session ]   ← the entry point of the Case 0 magic moment (§53)
```

If tmux is not installed:

```text
tmux is required
[ Install with Homebrew ]
```

V1 does not need a built-in package manager.

---

# 34. App Quit

Closing the GUI: `disconnect control client`.

Never `kill-session` / `kill-server`.

```text
iMux closed
↓
tmux continues
↓
shell / Claude / server continues
```

This is the most central value of the whole product.

**(v0.2 addition)** This promise can be broken by user configuration (`destroy-unattached on`), which is covered by the blocking-level warning of the §59.1 config lint at startup.

---

# 35. Computer Reboot (v0.2 revision)

It must be clearly distinguished from "App quit". After a computer reboot the tmux server is gone too.

**v0.2 decision: Workspace Snapshot and orphan recovery are merged into one story and committed to V1.1** (no longer "optional"). Reason: the data a snapshot needs (Session/Window/Pane structure, cwd, layout, command) is exactly what the §11 state sync is already pulling, and it only has to land in the `snapshot` field of §20, so the marginal cost is very low; and the orphan entries of §21 need UI anyway — merging the two turns a server restart from an "apology scenario" into a "recovery selling point".

Recovery scope:

```text
Restore: Session / Window / Pane structure + cwd + layout
Optional: re-run allow-listed commands (such as pnpm dev; following the tmux-resurrect strategy)
Never promised: program memory / Claude's current context / Node's execution point / vim unsaved RAM
```

**(v0.4)** The "re-run allow-listed commands" part was delivered by the command notebook: the collector tells "you stopped it yourself" from "lost along with the terminal or tmux" by whether the parent shell is still alive, and proposes restarting the latter after a boot, after the terminal is closed, or after tmux dies, never executing automatically. Pane layout restoration is still not done.

Only one switch is exposed to the user: `Restore workspaces after reboot`.

**(New in v0.2) Environment refresh:** at attach, use tmux's `update-environment` mechanism to refresh `SSH_AUTH_SOCK` / `DISPLAY` — a classic pain point of long-lived sessions (ssh-agent stops working in newly opened panes), which iMux fixes in passing, a free delight.

---

# 36. Windows Architecture

Do not port SwiftUI.

Windows:

```text
iMux Windows
   ↓
WslTmuxProvider
   ↓
wsl.exe
   ↓
Ubuntu
   ↓
tmux -CC
```

For example: `wsl.exe -d Ubuntu -- tmux ...`

UI:

```text
WINDOWS
▼ Ubuntu
  inventory
  ragflow
▼ Debian
  experiment
```

tmux Control Mode is a plain-text protocol, and the official documentation explicitly says it suits use over SSH, so this architecture is naturally suited to WSL/remote transports.

---

# 37. Windows Technical Route

Do not rewrite the macOS version before the product is validated.

Mac: `SwiftUI + SwiftTerm + Swift TmuxCore`.

A first Windows version may be: `Tauri + Rust + xterm.js`. But the architecture must correspond:

```text
UI → TmuxCore → WslTransport → tmux
```

and not `Tauri → our own multiplexer`.

---

# 38. Long-term Shared Core

If Windows is validated, extract `mux-core` (Rust):

```text
ControlProtocolParser / TmuxState / CommandBuilder / EventModel / Provider interface
```

Then macOS (FFI) / Windows / Linux share it.

Do not rewrite now. First validate the protocol and UX in Swift.

---

# 39. Remote SSH (v0.2 revision)

Future:

```text
iMux
 ↓
SSH Transport
 ↓
remote tmux -CC
```

GUI:

```text
LOCAL
  inventory
WSL
  Ubuntu
    ragflow
REMOTE
  prod-server
    logs
    deploy
```

Control Mode's plain-text design naturally supports remote transports.

**(New in v0.2) Honest statement:** this architecture has no local echo (§60), so in SSH mode network RTT adds directly to **every keystroke**. Remote mode **does not promise** the same input feel as local; predictive echo (mosh style) is listed as a long-term research direction and is not part of the product commitment. The remote tmux version may be far below 3.3 (old servers), and the protocol layer must reject gracefully with a message rather than half-working.

---

# 40. Lessons from Reference Projects

## 40.1 tmux Control Mode

**Must serve as the core technical basis.** Things to borrow:

* `%begin / %end / %error`
* async notifications
* ID-based addressing
* formatted queries
* flow control (pause / continue / per-pane subscription `-A` / format subscription `-B`)
* pane output
* remote-friendly text protocol

Do not redesign the tmux protocol.

## 40.2 iTerm2 (v0.2 revision)

iTerm2 is the most important "proof of technical feasibility". It already implements:

```text
tmux Window → native tab/window
tmux Pane → native split
resize → tmux resize-pane
new tab → tmux new-window
close → tmux kill-window
```

And after iTerm2 is closed, the tmux session can continue to exist.

### What to borrow

The technical mapping. **(New in v0.2) More important is to borrow its scars:** the known-issues / gotchas list that iTerm2's tmux integration has accumulated over ten years (multi-client size conflicts, attach fidelity, paste and IME edges) should be turned directly into iMux's test case library — the pitfalls it fell into are our checklist. Inheriting only the conclusions and not the scars means stepping into them all over again.

### What not to borrow

Do not hide tmux features in an advanced menu. iMux's whole product should revolve around Sessions.

## 40.3 SessionHub

It solves one thing: too many terminals, and you do not know which belongs to which project. Using SwiftUI MenuBarExtra + AppleScript + iTerm2 profiles it implements project grouping / click switch / rename / active indicator and so on, in about 800 lines of Swift.

**Borrow:** the sidebar/group mindset, sessions visible at a glance, one-click switch, native lightweight UX.
**Do not borrow:** the dependence on iTerm2 Profiles / AppleScript. iMux reads tmux directly.

## 40.4 Kova

The open-source reference closest to the current product direction (Tauri / Rust / React / xterm.js / tmux / SQLite).

**Strongly borrow: tmux owns history** — leave scroll history to tmux so renderer memory does not grow with uptime (§19).

**Do not borrow:** Git graph / File Explorer / Editor / AI hooks / Worktree workflow — these would turn iMux back into a large IDE. iMux's competitive advantage is being **focused + lightweight**.

## 40.5 SwiftTerm

The terminal engine is separated from the AppKit/UIKit UI — iMux adopts the same pattern. **(v0.2 addition)** A further corollary of this separation: invisible panes need not instantiate an engine at all (§13).

## 40.6 WezTerm

Worth studying for its architecture (the mux-layer model of Pane/Tab/Window/Workspace/Domain, GUI/mux separation, the workspace abstraction), not to be forked directly. WezTerm implements its own multiplexer — iMux has already chosen tmux and adds no second mux layer.

## 40.7 Ghostty

The layering `Native GUI → libghostty → terminal emulation` is worth following in the long run. libghostty has not yet been released as a stable standalone API, so do not do this now.

---

# 41–45. (Merged into §40, numbering kept as placeholders)

v0.2 merged the former §41 SessionHub, §42 Kova, §43 SwiftTerm, §44 WezTerm and §45 Ghostty into §40 Lessons from Reference Projects (40.3–40.7), with no content removed. The numbers are kept so the sections after §46 stay stable.

---

# 46. Scope Control (v0.2 revision)

V1 **must have**:

* Existing tmux Session discovery
* Session Sidebar (with active/idle badges, §29)
* Workspace grouping
* create / rename / kill / switch session
* top Tabs: create / rename / close
* terminal renderer
* horizontal / vertical split, resize, close pane
* keyboard input (including the extended-keys chain, §16.7)
* mouse focus
* persistent session after closing iMux
* realtime external tmux changes
* **(New in v0.2)** flow control (the full pause/resume loop, §18)
* **(New in v0.2)** config lint and tmux version check (§59)
* **(New in v0.2)** empty-state guidance (the Case 0 path of creating the first session, §53)
* **(New in v0.4)** Command notebook · recovery: commands that stopped along with the terminal or tmux, restarted in one click (docs/superpowers/specs/2026-09-17-imux-command-book-design.md)

V1 **does not do**:

* AI
* Git
* Editor
* File browser
* Worktree
* SSH
* WSL
* cloud sync
* themes marketplace
* plugin system
* terminal blocks

---

# 47. Development Phases: Phase 0 — Protocol Spike (v0.2 revision)

Do not build the complete UI yet.

Goal:

```text
tmux -CC
 ↓
Swift process
 ↓
parse %output
 ↓
render an interactive pane
```

Must be completed (v0.2 expanded):

* connect / command parser / event parser
* list state / switch session
* send keyboard / receive output
* **the full flow control loop pause → resync → continue** (pulled forward from the original Phase 5)
* **external-change event sync** (pulled forward from the original Case 6: an external rename is received inside the spike and re-listed correctly)
* **golden-screen comparison harness** (§15.5)
* **extended-keys chain verification** (Shift+Enter into Claude Code, §16.7)
* **latency probe** (§60)

**Quantified Go/No-Go (all must be met to enter Phase 1):**

| # | Metric | Standard |
| --- | --- | --- |
| 1 | Keystroke → echo latency (local) | p50 < 15ms, p99 < 40ms |
| 2 | attach to a running vim / htop / Claude Code | golden diff empty, or entirely within the known list in §15.3 |
| 3 | pause → resync | no visible flicker, no lost input |
| 4 | `yes` / docker logs for 30 minutes | flat memory curve, stable CPU |

Not met = No-Go: fix the protocol layer first, do not enter the UI. This is the technical go/no-go point of the whole project.

---

# 48. Phase 1 — Single-Pane GUI

```text
Session Sidebar + one TerminalView
```

Implement: select Session → select Window → the active Pane renders.

Acceptance: **Claude Code can be used continuously** — including Shift+Enter, long-text paste, and CJK input (IME).

---

# 49. Phase 2 — Tabs

Add `tmux Window = GUI Tab`.

Acceptance: create / switch / rename / close / external rename sync.

---

# 50. Phase 3 — Splits (v0.3 measured revision · **delivered**)

Add the Pane Tree.

**Geometry always comes from tmux; the GUI builds no split of its own** (§5 / §58.3).

Supports: horizontal / vertical / resize / focus / close.

Drag interaction: pixels → cell quantization → `resize-pane` → wait for `%layout-change` → redraw; optimistic preview + snapping polish (§58.3). This is the second high-risk part of V1.

## 50.1 Two practices revised from measurements (v0.3)

**The geometry source is rectangles, not a parsed `#{window_layout}`.** Take the four fields `#{pane_left/top/right/bottom}` directly. Everything Phase 3 needs (render positioning, divider hit testing, directional neighbors) is satisfied by rectangles, whereas a parser would have to carry extra fixtures and the checksum format convention. "Build no tree of our own" demands that geometry belongs to tmux — rectangles are tmux's own accessors and fit this better than parsing its serialization format.

**The cost must be written down: rectangles cannot recover the tree.** Measured with two layouts
```text
A  {60x40[…], 59x40[…]}      outer split left/right, each of the two columns split top/bottom
B  [120x20{…}, 120x19{…}]    outer split top/bottom, each of the two rows split left/right
```

the set of rectangles is **identical**, yet the same `resize-pane -t <top-left> -x 40` has opposite consequences: in A the whole column 60 moves, in B only the upper row moves. So dividers can only be taken as **maximal contiguous segments**, broken at every T-junction — that is what the geometry really knows. This only affects **how long the preview line should be drawn** (fragmentation errs on the conservative side, drawing only the segment that was grabbed); `resize-pane` goes through tmux's own tree, and the command is correct under both layouts.

**No command is sent during the drag; one is sent on release** (a deliberate deviation from the "50–100 ms debounce" of §58.3). The costs are asymmetric: sending one every 80 ms during the drag makes every terminal in the window reflow and every foreground process receive a SIGWINCH, and vim / htop redraw the whole screen; the preview line snapped to whole cells already gives enough feedback. The price is that during the drag "the line moves but the content does not", a feel issue left for manual acceptance; switching back to a debounce is a one-line difference.

---

# 51. Phase 4 — Workspace UX

Add: Workspace / Pin / Group / Search / Recent. This completes the real productized experience.

---

# 52. Phase 5 — Stability (v0.2 revision)

Focus:

* sleep / wake
* tmux restart
* ControlClient crash
* 10MB/s output (including a pause storm: repeated pause/resync cycles)
* Unicode / emoji
* resize storm
* 20 sessions / 100 panes (with at most 10 visible panes streaming, the rest verifying that the `-A off` path costs about 0 CPU)
* Claude Code long-running / Codex / Vim / Neovim / htop / Docker logs
* **(New in v0.2)** tmux version matrix 3.3–3.6 (§59.2)
* **(New in v0.2)** config lint test set (detection and hints for each fatal config item)
* **(New in v0.2)** measured backfill of the §61 feature passthrough matrix across versions

---

# 53. V1 Acceptance Criteria (v0.2 revision)

### Case 0 (new in v0.2: the cold-start magic moment)

**(v0.4)** Starting from zero sessions has partly shipped with the restart flow of the command notebook (`TmuxBootstrap`); the rest of the app's built-in session creation is still not done.

A machine that has never had a tmux session, a user with zero tmux knowledge:

```text
Open iMux → guided to create the first session → run a long task
 → quit iMux → reopen → the task is still running
```

No tmux vocabulary appears in the UI throughout. This is the first experience for "people scared off by Ctrl+B" — note that Cases 1–7 all assume existing sessions, which serves existing tmux users; **the first experience of incremental users is defined by this Case**.

### Case 1

The machine already has 5 tmux sessions. After iMux starts, all are shown within 2 seconds.

### Case 2

Click `inventory`; the existing terminal content is visible within 1 second.

### Case 3

iMux is closed. Running Claude / npm dev / docker all continue.

### Case 4

Reopen iMux; it can show the same tmux session again.

### Case 5

GUI `+` / `Split Right` creates a real tmux Pane; `tmux list-panes` shows it.

### Case 6

An external iTerm2 runs `tmux rename-window`, and iMux updates automatically.

### Case 7

Run `docker logs -f` for 30 minutes. iMux memory should not keep growing without bound; **(v0.2 addition)** CPU should also be flat, close to 0% for hidden panes.

### Case 8 (new in v0.2)

A high-frequency-redraw TUI (Claude Code spinner / npm progress) triggers `%pause`: the resync completes, with no visible flicker and no lost input in between.

### Case 9 (new in v0.2)

An external iTerm2 attaches to the same session and shrinks its window: iMux shows no tearing or misalignment; after the external client detaches, this window's size is restored automatically.

**From v0.4 the behavior of this case changed**: windows in the grid are pinned to a manual size (§58.4) and take no part in `window-size` arbitration, so on the iMux side there is **no** letterbox and the hint bar does not appear — the letterbox falls on the external client's side. The letterbox + hint bar of §58.2 still holds only for windows **outside the grid**.

---

# 54. The Most Important Technical Risks (v0.2 revised ranking)

### P0-1: Attach state rebuild fidelity (§15)

capture can only restore content, not the VT state machine; the renderer is an unavoidable second state machine, and rebuilding its initial value is the project's number-one hard problem. The golden-screen harness (§47) is the only way to expose it early. **Validate first.**

### P0-2: Multi-client geometry and focus semantics (§58)

Window size / current window is server-side shared state; treating them as local state turns into rework in Phases 3–5. The design is settled (D1), and the spike needs to verify the letterbox and `window-size latest` behavior.

### P0-3: Keyboard protocol chain (§16)

Ctrl / Option / Cmd / Esc / Function keys / Unicode / IME + extended keys (Shift+Enter) + bracketed paste. The real dependency behind the acceptance criterion "Claude Code works".

### P1

* Pane layout rebuild and drag feel (§50 / §58.3)
* Flow control for heavy output and pause resync (§18)
* sleep / wake reconnect
* The Control Mode parser — v0.1 listed it as the highest risk; **correction: it is a deterministic problem and converges as soon as fixtures are in**. Important, but not hard.

---

# 55. The Most Important Product Constraint

During development only one question needs to be asked again and again:

> **Is this feature making tmux easier to use, or turning iMux into another Warp/Wave?**

If the latter: do not build it.

The product boundary always stays:

```text
tmux + visibility + GUI navigation + GUI terminal layout
```

(The activity badges of §29 belong to visibility and are inside the boundary; any feature that "understands the output content" is outside it.)

---

# 56. Final Architecture

```text
                         iMux
                          │
               ┌──────────┴──────────┐
               │                     │
         Workspace Layer        Terminal GUI
               │                     │
         SQLite metadata      Tabs / Splits
               │                     │
               └──────────┬──────────┘
                          │
                    TmuxCore API
                          │
             ┌────────────┼────────────┐
             │            │            │
          Command       Events       Output
             │            │            │
             └────────────┼────────────┘
                          │
                   Control Protocol
                          │
                        tmux
                          │
            ┌─────────────┼─────────────┐
            │             │             │
         Session       Window         Pane
                                         │
                                         ▼
                                      Process
```

Future:

```text
               IMuxCore
                  │
      ┌───────────┼───────────┐
      │           │           │
    Local        WSL         SSH
      │           │           │
    tmux        tmux        tmux
```

And the product never implements its own multiplexer.

---

# 57. Implementation Priority (v0.2 revision)

Do not keep working on the Sidebar styling first. The first thing that should really be completed is:

```text
Swift
 ↓
tmux Control Mode
 ↓
Existing Pane
 ↓
SwiftTerm
 ↓
interactive Claude Code
```

If this vertical slice is completed, most of the project's core technical risk is resolved.

Then the order (v0.2 adjustment: flow control, the golden harness and external sync move to the front):

```text
Control Mode + flow control + golden harness
      ↓
Single Pane (attach state rebuild)
      ↓
Input (including extended keys / IME / paste)
      ↓
Existing session attach + external change sync
      ↓
Tabs
      ↓
Splits
      ↓
Sidebar
      ↓
Workspace
      ↓
Persistence UX (snapshot / orphan recovery)
```

Rather than: pretty UI → Sidebar → Settings → solve terminal/tmux last. The latter carries the greatest risk.

---

# 58. Multi-client and Shared-State Semantics (new in v0.2)

Three server-side facts determine that the GUI cannot treat geometry and focus as local state:

1. **Window size** is measured in cells, held by the server, and shared by all attached clients (the `window-size` policy decides who has the say)
2. **current window / active pane** is session-level global state, shared by all clients
3. **pane layout** is a server-side cell-grid split; the GUI can only render it and cannot build its own tree

## 58.1 Decision D1

* After a control client attaches to a session it subscribes to **all** windows; all tabs can be switched in real time (together with §13: only visible panes open a stream)
* **The GUI's active tab / active pane is a purely local concept** (correcting §2.1); `select-window` / `select-pane` are sent lazily and only when **input gets focus** — this both keeps the view consistent for external clients and preserves the tmux-side semantics that depend on active state (activity monitoring flags only non-active windows, the insertion position of `new-window`, etc.)
* Each native window reports its own size through `refresh-client -C`; on the server side `window-size latest` is recommended
* **V1 forbids opening the same session in two native windows at once** (Sidebar greyed out + "Focus existing window")
* Two candidates for unlocking dual windows in v2: **mirror mode** (the secondary window follows the primary window's size and displays scaled proportionally) or a **tmux session group** (`new-session -t`: shared windows, each with its own current window — tmux's native solution, at the cost of the Sidebar having to de-duplicate by group)

## 58.2 Coexisting with external clients (v0.3 revised after manual acceptance)

When an external iTerm2 / SSH attaches to the same session with a smaller size, the server-side window changes according to the `window-size` policy. iMux's behavior must be **defined** rather than left to chance:

* **Report its own size as usual** (`refresh-client -C`), consistent with §58.1 D1 — iMux is just a normal tmux client, and arbitration is left to the `window-size` policy
* If the server-side size is **still** smaller than this window's ideal size → display with a whole-cell **letterbox**, and the status bar shows "Size is determined by another client"
* The hint appears only when someone else is really connected to the session; a brief inconsistency when it is exclusive is just round-trip delay and gets no hint

**v0.3 revision record.** The implementation once had a suppression of "report not a single cell as long as someone else is connected" — that read the letterbox language of §58.2 as "never report a size", more conservative than what §58.1 D1 says. Manual acceptance exposed the consequence: 6 of the user's 7 sessions were open in terminals elsewhere, so iMux never fit, and the product's core promise (discovering the sessions you already have) collided with its own rule.

The criterion is the measured `window-size = latest` (the default since tmux ≥ 2.9): **the most recently used client has the say**, and "grabbing" is not permanent possession but normal taking of turns — the user goes back to iTerm and presses a key, that side becomes latest, and the window changes back. The price is that while dragging the window in iMux, the other side's view of the same session deforms accordingly.

> ⚠️ **From v0.4 this paragraph holds only for "windows outside the grid".** Windows in the grid are pinned to a manual size and take no part in arbitration, so "grabbing" becomes exclusive possession for as long as they are on screen. The reason for the change, the alternatives and the way to give the size back are in **§58.4**.

(Acceptance §53 Case 9.)

## 58.4 Pinning window size per block (v0.4, after the grid shipped)

The §58.2 rule "report its own size as usual, leave arbitration to the `window-size` policy" held in the era of **one block**; it no longer holds after the grid shipped. The design draft's arrangement is "one column per session, with that session's windows stacked top to bottom inside the column", **equal height within a column, unequal across columns** — the height of the block in the right column of the first picture equals the sum of two left-column blocks plus the gap — and a client has only one size, so it cannot get two blocks of different heights right. Blocks from other sessions are more direct still: the auxiliary output connection (`OutputFeed`) never reports a size, so how big those windows are right now depends on "the last client to touch them", unrelated to how big the block on screen is.

**Rule: every window in the grid is pinned with `resize-window -x -y` to the number of cells of its block.** `refresh-client -C` is kept for the focused group, and it now governs windows **outside the grid** — the size is right the moment you switch to one.

### This changes one sentence of §58.2; recorded explicitly

§58.2 says "'grabbing' is not permanent possession but normal taking of turns — the user goes back to iTerm and presses a key, that side becomes latest, and the window changes back". **After pinning that is no longer so**: a manual size takes no part in `window-size` arbitration (measured: `refresh-client -C 200x50` cannot move a pinned window). For as long as iMux shows a block on screen, that window's size belongs to iMux; during that time an external client sees a window that does not follow it, and the letterbox falls on **that** side.

**This was chosen knowing the cost (2026-08-21, signed off manually).** The alternative was "do not pin when shared, fall back to `refresh-client -C`", rejected for two reasons: a non-uniform grid of a shared session would collapse back to a single size, so "why does this block not fill the space" becomes a question that can only be answered by reading code; and it adds a branch that only runs when shared. **Determinism over courtesy** — the old taking of turns, when both clients are in use, bounces back and forth and is no more comfortable than "iMux has the say".

### The cost of pinning and three ways to give it back

Pinning is **server-side** state and outlives our process: measured on an isolated socket, the pinned size is still there after the control client disconnects. If it is not given back, a user attaching from iTerm sees a window squeezed into a corner, with no clue who did it.

1. **A block leaves the grid** → tied to dissolving the group (`retireGroup`); the invariant is "a window is pinned ⟺ it has a live group of controllers".
2. **Cmd+Q** → a subprocess runs synchronously in `applicationWillTerminate`. It is the most commonly taken path, not an edge case.
3. **Self-heal at next launch** → the fallback for force quits / crashes.

### Why it must carry its own marker

tmux **cannot tell** that a window was pinned: measured on 3.6a, `#{window_manual}` is always an empty string and there is no corresponding bit in `#{window_flags}`. Since afterwards we cannot tell which pins are ours and which the user made with their own `resize-window`, "unpin everything at startup" is out — it would wash away sizes the user set themselves. So when pinning we also run `set -w -t <win> @imux_pinned 1`, and self-heal uses `list-windows -a -F '#{?@imux_pinned,#{window_id},}'` to find them again and unpins only those we marked.

> Generalized: **for any feature that changes server-side shared state, before acting ask "afterwards, can it be told that I changed this?"** If it cannot, carry your own marker, and do not count on "only I would do that" to tell them apart.

(Implementation in `Sources/IMuxUI/WindowPinning.swift`; acceptance in the six real-tmux cases of `Tests/IMuxUITests/WindowPinTests.swift`.)

## 58.3 The real interaction model of Split / resize

Dragging a divider:

```text
pixel displacement
 ↓
convert to cell delta (quantize)
 ↓
resize-pane
 ↓
wait for %layout-change
 ↓
redraw from the new layout
```

Feel details that must be polished: cell-quantized snapping, an **optimistic preview** during the drag (draw the divider locally first, align with the real layout on release), and a 50–100 ms debounce. This is the second-largest engineering effort for V1 feel (the first is input latency, §60).

---

# 59. Host Environment Compatibility and Version Policy (new in v0.2)

## 59.1 Decision D2: default server + config lint

iMux runs on the user's **default tmux server** — this is the soul of the product ("discover the sessions you already have"), but it means the user's `.tmux.conf` applies in full. It must be treated as a **hostile environment**.

Three layers of countermeasures:

**1) Startup config lint (§33)**, detecting fatal items:

| Config | Consequence | Handling |
| --- | --- | --- |
| `destroy-unattached on` | sessions are destroyed as soon as iMux disconnects, **directly breaking the §34 core promise** | blocking-level warning |
| `remain-on-exit on` | the pane is not closed after its process exits | the UI must support the `pane_dead` state (§31) |
| unusual `default-command` / hooks | behavior of newly created panes is unpredictable | hint-level warning |

**2) Targeted overrides:** `set-option` on sessions iMux creates (never writing a config file):

* `history-limit 50000` (the precondition of §19; the tmux default is only 2000)
* `@imux_id` (§21)

**3) Config is read-only:** iMux never modifies `~/.tmux.conf`. `extended-keys` is a server-level option (needed by §16.7): offer a "one-click enable" (writing a server option, not a config file) + it can be turned off in settings, and is never changed silently.

## 59.2 Decision D3: version policy

* **Minimum supported tmux is 3.3.** Reason: key control mode capabilities such as pause / `-A` per-pane subscription / `-B` format subscription / extended-keys are concentrated in 3.2+, and 3.3 leaves a margin; the current Homebrew version is far above it.
* CI matrix: **3.3 – 3.6**; capability differences are gated with `#{version}`.
* **Client and server versions must match.** It was first assumed that a mismatch reports `protocol version mismatch`; measured (2026-10-18, a source-built 3.3a against Homebrew 3.6a) it does not — the protocol number has been 8 since tmux 2.0 and that error is never reached. The real symptoms: with an old server + new client, ordinary commands all work and `#{version}` reports the server's version, but `-CC attach` prints nothing and does not exit (iMux sees a handshake timeout); with a new server + old client, every command exits with code 1 + `server exited unexpectedly`. iMux decides on this basis (`TmuxVersionMismatch`: the `list-sessions` before connecting also asks `#{version} #{pid}`) and offers two ways out: continue with a tmux binary that matches the server (keeping the existing sessions; candidates are the server process's own executable, old versions left in the Homebrew Cellar, and common install locations), or list the sessions and programs that will be ended and, after confirmation, `kill-server` (**explicitly stating that existing sessions will be terminated**, never done on the user's behalf).
* **The tmux binary is not bundled.** Reason: when the bundled version does not match the server the user is already running, we are inevitably forced onto a separate server (`tmux -L mux`), which amounts to giving up "discover existing sessions"; the conclusion is to require a Homebrew install + version matrix testing.

---

# 60. Input Latency Budget and Measurement (new in v0.2)

Architectural fact: this path has **no local echo**. Every keystroke is:

```text
send-keys written → tmux processes → application echoes → %output flows back → parse → render
```

What users can feel but cannot name is this number. iTerm2 proves local is acceptable, but "acceptable" must become a number:

| Metric | Budget (local) |
| --- | --- |
| Keystroke → echo p50 | < 15ms |
| Keystroke → echo p99 | < 40ms |
| Keystroke batching tick | ≤ 8ms (batching must not introduce perceptible latency) |

**These three numbers are `[judgment]`, not measured thresholds, and cite no perception research.** The basis for the values: 15 ms is about one frame at 60 Hz, a common dividing line between "cannot feel it" and "feel it a little"; 40 ms is about two and a half frames, the upper bound of "noticeable but tolerable". Once Phase 0's latency probe produces a real distribution, the tier should be redetermined from the measured data — **if the measured p50 is 20 ms and it feels good, what to change is this table, not optimizing down to 15 ms**. Chasing a judgment value as if it were a measured baseline is the easiest mistake to make in this section.

Measurement: the Phase 0 spike has a built-in **latency probe** (the `send-keys` timestamp ↔ the arrival/render timestamp of the corresponding `%output`), as a hard Go/No-Go metric (§47).

Remote corollary (§39): in SSH mode RTT adds directly to every keystroke — explicitly not aligned with local; predictive echo (mosh style) is long-term research.

---

# 61. Terminal Feature Passthrough Matrix (new in v0.2 · appendix)

A trade-off that must be stated for choosing tmux as the engine:

> **The ceiling of iMux's rendering ability is not SwiftTerm, but tmux's forwarding ability.**

Cutting-edge terminal features are capped by tmux support (some can be mitigated with `allow-passthrough`).

**First, one piece of measured good news (tmux 3.6a): at the CSI level tmux passes through.** A made-up private mode `\033[?9999h`, truecolor and `\033[?2026h` all appear unchanged in `%output` (details in §15.3). This narrows this table's risk surface from "all cutting-edge features" to **DCS-class features** (sixel, the iTerm2 image protocol) and features that **need tmux's active participation** (the OSC 52 clipboard).

**Meaning of the status column: `measured` = verified on a real machine; `to measure` = a conclusion must be produced on the §52 version matrix and backfilled, and it must not ship empty.**

| Feature | Depends on | Status | V1 stance |
| --- | --- | --- | --- |
| truecolor (24-bit) | none, CSI passthrough | **measured, 3.6a passes** | supported, not downgraded to 256 colors |
| unknown/private CSI modes | none, CSI passthrough | **measured, 3.6a passes through** | faithful in the live stream; but lost on attach rebuild (the §15.3 rule) |
| synchronized output (DEC 2026) | CSI passthrough | **measured, 3.6a passes through** | supported. Affects Claude Code's redraw smoothness; observe in passing in Phase 0 |
| OSC 52 clipboard | tmux `set-clipboard` + control client-side behavior | to measure | must be supported (the lifeline of remote scenarios), the spike verifies the path |
| OSC 8 hyperlinks | tmux version dependent | to measure | supported (SwiftTerm already has it), the matrix measurement confirms forwarding |
| sixel images | tmux ≥3.4 with it compiled in (DCS) | to measure | degrade by server capability; not promised |
| iTerm2 inline images | `allow-passthrough` (DCS) | to measure | experimental |
| kitty graphics | not supported by tmux | known unsupported | not supported, stated explicitly in the docs |
| OSC 133 semantic prompts | tmux version dependent | to measure | revisit in V2 |

Every "to measure" item must be turned into a conclusion on the CI matrix (§52) and written back to this table — the table exists so that these problems are not first discovered in user issues.

**The corresponding constraint on the renderer side (found by measurement, written here so it is not missed):** SwiftTerm provides a `regionalIndicatorWidth` option, whose documentation explicitly says `.narrow` is for "avoid cursor divergence with tmux", while **the default `.wide` is exactly the one that disagrees with tmux**. The `Terminal` instance of every pane must be set explicitly to `.narrow`, otherwise emoji and CJK lines have a misplaced cursor. "The renderer's default does not match tmux" problems share an origin with this table; record each one as it is found.

---

# 62. One-Sentence Definition (formerly §58)

**iMux is a native graphical workspace for tmux.**

It is not:

> another terminal emulator with tmux support.

It should be:

> **the GUI that tmux never had.**

**(v0.2 positioning addition)** For users in the age of AI agents, the concrete meaning of this sentence is: **every Claude Code / long-task session stays alive in the background, visible at any time, reachable at a glance** — iMux does not understand the content of your tasks (that is Warp's road); it only guarantees you never lose what is running.
