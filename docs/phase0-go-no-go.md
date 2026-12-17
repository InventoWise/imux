# Phase 0 Go/No-Go Report

Environment: tmux 3.6a (`/opt/homebrew/bin/tmux`) · SwiftTerm 1.17.0 · Swift 6.2.4 / Xcode 26.3 · macOS 26 arm64

Test scale: **all 90 tests green** (Swift Testing, unit tests in parallel + integration tests serialized); all 18 tasks completed and committed.

---

## Verdict

- [x] **GO** — all four gates met, Claude Code acceptance passed, proceed to Phase 1 (single-pane GUI)
- [ ] NO-GO

The basis for the verdict is below. **One known gap does not affect GO, but must be carried into Phase 1** (see "Still not covered").

---

## T0 One-off fidelity probe (precondition)

Date: 2026-08-09　Verdict: **continue**

Scenario: `vim /etc/hosts` on an isolated socket, pane 80x24, initial state `alternate_on=1`, `keypad_cursor_flag=1`.

| Observation | Result | Evidence |
| --- | --- | --- |
| A complete vim screen appears | Pass | capture returns 24 lines, exactly the pane height |
| Content readable, no misalignment | Pass | first 23 lines compared with `/etc/hosts` line by line, 23/23 identical |
| Status line in the right place | Pass | line 24 is `"/etc/hosts" [readonly] 43L, 1135B` |
| Color path works | Pass | see the note below |

**Two traps that cause misjudgment (both were actually hit):**

1. In the line-by-line comparison, tabs show up as "different": vim expands `\t` to spaces before drawing to the screen, and capture returns the **screen**, not the file. This is correct behavior.
2. The vim on this machine has `syntax=OFF`, so it does not emit colors at all. Seeing zero escape sequences does not imply that `capture-pane -e` is broken. Verifying with a scenario that is guaranteed to have color confirmed that `-e` works, and that **truecolor is equally faithful on the attach rebuild path**.

---

## Gate measurements

| # | Gate | Budget | Measured | Verdict |
| --- | --- | --- | --- | --- |
| 1 | Keystroke echo p50 | < 15 ms (judgment value, see design doc §60) | **0.56 ms** | Pass (about 27x margin) |
| 1 | Keystroke echo p99 | < 40 ms (judgment value) | **1.39 ms** | Pass (about 29x margin) |
| 2 | Attach fidelity (alt-screen) | character diff = 0 | **0** | Pass |
| 2 | Attach fidelity (main screen, with color / CJK / emoji) | character diff = 0 | **0** | Pass |
| 2 | Attribute (color / reverse video) fidelity | attribute diff = 0 | **0** | Pass |
| 3 | Responsiveness recovery after a flood | usable within 8 seconds | **Pass** | Pass |
| 3 | Resync atomicity | deltas intercepted during resync = 0 | **0** | Pass |
| 3 | Hidden pane stream closed | output count = 0 | **0** | Pass |
| 4 | Memory growth under sustained output (90s) | < 50 MB | **0.0 MB** (baseline 32MB / peak 32MB / final 29MB) | Pass |

**What gate 1 tells us:** 0.56 ms shows that the 15/40 ms in design doc §60 are extremely conservative judgment values. Following that section's own guidance, **the table should later be adjusted from measurements, not chased as targets**. Remote mode (§39) is where this budget will actually be consumed.

---

## Phase 0 implementation reflection (2026-08-11) and fixes

After Phase 0 wrapped up, a first-principles reflection on the **implementation itself** found four problems by measurement; all have been fixed.

| # | Problem | Measured evidence | Fix |
| --- | --- | --- | --- |
| 1 | **Gate 3's atomicity assertion was unfalsifiable** | `leaks` only increments inside the resync window, yet `resyncCount = 0` — the assertion could never fail | Inject `.pause` to drive the real recovery path, and add two assertions: `resyncs > 0` (the path really ran) and `withheld > 0` (deltas were really held back inside the window). Now measured: **1200–8800 withheld / 0 leaked** |
| 2 | **fd leak after `%exit`** | 5 connections = +5 fds. `handleExit` handled the exit without calling `transport.terminate()` | Extracted an idempotent `teardown()` shared by both paths. Measured: **0 fd growth** after 6 connections |
| 3 | **`client.events` was unicast** | Sent 10 commands; two consumers got 8 and 4 | Added `TmuxEventDispatcher`: a single consumer reads and fans out to multiple subscribers. Measured: three subscribers each received 12/12/12 |
| 4 | **4 fake tests** | The migration regex wrongly tagged helper actors' `bump()`/`begin()`/`end()`/`noteLeak()` as `@Test` | Removed. The earlier "90 tests" was really 86 real + 4 empty shells |

### The "%pause never fired" technical debt is resolved

It was originally listed as the first item of Phase 1. The full `pause → resync → continue` path is now driven by **injecting** `.pause`, and the guard was exercised on 1200+ real deltas.

An honest note: the path is driven by injection rather than by waiting for tmux to emit it naturally. On this machine tmux never pauses (the client consumes too fast; the maximum observed lag is 1–2 ms). What this verifies is that the **recovery logic is correct**, not under what load tmux will pause. The latter has to wait for real slow-client scenarios (remote SSH, extreme load).

### Why the test window is artificially widened

`withheld > 0` was flaky at first: running alone gave 3770, running the full suite gave 0, because the production resync window is only a few milliseconds and whether a delta lands inside it is pure luck. The guard's correctness does not depend on the window's length, so the test widens the window with a fixed 800 ms sleep inside the resync closure. Three consecutive runs were stable (1806 / 1643 / 1245).

### Dead code cleaned up along the way

`FlowController.isPaused`, `PaneStateRestorer.knownUnrestorable` (the list is authoritative only in design doc §15.3), the `TmuxCore` placeholder enum, `PaneTerminalSession.pendingReplies`, and `TmuxInput.sgrMouseSequence` (mouse encoding is outside §47's scope and has no consumer; left for Phase 1).

---

## Still not covered (carried into Phase 1)

- **IME composition**: the macOS input method lives at the `NSTextInputClient` layer; the spike reads stdin byte by byte, so there is no object under test. It belongs to Phase 1's AppKit GUI.
- **chaos fixtures**: `server_killed.txt` / `protocol_version_mismatch.txt` listed in plan §28 were not created. The fd leak bug lived exactly in this gap — it is now covered behaviorally by `TeardownTests`, but protocol-level fixtures are still missing.
- **Multi-client semantics (§58)**: the spike is one client with one pane; `window-size` conflicts, focus decoupling and letterboxing are all unverified.

---

## Claude Code acceptance (2026-08-10 · completed)

Measured against Claude Code v2.1.212. The acceptance deliberately **does not press Enter to submit**; all assertions are made at the input-box level —
verifying the input pipeline without sending any request to the API. It can be re-run:

```bash
MUX_ACCEPT=1 swift test --filter ClaudeCodeAcceptance
```

| Item | Result | Basis |
| --- | --- | --- |
| Complete screen shown | **Pass** | 16 non-empty lines after attach rebuild, first line `╭─── Claude Code v2.1.212 ───…───╮` complete |
| Text echo | **Pass** | ASCII marker appears in the input box |
| CJK | **Pass** | `中文测试` rendered contiguously, no continuation-cell spaces |
| Paste | **Pass** | `paste;with"quotes"and{braces}` complete character by character — `;`, quotes and braces are exactly the characters that break send-keys string concatenation |
| **Shift+Enter** | **Pass** | the text before and after the newline landed on different lines, and neither was submitted. Holds with `extended-keys` both on **and** off |
| Ctrl+C | **Pass** | the input box was cleared |
| Session survives exit | **Pass** | the core promise of §34, verified earlier |
| IME composition | **Not covered** | the macOS input method lives at the NSTextInputClient layer; the spike CLI only reads raw bytes and has no such layer. Left for Phase 1's GUI |

### Corrected an assumption in the design doc

§16.7 assumed Shift+Enter needs server-side `extended-keys on`. **It works with both configurations** — this machine's server defaults to `extended-keys off` and Shift+Enter still inserts a newline correctly. The option is not required on the `send-keys S-Enter` path that iMux uses. "One-click enable extended-keys" in §59.1 is therefore downgraded from required to optional.

> **Correction (2026-08-12, Phase 1 T7 acceptance)**: the conclusion above holds only for the **keyboard-protocol state of that
> Claude Code instance at the time**. Byte-level measurement shows that `send-keys S-Enter` writes
> `0a` to the pane in all four configurations, and a **kitty-mode** Claude Code treats `0a` as **submit** —
> the newline semantics flip with the protocol state the pane's application is in. Phase 1 dropped the named-key channel
> and sends ESC-CR instead (`1b 0d`, the official binding from Claude Code's terminal-setup; measured to produce a newline in both states).
> Lesson: acceptance was done by behavior ("I saw a newline") without asking about the mechanism ("which bytes, and who interprets them in which
> state"), so the conclusion drifted with the environment. See the second round of T7 in phase1-notes.md (not published).

### A design principle discovered during acceptance

On the first run the attach screen was shifted by one line. The root cause was neither rendering nor capture, but **the delta stream still being fed during the rebuild**: the pump had already written `%output` into the renderer, then restore overwrote the whole screen with the capture, and the starting point was no longer where it had been.

This is **two instances of the same principle** as the pause resync in §18:

> Any capture-based rebuild must be atomic with respect to the delta stream — close the stream, rebuild, then reopen the stream.

Design doc §15 originally described only the **content** of the attach rebuild and did not state this ordering constraint. It has been added to §15.4.

## Unexpected protocol-level findings (all written back to the design doc)

While writing the plan and implementing, **12 facts not recorded in the design doc** were found, 6 of which would cause functional defects:

| # | Finding | What happens if you don't know it |
| --- | --- | --- |
| 1 | control mode needs a PTY; a pipe fails outright | cannot connect, reports `tcgetattr failed` |
| 2 | The PTY line discipline echoes the commands written | the parser reads its own commands |
| 3 | Output is wrapped in DCS (`ESC P 1000 p` … `ESC \`) | first-line parse failure |
| 4 | The command number of `%begin` is field 2 | replies are matched wrongly |
| 5 | `%layout-change` carries three arguments | layout parse failure |
| 6 | **`%unlinked-window-close` coexists with `%window-close`** | tabs closed in the GUI do not disappear |
| 7 | `saved_cursor_x/y` returns an empty string on a new pane | parse crash |
| 8 | **A command output line can start with `%` (pane id)** | all output whose first field is a pane id is swallowed |
| 9 | **The unsolicited block at attach has flags=0 and steals the first waiter** | every later reply is off by one |
| 10 | **`%output` is raw byte passthrough, `capture-pane` is a semantic re-render** | basis for the fidelity layering; golden comparison must compare cells, not bytes |
| 11 | **SwiftTerm's `regionalIndicatorWidth` default differs from tmux** | cursor misplaced on emoji / CJK lines |
| 12 | `CharData.defaultAttr` is internal, `CharData.Null` is a `static var` | compile failure under strict concurrency |

One more belongs to engineering practice: the repository's `* text=auto` normalizes the CRLF in fixtures, so they must be excluded with `.gitattributes`.

---

## Three real bugs fixed during implementation

None of these three could have been found by offline unit tests; all were exposed by "connecting to a real tmux":

1. **Command output starting with `%` was dropped as a protocol notification** (finding 8). The parser now tracks the `%begin`/`%end` block context.
2. **An unsolicited block stole a waiter** (finding 9). The queue filters non-reply blocks by flags, and `connect()` asserts that the handshake got its own marker — if tmux ever changes the semantics it blows up immediately instead of silently shifting.
3. **Writes were thrown into a stray Task, breaking the FIFO premise.** Concurrent commands can reach the PTY in a different order than they were registered, so a command got someone else's response. Writes are now completed synchronously inside the actor's critical section.

There was also one on the test-baseline side: the first run of gate 2 showed 142 character differences, and the root cause was that `PTY.open` unconditionally called `cfmakeraw`, which turned ONLCR off, so **the golden baseline itself was wrong**. Had we changed the tmux side to fit the baseline, correct behavior would have been broken.

---

## Known non-faithful states (attach rebuild)

Rule: **anything tmux's own screen model does not track cannot be restored at attach.**

- charset shift (SO/SI, G0/G1)
- custom tab stops (HTS)
- kitty keyboard protocol stack depth
- the full attributes saved by DECSC (beyond the position)
- private modes tmux does not understand — the live stream can pass them through, but an attach rebuild has no way of knowing they were ever enabled

These differences are not counted as failures when they show up in golden comparison, but must be registered one by one. The current two scenarios measured a diff of 0, which suggests common TUIs do not touch these boundaries.

---

Signed off by: ______　　Date: ______
