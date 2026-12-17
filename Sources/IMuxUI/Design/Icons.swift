import SwiftUI

/// Icons from the design spec.
///
/// All icons in the spec are assembled from CSS boxes, with the note "the target project should replace them with equivalent
/// icons from its own icon system and need not replicate the CSS drawing" — on macOS the equivalent is SF Symbols.
///
/// **But one class cannot be replaced with a symbol: the activity badge and the certainty ring.** They are not decoration; they are the carrier of the spec's
/// hard constraint "state is always expressed with both shape and color" — solid ring = verified, dashed ring = unknown,
/// filled dot = bell, hollow circle = silent. Swapping in any approximate symbol would erase this distinction,
/// leaving only color to look at for color-blind users and in grayscale screenshots. These few are drawn by hand.
public enum IMuxIcon {
    /// The port view (spec 2026-10-16-imux-port-view-design §3.1): Apple's standard symbol for networking.
    public static let ports = "network"
    public static let folder = "folder"
    public static let clock = "clock"
    public static let gear = "gearshape"
    /// The "arrow keys become ^[[A" hint.
    public static let keyboardEcho = "keyboard"
    /// "About iMux" in Settings.
    public static let about = "info.circle"
    /// Settings page "General".
    public static let general = "gearshape"
    /// The "install shell integration" hint in the terminal area.
    public static let shellIntegration = "terminal.fill"
    public static let search = "magnifyingglass"
    public static let close = "xmark"
    public static let refresh = "arrow.clockwise"
    public static let file = "doc"
    public static let localHost = "desktopcomputer"
    public static let remoteHost = "network"
    public static let check = "checkmark"
    public static let back = "chevron.left"
    public static let forward = "chevron.right"
    public static let up = "arrow.up"
    public static let down = "arrow.down"
    /// Remove an item from a list (scene editing).
    public static let remove = "minus.circle"
    public static let warning = "exclamationmark.triangle.fill"
    public static let restart = "arrow.counterclockwise.circle"
    /// A pinned command (quick launch).
    public static let pin = "pin.fill"
    /// The row-end "…" menu: a focusable alternative to the context menu (spec §8.3).
    public static let more = "ellipsis"
    /// Runbook: the sidebar "Runbook" row and the view title.
    public static let commandBook = "text.book.closed"
    /// Sidebar collapse / expand.
    public static let sidebar = "sidebar.left"
    public static let add = "plus"
    /// Run a command / launch a target group.
    public static let play = "play.fill"
    /// Already running: jump to the window it is in rather than starting another copy (spec §7.1). The icon must be distinguishable from "Run".
    public static let switchTo = "arrow.forward.circle"
    /// Needs completing: clicking goes to edit, not to run.
    public static let complete = "pencil"
    /// Group.
    public static let project = "square.stack.3d.up"
    /// The Runbook's system group "Auto Backup".
    public static let autoBackup = "clock.arrow.circlepath"
    public static let dockerBox = "shippingbox"
    public static let paneGrid = "squareshape.split.2x2"
    /// The stack on the drag preview card — what is dragged is a whole session, which may be more than one block.
    public static let dragStack = "square.stack"
}

/// An SF Symbol + the square hit area `--icon-hit` the design spec prescribes.
public struct IMuxSymbol: View {
    let name: String
    var size: CGFloat = IMuxMetric.iconSize
    var color: Color = IMuxColor.fg2

    public init(_ name: String, size: CGFloat = IMuxMetric.iconSize,
                color: Color = IMuxColor.fg2) {
        self.name = name
        self.size = size
        self.color = color
    }

    public var body: some View {
        Image(systemName: name)
            .font(.system(size: size))
            .foregroundStyle(color)
            .frame(width: IMuxMetric.iconHit, height: IMuxMetric.iconHit)
    }
}

/// Icon button. Hit area, hover fill and accessibility label all given at once.
///
/// `accessibilityLabel` is required rather than optional: these buttons are all icon-only with no visible text,
/// and under VoiceOver without a label all that remains is the word "button".
public struct IMuxIconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = IMuxMetric.iconSize
    var color: Color = IMuxColor.fg2
    let action: () -> Void

    @State private var hovering = false

    public init(_ symbol: String, label: String, size: CGFloat = IMuxMetric.iconSize,
                color: Color = IMuxColor.fg2, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.size = size
        self.color = color
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            IMuxSymbol(symbol, size: size, color: hovering ? IMuxColor.fg : color)
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                    .fill(hovering ? IMuxColor.sel : .clear))
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .help(label)
        .accessibilityLabel(label)
    }
}

// MARK: - Activity badge (shape-coded, must not be replaced with a symbol)

/// The activity badge slot shared by tabs and sidebar rows.
///
/// The three states have **different shapes**, with color only reinforcing:
/// - output: a 5pt solid small dot (`--fg2`), preceded by a number when there are several sessions
/// - bell: a 7pt solid dot (`--accent`) — one size larger than output
/// - silent: a 7pt **hollow** ring (1pt `--fg3` stroke)
public struct ActivityBadge: View {
    public enum Kind: Equatable, Sendable { case output, bell, silent }

    let kind: Kind
    /// When >1, show the number before the dot (design spec: shown only when more than one session in the group has output).
    var count: Int = 1

    public init(_ kind: Kind, count: Int = 1) {
        self.kind = kind
        self.count = count
    }

    public var body: some View {
        HStack(spacing: 3) {
            if count > 1 {
                Text(verbatim: "\(count)")
                    .font(IMuxMetric.mono(IMuxMetric.fontMicro))
                    .monospacedDigit()
                    .foregroundStyle(IMuxColor.fg3)
            }
            shape
        }
        .frame(height: 12)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder
    private var shape: some View {
        switch kind {
        case .output:
            Circle().fill(IMuxColor.fg2).frame(width: 5, height: 5)
        case .bell:
            Circle().fill(IMuxColor.accent).frame(width: 7, height: 7)
        case .silent:
            Circle().strokeBorder(IMuxColor.fg3, lineWidth: 1).frame(width: 7, height: 7)
        }
    }

    private var accessibilityText: String {
        switch kind {
        case .output: count > 1 ? L10n.tr("\(count) sessions have new output", comment: "Activity badge") : L10n.tr("New output", comment: "Activity badge")
        case .bell: L10n.tr("Bell", comment: "Activity badge")
        case .silent: L10n.tr("Silent", comment: "Activity badge")
        }
    }
}

// MARK: - Certainty ring (shape-coded, must not be replaced with a symbol)

/// The certainty marker of the port panel and the ownership chip.
///
/// The design spec's core claim: **solid border + icon = verified; dashed border + `?` = unknown;
/// solid + `/` = checked but empty**. Still readable in grayscale screenshots and for color-blind users — which is exactly why the dashes cannot be dropped.
public struct CertaintyRing: View {
    public enum Kind: Equatable, Sendable {
        /// Verified: a specific glyph goes inside the ring (`⊞` pane / `▤` docker)
        case confirmed(String)
        /// Checked, and there really is none — a neutral conclusion, solid ring + `/`
        case empty
        /// Could not be checked / ownership unknown — dashed ring + `?`
        case unknown
    }

    let kind: Kind
    var diameter: CGFloat = 14

    public init(_ kind: Kind, diameter: CGFloat = 14) {
        self.kind = kind
        self.diameter = diameter
    }

    public var body: some View {
        ZStack {
            switch kind {
            case .unknown:
                Circle().strokeBorder(IMuxColor.warn,
                                      style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            case .confirmed, .empty:
                Circle().strokeBorder(IMuxColor.fg3, lineWidth: 1)
            }
            Text(glyph)
                .font(IMuxMetric.mono(diameter * 0.64, .bold))
                .foregroundStyle(tint)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityLabel(accessibilityText)
    }

    private var glyph: String {
        switch kind {
        case .confirmed(let g): g
        case .empty: "/"
        case .unknown: "?"
        }
    }

    private var tint: Color {
        switch kind {
        case .confirmed: IMuxColor.fg2
        case .empty: IMuxColor.fg
        case .unknown: IMuxColor.warn
        }
    }

    private var accessibilityText: String {
        switch kind {
        case .confirmed: L10n.tr("Confirmed", comment: "Probe result ring")
        case .empty: L10n.tr("Checked, nothing found", comment: "Probe result ring")
        case .unknown: L10n.tr("Unknown; the check failed", comment: "Probe result ring")
        }
    }
}

/// Triangle warning. Shared by banners, the timestamp bar and confirmation dialogs.
public struct WarningTriangle: View {
    var size: CGFloat = 11
    var color: Color = IMuxColor.warn

    public init(size: CGFloat = 11, color: Color = IMuxColor.warn) {
        self.size = size
        self.color = color
    }

    public var body: some View {
        Image(systemName: IMuxIcon.warning)
            .font(.system(size: size))
            .foregroundStyle(color)
            .accessibilityLabel(L10n.tr("Warning", comment: "Accessibility"))
    }
}
