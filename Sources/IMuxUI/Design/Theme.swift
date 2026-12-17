import AppKit
import SwiftUI

/// The design spec's color tokens (`docs/design_handoff_mux_groups_window/README.md` § design tokens).
///
/// **Why `NSColor(name:dynamicProvider:)` rather than reading `@Environment(\.colorScheme)`:**
/// half of this token set is for AppKit — the self-drawn title bar's background, `NSWindow.backgroundColor`,
/// and SwiftTerm's `TerminalView` palette. Environment values can be read only inside the SwiftUI view tree, and the AppKit half
/// would need a parallel mapping maintained, and two copies drift sooner or later. A dynamic `NSColor` is understood by both sides, and when the system switches appearance
/// it follows by itself, with no one needing to listen to notifications.
///
/// Values are copied 1:1 from the design spec, **with no "while I'm here tweaks"**: the spec says high fidelity, replicate value by value.
/// The only known deviation is recorded on `IMuxColor.fg3`, see the comment there.
public enum IMuxColor {

    // MARK: - Backgrounds

    public static let bgChrome = dyn(dark: hex(0x17171A), light: hex(0xE6E5EB))
    public static let bgSide = dyn(dark: hex(0x212125), light: hex(0xF1F0F4))
    public static let bgTerm = dyn(dark: hex(0x1B1B1E), light: hex(0xFFFFFF))
    public static let nsBgBlock = nsDyn(dark: hex(0x131315), light: hex(0xFFFFFF))
    public static let bgBlock = Color(nsColor: nsBgBlock)
    public static let bgBar = dyn(dark: hex(0x212124), light: hex(0xEFEEF2))

    // MARK: - Three levels of foreground

    public static let fg = dyn(dark: white(1, 0.93), light: hex(0x1D1D1F))
    public static let fg2 = dyn(dark: white(1, 0.56), light: black(0.55))
    /// The third-level foreground. **Known low contrast**: in light about #9C9BA0 on #F1F0F4 ≈ 2.4:1, below WCAG AA's
    /// 4.5:1. Implemented per the design spec rather than brightening it on our own, because it carries only metadata (timestamps, counts,
    /// paths), and the spec's hard constraint is "state is always expressed with both shape and color" — color in this design
    /// is never the sole channel of information. Changing it for real is a design decision, not an implementation detail, and is listed separately in the handoff notes.
    public static let fg3 = dyn(dark: white(1, 0.36), light: black(0.36))

    // MARK: - Lines and selection

    public static let sep = dyn(dark: white(1, 0.10), light: black(0.11))
    public static let sel = dyn(dark: white(1, 0.09), light: black(0.075))

    // MARK: - Hover

    public static let tabHover = dyn(dark: white(1, 0.06), light: black(0.05))

    // MARK: - Terminal block

    public static let blockBorder = dyn(dark: white(1, 0.13), light: black(0.14))
    public static let head = dyn(dark: white(1, 0.045), light: black(0.03))
    public static let headOn = dyn(dark: rgb(63, 155, 255, 0.14), light: rgb(10, 108, 255, 0.07))
    public static let subOn = dyn(dark: white(1, 0.06), light: black(0.045))
    public static let subOff = dyn(dark: white(1, 0.03), light: black(0.025))

    /// The terminal body's foreground / background. **Also gives the `NSColor` versions and has `Color` derived from them** —
    /// a single source: `TerminalPalette` must hand them to SwiftTerm (which takes only `NSColor`),
    /// and writing one copy each would drift sooner or later.
    public static let nsTermFg = nsDyn(dark: hex(0xD9D9DC), light: hex(0x26262A))
    public static let termFg = Color(nsColor: nsTermFg)
    /// Command band: the full-width faint background of the prompt row (spec 2026-10-16-imux-command-bands-design.md §1). Laid over the text,
    /// so it can only be this faint; a failed one swaps to faint red. The original values 3.5% / 5% were barely visible on a white background (owner feedback, 2026-10-16), so deepened.
    public static let cmdBand = dyn(dark: white(1, 0.08), light: black(0.06))
    public static let cmdBandFailed = dyn(dark: rgb(255, 105, 97, 0.08), light: rgb(214, 56, 43, 0.05))
    /// Terminal search matches: solid yellow fill + dark text (the text is redrawn by `TerminalSearchOverlay`), the current one an orange fill. The same set for both modes
    /// (as in a browser's find): in dark mode the yellow fill is itself the brightest block, so no separate tuning.
    public static let searchHit = dyn(dark: hex(0xFFD60A), light: hex(0xFFE14D))
    public static let searchCurrent = dyn(dark: hex(0xFF9F0A), light: hex(0xFF9500))
    public static let searchHitBorder = dyn(dark: rgb(0, 0, 0, 0.25), light: rgb(160, 110, 0, 0.45))
    /// The full-width faint red background of error lines in the terminal (`ErrorLineHighlight`). Laid over the text; one step deeper than the command band's failure faint red so it reads as "a line".
    public static let errorLine = dyn(dark: rgb(255, 105, 97, 0.16), light: rgb(214, 56, 43, 0.10))
    public static let searchHitText = Color(nsColor: NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))

    // MARK: - Semantic colors

    public static let nsAccent = nsDyn(dark: hex(0x3F9BFF), light: hex(0x0A6CFF))
    public static let accent = Color(nsColor: nsAccent)
    public static let bell = dyn(dark: hex(0xE9A13B), light: hex(0xC7791A))
    public static let danger = dyn(dark: hex(0xFF6961), light: hex(0xD6382B))
    public static let warn = dyn(dark: hex(0xE9A13B), light: hex(0xC7791A))
    /// The "running" green dot (command book, spec §8.5). Used only as an accent, and always paired with the text "Running" beside it — state is not conveyed by color alone.
    public static let running = dyn(dark: hex(0x30D158), light: hex(0x248A3D))

    public static let accentBg = dyn(dark: rgb(63, 155, 255, 0.13), light: rgb(10, 108, 255, 0.07))
    public static let accentBorder = dyn(dark: rgb(63, 155, 255, 0.40), light: rgb(10, 108, 255, 0.32))
    public static let warnBg = dyn(dark: rgb(233, 161, 59, 0.13), light: rgb(199, 121, 26, 0.10))
    public static let warnBorder = dyn(dark: rgb(233, 161, 59, 0.42), light: rgb(199, 121, 26, 0.38))
    public static let dangerBg = dyn(dark: rgb(255, 105, 97, 0.11), light: rgb(214, 56, 43, 0.06))
    public static let dangerBorder = dyn(dark: rgb(255, 105, 97, 0.42), light: rgb(214, 56, 43, 0.34))
    public static let dangerFill = dyn(dark: hex(0xC7362C), light: hex(0xC42B1F))

    // MARK: - Overlays and panels

    public static let menuBg = dyn(dark: rgb(58, 58, 63, 0.97), light: rgb(246, 246, 248, 0.97))
    public static let menuBorder = dyn(dark: white(1, 0.14), light: black(0.13))
    public static let panel = dyn(dark: rgb(46, 46, 51, 0.97), light: rgb(250, 250, 252, 0.97))
    public static let sheet = dyn(dark: hex(0x323238), light: hex(0xECEBEF))
    /// The scrim. In light it is deliberately much lighter than in dark (.13 vs .42) — pressing too hard on a white background looks broken.
    public static let dim = dyn(dark: black(0.42), light: black(0.13))

    // MARK: - Control surfaces

    public static let field = dyn(dark: white(1, 0.05), light: black(0.035))
    public static let footer = dyn(dark: white(1, 0.03), light: black(0.025))
    public static let btn = dyn(dark: white(1, 0.10), light: hex(0xFDFDFE))
    public static let iconTile = dyn(dark: white(1, 0.07), light: hex(0xE3E2E8))
    public static let focusRing = dyn(dark: rgb(63, 155, 255, 0.35), light: rgb(10, 108, 255, 0.28))
    /// The highlight fill of a search-hit fragment.
    public static let highlight = dyn(dark: rgb(63, 155, 255, 0.30), light: rgb(10, 108, 255, 0.17))

    // MARK: - Sidebar cards

    public static let cardOn = dyn(dark: rgb(63, 155, 255, 0.07), light: rgb(10, 108, 255, 0.05))
    public static let cardOnBorder = dyn(dark: rgb(63, 155, 255, 0.28), light: rgb(10, 108, 255, 0.22))
    public static let cardOnHead = dyn(dark: rgb(63, 155, 255, 0.12), light: rgb(10, 108, 255, 0.08))

    // MARK: - Traffic lights (same color in both themes, macOS system values)

    public static let trafficClose = Color(nsColor: hex(0xFF5F57))
    public static let trafficMin = Color(nsColor: hex(0xFEBC2E))
    public static let trafficZoom = Color(nsColor: hex(0x28C840))

    // MARK: - Construction

    /// Composes the two appearances into one token. When the system switches theme AppKit re-resolves by itself, with no need to listen to notifications.
    private static func dyn(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: nsDyn(dark: dark, light: light))
    }

    /// The same token the AppKit side needs (self-drawn title bar, `NSWindow.backgroundColor`).
    public static func nsDyn(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    private static func hex(_ value: UInt32, _ alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: Double((value >> 16) & 0xFF) / 255,
                green: Double((value >> 8) & 0xFF) / 255,
                blue: Double(value & 0xFF) / 255,
                alpha: alpha)
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double, _ alpha: Double) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: alpha)
    }

    private static func white(_ w: Double, _ alpha: Double) -> NSColor {
        NSColor(srgbRed: w, green: w, blue: w, alpha: alpha)
    }

    private static func black(_ alpha: Double) -> NSColor {
        NSColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha)
    }
}
