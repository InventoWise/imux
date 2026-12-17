import AppKit
import SwiftTerm
import SwiftUI
import Testing
@testable import IMuxUI

/// Who owns keyboard focus after a new episode appears.
///
/// This is a defect found by manual acceptance: under the per-episode architecture of §13, every time "a pane becomes visible"
/// the **old TerminalView is destroyed and a brand-new one is created** (`ContentView.terminal` uses
/// `.id(ObjectIdentifier(controller))` to force swapping the instance). AppKit does not carry the first
/// responder over: the new view has no focus the moment it appears, and the user must first click the terminal with the mouse
/// before typing. Phase 1 never swapped views, so this never surfaced. Three symptoms with one root cause:
/// after committing a double-click rename focus goes to the sidebar, after creating a new tab you cannot type directly, after switching tabs you cannot type directly.
///
/// The technique follows `InterceptorDispatchTests` (`NSHostingView` + `NSWindow` driving a real
/// view tree) and an offscreen window + `makeFirstResponder`:
/// `makeFirstResponder` needs neither a key window nor `orderFront`, so focus ownership
/// is fully verifiable in an offscreen window. What **cannot be tested** is the real mouse-click path (injected
/// mouse events do not reach SwiftUI's `.onTapGesture`).
@Suite("Keyboard focus of a new episode", .serialized)
@MainActor
struct TerminalFocusTests {
    /// Same shape as `ContentView.terminal`: `.frame(letterbox)` + `.id(controller)`.
    /// Changing the controller changes the NSView instance: this is the shape common at the view layer to switching tabs / creating a tab / a successful reconnect,
    /// and this suite uses it in place of a real tmux round trip.
    ///
    /// `letterbox` reproduces the `.frame` on `ContentView.terminal` that changes, to drive
    /// "follow-up update rounds of the same episode".
    private struct EpisodeHost: View {
        let controller: PaneController
        var letterbox: CGSize?
        var body: some View {
            IMuxTerminalView(controller: controller)
                .frame(width: letterbox?.width, height: letterbox?.height)
                .id(ObjectIdentifier(controller))
        }
    }

    /// The "elsewhere" for focus. A bare NSView's `acceptsFirstResponder` is false, so it cannot be a target;
    /// in production this position is held by the sidebar list.
    private final class DecoyView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private func findTerminalView(in root: NSView) -> TerminalView? {
        if let terminal = root as? TerminalView { return terminal }
        for sub in root.subviews {
            if let found = findTerminalView(in: sub) { return found }
        }
        return nil
    }

    /// Arrival assertions use polling (existing project convention): SwiftUI does not guarantee that assigning `rootView` immediately
    /// builds the new NSView synchronously. "Cannot find an instance different from previous" is built straight into the termination condition,
    /// and a timeout makes `#require` fail.
    private func pollForTerminalView(
        in hosting: NSView, notEqualTo previous: TerminalView?
    ) async throws -> TerminalView? {
        for _ in 0..<50 {
            hosting.layoutSubtreeIfNeeded()
            if let current = findTerminalView(in: hosting), current !== previous {
                return current
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    private struct Stage {
        let window: NSWindow
        let hosting: NSHostingView<EpisodeHost>
        let decoy: DecoyView
    }

    /// Deliberately **not** calling `orderFront`: `makeFirstResponder` does not need it, and measured, it makes the
    /// test process exit silently.
    private func makeStage(controller: PaneController) -> Stage {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false     // otherwise the release from close() stacks with ARC into a double release
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let hosting = NSHostingView(rootView: EpisodeHost(controller: controller))
        hosting.frame = NSRect(x: 0, y: 60, width: 800, height: 540)
        let decoy = DecoyView(frame: NSRect(x: 0, y: 0, width: 800, height: 60))
        container.addSubview(hosting)
        container.addSubview(decoy)
        window.contentView = container
        hosting.layoutSubtreeIfNeeded()
        return Stage(window: window, hosting: hosting, decoy: decoy)
    }

    private func makeController(pane: String) -> PaneController {
        let controller = PaneController()
        controller.adopt(paneID: pane)
        return controller
    }

    // MARK: - Invariant 1: a new episode can be typed into right away

    @Test("A terminal view that appears for the first time takes keyboard focus itself")
    func newTerminalViewClaimsKeyboardFocus() async throws {
        let stage = makeStage(controller: makeController(pane: "%0"))
        defer { stage.window.close() }

        let terminal = try #require(
            await pollForTerminalView(in: stage.hosting, notEqualTo: nil),
            "TerminalView not found in the host: makeNSView did not run")
        #expect(stage.window.firstResponder === terminal,
                "the new terminal view did not become first responder, got \(String(describing: stage.window.firstResponder))")
    }

    @Test("After swapping the episode, focus lands on the new terminal view")
    func swappingEpisodeMovesFocusToTheNewTerminalView() async throws {
        let stage = makeStage(controller: makeController(pane: "%0"))
        defer { stage.window.close() }
        let first = try #require(
            await pollForTerminalView(in: stage.hosting, notEqualTo: nil))
        // Precondition: focus really is on A. Do one more makeFirstResponder rather than relying on
        // the conclusion of the previous test, so that even if invariant 1 is broken this one tests only "the generation swap".
        #expect(stage.window.makeFirstResponder(first))
        try #require(stage.window.firstResponder === first)

        stage.hosting.rootView = EpisodeHost(controller: makeController(pane: "%1"))
        let second = try #require(
            await pollForTerminalView(in: stage.hosting, notEqualTo: first),
            "swapping the controller did not produce a new TerminalView, the criterion is invalid")

        #expect(stage.window.firstResponder === second,
                "after swapping the episode focus did not follow to the new view, got \(String(describing: stage.window.firstResponder))")
    }

    // MARK: - Invariant 2: while a rename is in progress, focus must not be stolen

    /// Here `decoy` stands in the place of the rename text field: at this moment it holds keyboard focus. Driving it with a real
    /// `TextField` is not possible: SwiftUI's `@FocusState` waits for its own update round,
    /// while the decision of the rule "no stealing during rename" lies entirely in `TerminalFocus.isRenaming`;
    /// which NSView focus actually lands on does not affect the criterion.
    @Test("While a rename is in progress, a newly appearing episode does not steal focus")
    func doesNotStealFocusWhileRenaming() async throws {
        let stage = makeStage(controller: makeController(pane: "%0"))
        defer {
            TerminalFocus.endRenaming(stage.window)   // clear after use, write the pairing explicitly
            stage.window.close()
        }
        let first = try #require(
            await pollForTerminalView(in: stage.hosting, notEqualTo: nil))
        #expect(stage.window.makeFirstResponder(stage.decoy))
        try #require(stage.window.firstResponder === stage.decoy)
        TerminalFocus.beginRenaming(stage.window)

        // Reproduce the real timing: when double-clicking an unselected tab, the episode swapped by the first click may land only after
        // the rename field has already opened.
        stage.hosting.rootView = EpisodeHost(controller: makeController(pane: "%1"))
        let second = try #require(
            await pollForTerminalView(in: stage.hosting, notEqualTo: first),
            "swapping the controller did not produce a new TerminalView, the criterion is invalid")
        // Absence assertion -> fixed observation window.
        try await Task.sleep(for: .milliseconds(300))

        #expect(stage.window.firstResponder === stage.decoy,
                "focus was taken by the new episode while a rename was in progress, got \(String(describing: stage.window.firstResponder))")
        // Not stealing focus does not mean it cannot be found: once the rename ends, the focus is to be returned to exactly this new view.
        #expect(TerminalFocus.terminal(in: stage.window) === second,
                "the current terminal view cannot be found by window, so there would be nothing to return focus to when the rename ends")
    }

    // MARK: - The contract of claim

    /// These two boundaries are the last gate of "not stealing too far", and they depend on no SwiftUI behavior.
    @Test("In the renaming state claim refuses to move focus")
    func claimIsANoOpWhileRenaming() throws {
        let stage = makeStage(controller: makeController(pane: "%0"))
        defer {
            TerminalFocus.endRenaming(stage.window)
            stage.window.close()
        }
        let terminal = try #require(findTerminalView(in: stage.hosting))
        #expect(stage.window.makeFirstResponder(stage.decoy))
        TerminalFocus.beginRenaming(stage.window)

        #expect(!TerminalFocus.claim(terminal))
        #expect(stage.window.firstResponder === stage.decoy, "the existing focus must not be moved in the renaming state")
    }

    @Test("When the view is not yet in a window, claim ends quietly")
    func claimIsANoOpForAViewWithoutAWindow() {
        // No need to clear the renaming state first: isRenaming is now stored per window (`NSHashTable.weakObjects()`),
        // and this view does not even have a window, so the `terminal.window` guard in the first step of `claim` already
        // keeps it out, regardless of "whether another window in the process is renaming": the former process-level
        // static was what needed this defensive cleanup, to guard against pollution by a begin left unpaired by the previous test.
        //
        // `makeFirstResponder` can only be initiated by a window, and with no window there is nothing to talk about:
        // this is exactly why `makeNSView` cannot hand over focus; the landing point must be after entering the window.
        #expect(!TerminalFocus.claim(DecoyView(frame: .zero)))
    }

    // MARK: - Per-window isolation (T4: after isRenaming changed from a process-level Bool to per-window storage)

    /// This is the core invariant this change set out to establish, with not a single assertion before it: the five existing tests
    /// all call `makeStage()` only once (= one window), so they proved only "the signature changed and the old semantics within the same
    /// window are not broken", and cannot prove that the words "per window" really take effect.
    ///
    /// Both `InterceptorDispatchTests` and this suite create a real `NSWindow` +
    /// `IMuxTerminalView` (the latter's `viewDidMoveToWindow` calls `claim`), and being two
    /// different suites, Swift Testing runs them concurrently by default: this is not a paper hypothesis: before the change
    /// (the process-level `Bool`), when one side was renaming and the other happened to create a terminal view, it would hit a focus claim failure
    /// entirely unrelated to itself.
    @Test("One window renaming does not freeze claim in another window")
    func renamingOneWindowDoesNotBlockClaimInAnother() throws {
        let stageA = makeStage(controller: makeController(pane: "%0"))
        let stageB = makeStage(controller: makeController(pane: "%1"))
        defer {
            TerminalFocus.endRenaming(stageA.window)
            stageA.window.close()
            stageB.window.close()
        }
        let terminalB = try #require(findTerminalView(in: stageB.hosting))

        TerminalFocus.beginRenaming(stageA.window)

        #expect(TerminalFocus.claim(terminalB),
                "isRenaming is now stored per window: A renaming must not cause B's new episode to fail to take focus")
    }

    /// Pins the **primitive contract** of `TerminalFocus`: the renaming table is stored per window, and unlocking unlocks only the one
    /// you name. Naming the wrong window -> the target window is still stuck (`claim` is always false); naming the right one -> recovers.
    ///
    /// Throughout, only `TerminalFocus` primitives are called, and the test itself manually passes a wrong window to simulate a caller
    /// naming the wrong one. The entry to the renaming state used to be a double-click on the tab strip, removed with spec 2026-10-15,
    /// so only the primitive's own contract is guarded here.
    @Test("TerminalFocus primitive: unlocking unlocks only the named window (naming the wrong window does not unlock)")
    func endRenamingMustTargetTheWindowThatActuallyBeganRenaming() throws {
        let stageA = makeStage(controller: makeController(pane: "%0"))
        let stageB = makeStage(controller: makeController(pane: "%1"))
        defer {
            TerminalFocus.endRenaming(stageA.window)
            TerminalFocus.endRenaming(stageB.window)
            stageA.window.close()
            stageB.window.close()
        }
        let terminalA = try #require(findTerminalView(in: stageA.hosting))

        TerminalFocus.beginRenaming(stageA.window)
        // Manually pass a wrong window (B) to simulate "the caller named the wrong one". Note that this mismatch is **made by the test
        // itself**.
        TerminalFocus.endRenaming(stageB.window)
        #expect(!TerminalFocus.claim(terminalA),
                "unlocking B also released A: the renaming table is then not stored per window")

        // Unlock only when the right window is named.
        TerminalFocus.endRenaming(stageA.window)
        #expect(TerminalFocus.claim(terminalA), "claim must recover after naming the right window")
    }

    // MARK: - Invariant 4: focus is handed over only when "a new episode appears", not stolen on every update

    /// **What this can falsify, stated plainly**: it blocks "hanging the focus claim somewhere that runs on every body
    /// evaluation": the `.onChange` / `.task` / `onAppear` on the `ContentView` side are all within range. It **cannot block**
    /// writing `claim` into `IMuxTerminalView.updateNSView`: measured (temporarily adding a counter probe to `updateNSView`),
    /// on this view tree, whether changing `.frame` or the environment, SwiftUI's increment of this representable's
    /// `updateNSView` is **0**: it is called only once at creation, and afterwards, with the controller
    /// unchanged, the whole round is skipped. So the half "do not steal in updateNSView" is guaranteed by **the choice of landing point**
    /// (`updateNSView` stays an empty implementation and the claim is written in
    /// `FocusClaimingTerminalView.viewDidMoveToWindow`), not by this test.
    /// `FocusClaimingTerminalView.viewDidMoveToWindow`), not by this test.
    @Test("Follow-up updates of the same episode do not take focus back from elsewhere")
    func plainUpdatesDoNotStealFocusBack() async throws {
        let controller = makeController(pane: "%0")
        let stage = makeStage(controller: controller)
        defer { stage.window.close() }
        let terminal = try #require(
            await pollForTerminalView(in: stage.hosting, notEqualTo: nil))

        // The user deliberately hands focus elsewhere (real counterpart: clicking the sidebar's session list).
        #expect(stage.window.makeFirstResponder(stage.decoy))
        try #require(stage.window.firstResponder === stage.decoy)

        // Same controller -> `.id()` unchanged -> the same NSView is kept and only updateNSView runs.
        // The letterbox must really change, otherwise SwiftUI skips the whole round (see the comment on EpisodeHost).
        stage.hosting.rootView = EpisodeHost(controller: controller,
                                             letterbox: CGSize(width: 400, height: 300))
        stage.hosting.layoutSubtreeIfNeeded()
        // Absence assertion -> fixed observation window (existing project convention).
        try await Task.sleep(for: .milliseconds(300))

        try #require(findTerminalView(in: stage.hosting) === terminal,
                     "the view was swapped, so this no longer tests the updateNSView path")
        #expect(stage.window.firstResponder === stage.decoy,
                "on update the focus the user handed away was forcibly taken back, got \(String(describing: stage.window.firstResponder))")
    }
}
