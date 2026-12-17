import AppKit
import SwiftTerm
import SwiftUI
import TmuxRender

/// SwiftTerm's `TerminalView` plus two things: **claim keyboard focus when entering the window** (only for
/// the focused pane), and **take focus on click**.
///
/// The focus claim on entering the window can only land "after it is already in the window": in `makeNSView` the view has no
/// `window` yet and `makeFirstResponder` has nowhere to be called; putting it in `updateNSView` would grab focus
/// on every body evaluation, yanking back focus the user deliberately gave to the sidebar or a text field
/// (explicitly forbidden by invariant 4). `viewDidMoveToWindow` fires exactly on the two transitions
/// "enter / leave the window", and every pane is a brand-new instance anyway.
///
/// **After splits the `claimsFocusOnAppear` gate is required**: one window has N
/// views, each grabbing once when it enters the window, and which one ends up with focus depends on SwiftUI's creation order,
/// so after a split the cursor would jump to another pane for no reason. Only the pane the group
/// designates as focused may grab.
///
/// The click behavior was forced by measurement: **SwiftTerm's `mouseDown` does not call
/// `makeFirstResponder`** (it only handles selection), and AppKit does not change the
/// first responder on click by itself. Without an override, clicking another pane gets only the visual highlight while the keyboard stays where it was.
/// After the override it still calls `super.mouseDown`, so selection and copy work as usual.
///
/// Pane location relies on AppKit's own hit testing; **no home-made mouse monitor + rectangle hit test**:
/// the event has already been delivered to the right view, and computing it again just redoes what AppKit already does correctly,
/// plus we would have to handle coordinate-system conversion and overlap ourselves.
final class FocusClaimingTerminalView: TerminalView {
    /// Which pane this view shows. Used for lookup when focus must land on a specific pane.
    var paneID: String?
    /// Whether to claim focus when entering the window. True only for the pane the group designates as focused.
    var claimsFocusOnAppear = false
    /// The user clicked this pane: hand GUI focus to it.
    var onFocusRequested: (() -> Void)?
    /// Items of the context menu (`TerminalMenu`). The parameters are things only the view can get: copy selection, paste, the URL under the mouse.
    var contextMenuItems: ((TerminalMenu.Pointer) -> [BlockMenuItem])?

    /// Hover faint background for the command being edited (`PromptPointer.swift`).
    var inputHover: InputHover?
    /// Underline for the mouse resting on a URL (`LinkHover`).
    var linkHover: LinkHover?
    /// Gesture state at mouse down, used at mouse up to decide whether it was a clean click.
    var press = PointerPress()
    /// Local monitor for mouse movement inside the window. `mouseMoved` is public rather than open in SwiftTerm, so it cannot be overridden.
    private var moveMonitor: Any?
    /// Hard-cut cursor blink (`CaretBlink.swift`).
    var caretBlinkTimer: Timer?
    var blinkPhaseOn = true
    var lastCaretActivity = Date.distantPast

    /// Strip blinking from the style handed to SwiftTerm; blinking is hard-cut by `CaretBlink`; the style the program asked for is already recorded by SwiftTerm in
    /// `terminal.options.cursorStyle`.
    override func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
        super.cursorStyleChanged(source: source, newStyle: newStyle.steady)
        noteCaretActivity()
    }

    /// When the buffer is swapped (RIS `ESC c`, entering / leaving the alternate screen), stick the viewport back to the bottom.
    ///
    /// SwiftTerm's RIS installs a new buffer (`yDisp` back to 0) but does not clear the "user is scrolling" `userScrolling`;
    /// afterward every output line only advances `yBase`, not `yDisp`, so the viewport stays at row 0 of the new buffer forever, with the cursor outside the viewport.
    /// In the field (owner report, 2026-12-13): after scrolling through the api log, `tsx watch` restarted and sent `ESC c`, the screen froze,
    /// and Ctrl-C / Ctrl-L / switching sessions could not recover it; switching sessions' `PaneStateRestorer` also feeds RIS first.
    /// Criterion: `ScrollbackResetTests`. `scrollTo` is clamped to `[0, max scrollback]` and recomputes `userScrolling` from the target row.
    override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        scrollTo(row: Int.max)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor); self.moveMonitor = nil }
        if window != nil { startCaretBlink() } else { stopCaretBlink() }
        if let window {
            // Since macOS 26, a window without `acceptsMouseMovedEvents` does not receive mouseMoved (SwiftTerm's
            // "Tahoe WindowServer workaround" comment), and the monitor below would get none: the command hover faint background and link underline
            // would never appear (owner report, 2026-10-26). SwiftTerm only turns it on while ⌘ is held / the program enabled mouse reporting.
            // Turn it on before it does: when it later restores "the original value", the original is true and does not switch ours off.
            window.acceptsMouseMovedEvents = true
            // Do not swallow the event: SwiftTerm and other views receive it as usual. The mouse does not move when ⌘ is pressed / released, and the cursor must still change (hand ↔ original).
            moveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .flagsChanged]) { [weak self] event in
                if event.type == .flagsChanged { self?.refreshPointerCursor(event) } else { self?.trackPointer(event) }
                return event
            }
        }
        guard window != nil, claimsFocusOnAppear else { return }
        TerminalFocus.claim(self)
    }

    override func mouseDown(with event: NSEvent) {
        // Control-click = right click (same as "Terminal").
        if event.modifierFlags.contains(.control), popUpContextMenu(event) { return }
        press = PointerPress(clickCount: event.clickCount, dragged: false, selectionWasActive: selectionActive)
        // Claim focus before handing to super: super decides the cursor style from `hasFocus`,
        // and in the other order it would first draw an unfocused cursor and then change it back.
        onFocusRequested?()
        TerminalFocus.claim(self)
        super.mouseDown(with: event)
    }

    /// Right click (or Control-click): first hand focus to this pane (the menu's commands are sent to it), then pop up the menu.
    /// SwiftTerm does not handle right click and does not report it to the program, so the menu pops up even when the foreground enabled mouse reporting (vim, htop).
    ///
    /// Call `popUp` ourselves instead of returning the menu from `menu(for:)`: returning it takes the system context-menu flow, where AppKit appends system items such as "AutoFill" to a text-input view
    /// (SwiftTerm implements `NSTextInputClient`) (user screenshot, 2026-10-26);
    /// a pop-up menu does not get them.
    override func rightMouseDown(with event: NSEvent) {
        if !popUpContextMenu(event) { super.rightMouseDown(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuItems == nil ? super.menu(for: event) : nil
    }

    private func popUpContextMenu(_ event: NSEvent) -> Bool {
        guard let contextMenuItems else { return false }
        onFocusRequested?()
        TerminalFocus.claim(self)
        let selection = selectionActive ? getSelection() : nil
        let copy: (() -> Void)? = selection.flatMap { text in
            text.isEmpty ? nil : { PathMenu.copy(text) }
        }
        let menu = BlockMenuItem.nsMenu(contextMenuItems(TerminalMenu.Pointer(
            copySelection: copy,
            paste: { [weak self] in
                guard let self else { return }
                self.paste(self)
            },
            link: link(at: event))))
        menu.popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
        return true
    }

    /// The URL under the mouse (OSC 8 hyperlink, or one SwiftTerm recognizes from the text), http / https only.
    /// Cell size is computed from view size / cell count: SwiftTerm's cell size is not public, and the view frame is already given in whole cells (`PaneGroupController.frame`).
    private func link(at event: NSEvent) -> URL? { link(atPoint: convert(event.locationInWindow, from: nil)) }

    func link(atPoint point: NSPoint) -> URL? { linkHit(atPoint: point)?.url }

    /// The URL under the mouse, together with its position in the visible area (the hover underline needs it).
    func linkHit(atPoint point: NSPoint) -> (url: URL, text: String, row: Int, col: Int)? {
        let terminal = getTerminal()
        guard let cell = cell(at: point) else { return nil }
        let row = cell.row - terminal.getTopVisibleRow()
        guard let text = terminal.link(at: .screen(Position(col: cell.col, row: row)), mode: .explicitAndImplicit),
              let url = Browsers.webURL(text) else { return nil }
        return (url, text, row, cell.col)
    }

    /// Update the link underline and hint on mouse movement.
    func updateLinkHover(at point: NSPoint?) {
        guard let linkHover else { return }
        guard let point, NSEvent.pressedMouseButtons == 0, let hit = linkHit(atPoint: point) else {
            clearLinkHover()
            return
        }
        linkHover.set(LinkHover.span(of: hit.text, row: hit.row, col: hit.col, in: getTerminal()))
        let tip = L10n.tr("⌘-click to open \(hit.url.absoluteString)", comment: "Terminal link tooltip")
        if toolTip != tip { toolTip = tip }
    }

    func clearLinkHover() {
        linkHover?.set(nil)
        if toolTip != nil { toolTip = nil }
    }

    override func mouseDragged(with event: NSEvent) {
        press.dragged = true
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        copySelectionIfMade(event)
        routePromptClick(event, press: press)
    }

    /// Copy on select (owner decision, 2026-10-16): when this was a drag selection or double / triple click and a selection exists on release, write the clipboard and show "Copied".
    /// A single click (no drag) does not copy: it only clears the old selection or positions the cursor. When the program enabled mouse reporting no selection appears (⇧-drag selection excepted),
    /// so naturally nothing is copied. ⌘C works as before.
    private func copySelectionIfMade(_ event: NSEvent) {
        guard press.dragged || press.clickCount >= 2, selectionActive,
              let text = getSelection(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        CopiedHUD.show(in: self, at: convert(event.locationInWindow, from: nil))
    }

    /// The grid tmux gave this pane (recorded by `TerminalViewSink.resize`). `nil` = none yet.
    var serverGrid: (cols: Int, rows: Int)?

    /// **The grid listens only to tmux.** SwiftTerm's `setFrameSize` recomputes the cell count from the frame every time
    /// (`processSizeChange`), which is a source of truth that knows nothing of `applyServerGrid`;
    /// whichever arrives later wins. When the column count derived from the frame is less than `pane_width`, an `ls`
    /// laid out by the shell for tmux's column count wraps in the middle of a file name (user screenshot, 2026-10-16; `TerminalGridSyncTests`
    /// caught it measured: tmux 132 columns, SwiftTerm 130 columns). Normally the frame is already given in whole cells
    /// (`PaneGroupController.frame(for:)`), and this is only a safety net: if the computation is off, reset to tmux's grid.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let terminal = getTerminal()
        if let grid = serverGrid, terminal.cols != grid.cols || terminal.rows != grid.rows {
            terminal.resize(cols: grid.cols, rows: grid.rows)
        }
    }

    /// Hide SwiftTerm's scroll bar so it no longer deducts width from the frame.
    ///
    /// `scroller` is private and SwiftTerm never sets it to hidden, so `getEffectiveWidth`
    /// always deducts `NSScroller.scrollerWidth(.regular, .overlay)`: 17pt measured on macOS 26,
    /// a bit over two cells. The frame is given as `cols × cell`, yet SwiftTerm can only lay out `cols - 3` columns.
    /// Under splits every pane deducts once, and giving a larger frame cannot compensate (it would cover the neighbor), so hide it;
    /// history is left to tmux anyway (§19), and the local scroll bar is just decoration.
    func hideScroller() {
        for case let scroller as NSScroller in subviews { scroller.isHidden = true }
    }
}

/// Terminal font.
///
/// Monospaced system font (SF Mono) 12pt. SwiftTerm defaults to `NSFont.systemFontSize` (13pt), which looks one size
/// larger side by side with the system Terminal (the Basic profile is 11pt, measured on `com.apple.Terminal`, macOS 26); after matching the system terminal at 11pt
/// users found it too small, so it was set to 12pt (user feedback, 2026-10-16).
enum TerminalFont {
    static let size: CGFloat = 12
    static var normal: NSFont { NSFont.monospacedSystemFont(ofSize: size, weight: .regular) }
}

/// Hosts SwiftTerm's AppKit TerminalView in SwiftUI.
///
/// The view itself holds no tmux state: it is only the display end of a PaneController.
/// But that is **not** a reason to reuse the same view instance: Phase 1's decision D3 (reusing one
/// TerminalView across sessions) was overturned by §13: SwiftTerm's terminal state (the kitty keyboard protocol
/// flags first of all) travels with the view, so reuse leaks the previous pane's state into the next one,
/// and Ctrl+C by the user produces the residue `1b[99;5u`. From Phase 2 on, one visible pane = one episode =
/// one brand-new PaneController + TerminalView, and `ContentView`'s
/// `.id(ObjectIdentifier(controller))` forces a new instance, with dismantle on switching away.
public struct IMuxTerminalView: NSViewRepresentable {
    private let controller: PaneController
    /// Whether this pane is the GUI focus right now. Read only once, at the moment of `makeNSView`:
    /// it decides whether it grabs focus when entering the window, see `FocusClaimingTerminalView`.
    private let isFocused: Bool
    /// The user clicked this pane.
    private let onFocusRequested: () -> Void
    /// Context menu; nil = do not pop up. Called only at pop-up time, and the menu content is computed from the state at that moment.
    private let contextMenuItems: ((TerminalMenu.Pointer) -> [BlockMenuItem])?

    init(controller: PaneController,
         isFocused: Bool = true,
         onFocusRequested: @escaping () -> Void = {},
         contextMenuItems: ((TerminalMenu.Pointer) -> [BlockMenuItem])? = nil) {
        self.controller = controller
        self.isFocused = isFocused
        self.onFocusRequested = onFocusRequested
        self.contextMenuItems = contextMenuItems
    }

    public func makeNSView(context: Context) -> TerminalView {
        var options = TerminalOptions.default
        options.cols = 80
        options.rows = 24
        // History is left to tmux (design doc §19); the renderer keeps only the visible window + a small cache.
        options.scrollback = 5000
        // Must be .narrow: the default disagrees with tmux's wcwidth, and emoji/CJK would misplace the cursor.
        options.regionalIndicatorWidth = .narrow

        // The subclass does just one extra thing: claim keyboard focus when entering the window, see FocusClaimingTerminalView.
        let view = FocusClaimingTerminalView(frame: .zero, font: TerminalFont.normal, options: options)
        view.paneID = controller.paneID
        view.claimsFocusOnAppear = isFocused
        view.onFocusRequested = onFocusRequested
        view.contextMenuItems = contextMenuItems
        view.inputHover = controller.inputHover
        view.linkHover = controller.linkHover
        // Click-to-position-cursor is now routed by the view immediately on mouse up, see `PromptClick`.
        view.getTerminal().semanticPromptClickBehavior = PromptClick.behavior
        // The cursor view is built with the default blinking style: switch it to non-blinking first, see `CaretBlink.swift`.
        view.cursorStyleChanged(source: view.getTerminal(), newStyle: view.getTerminal().options.cursorStyle)
        view.hideScroller()
        let box = context.coordinator
        view.terminalDelegate = box.coordinator

        box.coordinator.onInput = { [weak controller] bytes in
            controller?.handleInput(bytes)
        }
        box.coordinator.onResize = { [weak controller] cols, rows, viewSize in
            controller?.handleResize(cols: cols, rows: rows, viewSize: viewSize)
        }
        // A few keys such as Shift+Enter bypass byte-by-byte forwarding (measured: SwiftTerm sends the same bytes for it and Enter).
        box.interceptor.onSpecialKey = { [weak controller] key in
            controller?.handleSpecialKey(key) ?? false
        }
        box.interceptor.install(on: view)

        applyPalette(to: view, scheme: context.environment.colorScheme)
        let marks = controller.commandMarks
        let search = controller.search
        search.view = view
        controller.errorHighlight.view = view
        // Scrollback scrolling: the visible area changed, so marks and search highlights must move with it. Coalesce to the next run-loop turn: SwiftTerm calls back
        // once per scrolled line, and for large output every newline recomputed the whole screen. Measured (2026-10-29, release, 154x43, `seq 1 2500000`
        // about 27 MB): with synchronous recompute 93% of main-thread samples were in `CommandMarks.recompute`, taking 334 seconds (0.08 MB/s),
        // and after Ctrl+C during large output the prompt did not return within 60 seconds; coalesced it is 2.2 MB/s, the frame interval holds at 16.7 ms, and Ctrl+C takes about 10 seconds
        // (the rest is output already read and queued: iMux applies no backpressure when reading tmux output).
        box.coordinator.onScrolled = { [weak view, weak marks, weak search, weak box] in
            guard let box, !box.scrollRecomputeScheduled else { return }
            box.scrollRecomputeScheduled = true
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    box.scrollRecomputeScheduled = false
                    guard let view, let marks else { return }
                    marks.recompute(view.getTerminal())
                    controller.inputHover.update(view.getTerminal())
                    search?.recompute()
                    controller.errorHighlight.recompute()
                    view.clearLinkHover()   // content moved; recompute the underline on the next mouse move
                }
            }
        }
        controller.bind(sink: TerminalViewSink(view: view, marks: marks, hover: controller.inputHover, search: search,
                                               errorHighlight: controller.errorHighlight))
        return view
    }

    /// **No longer a no-op**: when the terminal palette-follow switch (`TerminalPalette`) is on, a system light/dark
    /// change must feed the colors again: the `TerminalView.nativeBackgroundColor` setter flattens the
    /// color to RGB on the spot, and a dynamic `NSColor` handed to it does not follow by itself.
    /// With the switch off this does nothing (`applyPalette` returns directly), byte-for-byte as before.
    public func updateNSView(_ nsView: TerminalView, context: Context) {
        applyPalette(to: nsView, scheme: context.environment.colorScheme)
    }

    /// Read this switch only once per process.
    ///
    /// **`updateNSView` is a hot path**: every SwiftUI update caused by a `%output` goes through it.
    /// The previous version read `UserDefaults` and built an `NSAppearance` here every time, and did so
    /// **before** checking the switch: a feature that is off by default still added one
    /// allocation to every terminal refresh. Changing this switch needs `defaults write` + an app restart anyway, so reading once is enough.
    /// (It is now on by default, so the short-circuit only helps those who turned it off explicitly; when on, `applyPalette` compares before writing.)
    private static let followsAppTheme = TerminalPalette.followsAppTheme

    private func applyPalette(to view: TerminalView, scheme: ColorScheme) {
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            ?? NSAppearance.currentDrawing()
        // Cursor and selection colors ignore the switch: SwiftTerm's defaults are unsuitable regardless of theme. Compare before writing (hot path).
        if let caret = TerminalPalette.caret(appearance: appearance) {
            if view.caretColor != caret.color { view.caretColor = caret.color }
            if view.caretTextColor != caret.text { view.caretTextColor = caret.text }
        }
        if let selection = TerminalPalette.selection(appearance: appearance) {
            if view.selectedTextBackgroundColor != selection.background {
                view.selectedTextBackgroundColor = selection.background
            }
            if view.selectedTextForegroundColor != selection.foreground {
                view.selectedTextForegroundColor = selection.foreground
            }
        }
        guard Self.followsAppTheme else { return }
        guard let colors = TerminalPalette.colors(
            followsAppTheme: true, appearance: appearance) else {
            return
        }
        // Compare before writing: `updateNSView` runs on every SwiftUI update, and the setter also redraws
        // the layer background. Leave it alone if the color is unchanged.
        if view.nativeBackgroundColor != colors.bg { view.nativeBackgroundColor = colors.bg }
        if view.nativeForegroundColor != colors.fg { view.nativeForegroundColor = colors.fg }
    }

    public static func dismantleNSView(_ nsView: TerminalView, coordinator: Box) {
        coordinator.interceptor.uninstall()
        coordinator.retire()
    }

    public func makeCoordinator() -> Box {
        Box()
    }

    /// SwiftUI allows only one coordinator, so it holds two things here.
    @MainActor
    public final class Box {
        /// Test instrument: verifies that make/dismantle execute in pairs when `.id()` swaps the instance:
        /// this is the only externally observable signal that "the old episode really retired" (see EpisodeTests'
        /// episodeSwapRunsDismantleAndMake). The count is decremented in dismantle,
        /// not in deinit: Box is @MainActor while deinit is nonisolated,
        /// and cannot touch this @MainActor static storage.
        public private(set) static var liveCount = 0
        /// Monotonically increasing, never goes back. `liveCount` alone has a false positive: if SwiftUI
        /// never triggers a new round of make/dismantle for an `.id()` change (the old view is reused in place),
        /// `liveCount` is 1 before and after, and the test would "wrongly" pass: it sees only the net value,
        /// not "whether a generation change ever happened". This counter only goes up, and distinguishes "a new Box was really
        /// created" from "the number coincidentally did not change".
        public private(set) static var totalMakeCount = 0
        let coordinator = TerminalViewCoordinator()
        let interceptor = SpecialKeyInterceptor()
        /// The recompute after scrolling is already queued for the next run-loop turn (`onScrolled`); this batch of scrolls does not queue again.
        var scrollRecomputeScheduled = false
        init() {
            Self.liveCount += 1
            Self.totalMakeCount += 1
        }
        func retire() { Self.liveCount -= 1 }
    }
}

/// Makes `TerminalView` conform to `TerminalSink`, so PaneStateRestorer can rebuild into it.
@MainActor
final class TerminalViewSink: TerminalSink {
    private weak var view: TerminalView?
    /// Command marks: bytes are split by it at OSC 133 `A`/`C`/`D` before being fed (`CommandMarks.feed`).
    private let marks: CommandMarks?
    /// When the mouse rests on a command, the faint background must be recomputed when output changes the screen.
    private let hover: InputHover?
    /// Search highlights: recompute when output changes the screen (`TerminalSearch.scheduleRecompute`, does nothing without a query).
    private weak var search: TerminalSearch?
    /// Error-line faint background: same as above (does nothing when off).
    private weak var errorHighlight: ErrorLineHighlight?

    init(view: TerminalView, marks: CommandMarks? = nil, hover: InputHover? = nil, search: TerminalSearch? = nil,
         errorHighlight: ErrorLineHighlight? = nil) {
        self.view = view
        self.marks = marks
        self.hover = hover
        self.search = search
        self.errorHighlight = errorHighlight
    }

    func feed(_ bytes: [UInt8]) {
        guard let view else { return }
        hover?.scheduleUpdate { [weak view] in view?.getTerminal() }
        search?.scheduleRecompute()
        errorHighlight?.scheduleRecompute()
        (view as? FocusClaimingTerminalView)?.noteCaretActivity()
        guard let marks else { view.feed(byteArray: bytes[...]); return }
        let terminal = view.getTerminal()
        marks.feed(bytes, into: terminal) { view.feed(byteArray: $0[...]) }
        marks.scheduleRecompute { [weak view] in view?.getTerminal() }
    }

    func resize(cols: Int, rows: Int) {
        // Drive only the terminal grid, not the view frame: the frame belongs to SwiftUI layout.
        // This used to be a no-op (assuming "layout has already aligned the size"), but episode rebuild happens
        // in `makeNSView`: the view frame is still .zero, `processSizeChange` returns
        // directly for zero size, and SwiftTerm stays at the options' 80x24. Replaying a 104x43
        // capture then pushes the top content into scrollback; when the first layout later stretches the terminal to the real row count
        // and pulls the content back, the cursor, anchored on a content row, moves down with it: afterward every incremental byte is drawn
        // on the shifted row (Phase 2 acceptance item 6: the new tab's prompt at the top, the echo mid-screen;
        // the cursor on the tmux side was fine throughout). Regression test: RestoreGridTests.
        // Resize the underlying Terminal directly (the same path as the first layout's processSizeChange,
        // without view.resize's softReset, and without triggering the sizeChanged callback, which would feed
        // the view size, with bounds still .zero, to PaneController to compute cellSize).
        (view as? FocusClaimingTerminalView)?.serverGrid = (cols, rows)
        view?.getTerminal().resize(cols: cols, rows: rows)
        marks?.scheduleRecompute { [weak view] in view?.getTerminal() }
        search?.scheduleRecompute()
        errorHighlight?.scheduleRecompute()
    }
}
