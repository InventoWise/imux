import SwiftUI

/// The toolbar at the top of the window (the traffic-light row, 40pt high): after the traffic lights come three buttons: collapse / expand sidebar, port list, Runbook
/// (2026-10-28 after Warp: a row of icons after the traffic lights; Ports and Runbook were two rows in the sidebar menu group, the search button was removed with the ⌘K jump panel,
/// and session search moved to the first row of the sidebar).
///
/// When the sidebar is expanded it is the top of the sidebar column (the left column runs to the window top, same as the Claude desktop app); when collapsed it moves to
/// the top of the terminal area, the buttons still to the right of the traffic lights, used to expand the sidebar again and open Ports / Runbook. **No longer shows a title**: the session name is on the sidebar
/// selected row and the cwd is on the block header's cwd bar, so the title bar's copy would be redundant.
/// The Ports and Runbook buttons carry the tooltips of those two old rows: a selected state when open; an amber dot at the top right on port conflicts; when the Runbook is not open and
/// commands are running, the top right shows the count.
///
/// **The traffic lights are the real system parts, not hand-drawn.** The design draft draws three 12pt dots, because the HTML prototype had no other
/// way; hand-drawing in a real app means: not honoring the system "show symbols on hover" preference, no accessibility
/// labels, double-click-title-bar zoom and a whole set of window behaviors would all have to be rewritten, and the colors drift across macOS versions.
/// On the window side we only do `fullSizeContentView` + a transparent title bar (`applyChrome`; an empty toolbar was tried and backed out),
/// and here we leave room for the traffic lights in the leading edge, then shift the whole row to their vertical center.
public struct TitleBarView: View {
    /// Leading width taken by the system traffic lights. Three 14pt buttons + 20pt spacing + left margin.
    private static let trafficLightInset: CGFloat = 78

    /// The measured vertical center of the traffic lights (from the top of the title bar downward). `nil` = not measured yet.
    @State private var trafficLightCenterY: CGFloat?

    /// Button width, button spacing, horizontal padding of the row. `minimumWidth` uses them to work out whether it fits when the sidebar is narrowest.
    static let buttonWidth: CGFloat = 28
    static let buttonSpacing: CGFloat = 2
    static let horizontalPadding: CGFloat = 10

    let isSidebarOpen: Bool
    let onToggleSidebar: () -> Void
    /// Ports view; nil = no port button shown (tests).
    var ports: PortForensicsModel? = nil
    var onTogglePorts: () -> Void = {}
    /// Runbook; nil = no command book (tests), this button is not shown.
    var runbook: RunbookRowState? = nil
    var onToggleRunbook: () -> Void = {}

    public var body: some View {
        HStack(alignment: .center, spacing: Self.buttonSpacing) {
            Color.clear.frame(width: Self.trafficLightInset - Self.horizontalPadding)
            toolButton(IMuxIcon.sidebar, label: isSidebarOpen ? L10n.tr("Hide Sidebar", comment: "Title bar") : L10n.tr("Show Sidebar", comment: "Title bar"),
                       action: onToggleSidebar)
            if let ports { portsButton(ports) }
            if let runbook { runbookButton(runbook) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.horizontalPadding)
        // **Shift the whole row onto the traffic lights' line.** `.offset` does not take part in layout, so the band is still
        // 40pt and the background does not move, only the content moves up.
        .offset(y: Self.rowOffset(trafficLightCenterY: trafficLightCenterY,
                                  barHeight: IMuxMetric.titleBarHeight))
        .frame(height: IMuxMetric.titleBarHeight)
        // Measuring once is enough: the traffic lights' vertical position does not change with window size. `HostWindowReader` is used rather than
        // `NSApp.keyWindow` -- see that type for the reason (looking up on the spot gets nil or someone else's window).
        .background(HostWindowReader { window in
            // **Push to the next runloop before measuring.** `viewDidMoveToWindow` runs before the window is laid out,
            // the traffic lights are not in place yet and the contentView height is still 0, so the measurement is 0 or negative,
            // and gets blocked by the absurd-value guard of `rowOffset`, so nothing moves -- measured (screenshot, color measured row by row)
            // was exactly this: the divider was back at y=39, yet the pill center still sat at 19.5.
            DispatchQueue.main.async {
                trafficLightCenterY = Self.trafficLightCenterY(in: window)
            }
        })
    }

    private func toolButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        TitleBarToolButton(icon: icon, label: label, action: action)
    }

    /// Port list (⇧⌘P). The tooltip text reuses the old sidebar row (`SidebarPortsRow`).
    private func portsButton(_ ports: PortForensicsModel) -> some View {
        let active = ports.isPanelOpen
        let conflict = ports.banner != nil && !active
        return TitleBarToolButton(
            icon: IMuxIcon.ports,
            label: active ? L10n.tr("Back to Terminal", comment: "Sidebar ports row")
                : (conflict ? L10n.tr("Ports: conflict (⇧⌘P)", comment: "Sidebar ports row")
                            : L10n.tr("Show listening ports (⇧⌘P)", comment: "Sidebar ports row")),
            isActive: active,
            badge: conflict ? .warning : nil,
            accessibilityText: conflict ? L10n.tr("Ports, conflict", comment: "Sidebar ports row, accessibility")
                                        : L10n.tr("Ports", comment: "Sidebar row"),
            action: onTogglePorts)
    }

    /// Runbook (⇧⌘R). When not open the badge is the count of running entries.
    private func runbookButton(_ state: RunbookRowState) -> some View {
        let count = state.isOpen ? 0 : state.runningCount
        return TitleBarToolButton(
            icon: IMuxIcon.commandBook,
            label: state.isOpen ? L10n.tr("Back to Terminal", comment: "Sidebar ports row")
                                : L10n.tr("Show saved commands (⇧⌘R)", comment: "Sidebar runbook row"),
            isActive: state.isOpen,
            badge: count > 0 ? .count(count) : nil,
            accessibilityText: count > 0
                ? L10n.tr("Runbook", comment: "Sidebar tab: saved commands") + ", "
                    + L10n.tr("\(count) running", comment: "Sidebar runbook row, accessibility")
                : L10n.tr("Runbook", comment: "Sidebar tab: saved commands"),
            action: onToggleRunbook)
    }

    /// The minimum width this row needs with all buttons present (traffic lights + three buttons + padding). Even the narrowest sidebar
    /// (`IMuxMetric.sidebarWidthRange.lowerBound`) must fit it, otherwise the buttons overlap the traffic lights.
    static func minimumWidth(buttons: Int) -> CGFloat {
        trafficLightInset + CGFloat(buttons) * buttonWidth
            + CGFloat(max(buttons, 0)) * buttonSpacing + horizontalPadding
    }

    /// The vertical center of the traffic lights, **counted from the top of the title bar downward**. Read only, never changed.
    ///
    /// Moving the frame of `standardWindowButton` is notorious for breaking after system updates, so here we
    /// do the opposite: make **our own row** adapt to them. Reading their position has no such risk.
    ///
    /// Under `fullSizeContentView` the contentView spans the whole window, and its top is the top of the title bar;
    /// AppKit coordinates go bottom-up, so subtract once from the height.
    static func trafficLightCenterY(in window: NSWindow?) -> CGFloat? {
        guard let window,
              let button = window.standardWindowButton(.closeButton),
              let content = window.contentView else { return nil }
        let box = content.convert(button.bounds, from: button)
        // **Respect `isFlipped`.** `NSHostingView` has a flipped coordinate system (SwiftUI uses a top-left origin),
        // while an ordinary NSView does not. Computing as if unflipped gives `700 - 13 = 687` in the real app
        // -- a number blocked outright by the absurd-value guard, with the symptom "changing it is as good as not changing it".
        let centerY = content.isFlipped ? box.midY : content.bounds.height - box.midY
        return centerY
    }

    /// How much the row must shift. **If it cannot be measured, or measures an absurd value, do not shift** -- better to be a few pt off and stay centered
    /// than to shift by a guessed constant: the system buttons' positions change across macOS versions,
    /// the versions where the guess is wrong would shift further, and nobody re-checks that kind of error.
    static func rowOffset(trafficLightCenterY: CGFloat?, barHeight: CGFloat) -> CGFloat {
        guard let center = trafficLightCenterY, center > 0, center < barHeight else { return 0 }
        return center - barHeight / 2
    }
}

/// Tool buttons beside the traffic lights (collapse sidebar, port list, Runbook). Hover: the icon darkens and a light gray rounded background is laid under it (owner decision, 2026-10-26),
/// the same hover as the × at the top right of the block title bar (`HeaderIconButton`). When active (`isActive`): a permanent light background, the icon turns accent.
private struct TitleBarToolButton: View {
    enum Badge: Equatable {
        /// Amber dot: port conflict.
        case warning
        /// Number: count of running commands.
        case count(Int)
    }

    let icon: String
    let label: String
    var isActive = false
    var badge: Badge? = nil
    var accessibilityText: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(isActive ? IMuxColor.accent : (hovering ? IMuxColor.fg : IMuxColor.fg2))
                .frame(width: TitleBarView.buttonWidth, height: 22)
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                    .fill(isActive || hovering ? IMuxColor.sel : .clear))
                // The badge is laid over the button's top right and takes no layout: with or without a badge the button position does not move.
                .overlay(alignment: .topTrailing) { badgeView }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .help(label)
        .accessibilityLabel(accessibilityText ?? label)
        .accessibilityAddTraits(isActive ? [.isSelected, .isButton] : .isButton)
    }

    @ViewBuilder
    private var badgeView: some View {
        switch badge {
        case .warning:
            Circle().fill(IMuxColor.warn)
                .frame(width: 7, height: 7)
                .overlay(Circle().strokeBorder(IMuxColor.bgSide, lineWidth: 1.5).padding(-1.5))
                .offset(x: -2, y: 1)
        case .count(let n):
            // Green background with white text: the same color as the "running" status dot in the Runbook. Beyond 99 write 99+, so the badge does not widen the button.
            Text(verbatim: n > 99 ? "99+" : String(n))
                .font(.system(size: 8.5, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(Color.white)
                .padding(.horizontal, 3)
                .frame(minWidth: 13, minHeight: 13)
                .background(Capsule().fill(IMuxColor.running))
                .overlay(Capsule().strokeBorder(IMuxColor.bgSide, lineWidth: 1.5).padding(-1.5))
                .fixedSize()
                .offset(x: 3, y: -4)
        case nil:
            EmptyView()
        }
    }
}
