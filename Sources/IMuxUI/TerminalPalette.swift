import AppKit
import Foundation

/// Whether the terminal body follows the app theme.
///
/// **Follows by default** (since 2026-10-16, the owner asked for the terminal background to match the system's light / dark theme). It used to default to not following, on the grounds that
/// terminal colors belong to the user; the cost is that under the light theme the block is a black patch, which clashes more clearly with the full-column layout after the cards were removed.
///
/// Those who do not want to follow can turn it off:
/// ```
/// defaults write com.inventowise.imux TerminalFollowsAppTheme -bool false
/// ```
///
/// **Only the two default foreground / background colors are changed, the 16 ANSI colors are untouched.** Those 16 colors are matched to a dark background,
/// and bright yellow and bright cyan look washed out on white; a separate light ANSI palette is a later matter.
public enum TerminalPalette {
    public static let defaultsKey = "TerminalFollowsAppTheme"

    public static var followsAppTheme: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// What colors to feed SwiftTerm.
    ///
    /// - Returns: `nil` = no theming, keep SwiftTerm's own palette.
    ///
    /// **Must resolve to solid colors on the spot by the given appearance**: the setter of `TerminalView.nativeBackgroundColor`
    /// immediately calls `getTerminalColor()` to flatten the color into RGB and store it, and a dynamic `NSColor`
    /// handed to it will **not** follow the system appearance afterwards. So when the appearance switches the caller must feed it again
    /// (see `IMuxTerminalView.updateNSView`); this gives "the solid colors under this appearance right now".
    public static func colors(followsAppTheme: Bool,
                              appearance: NSAppearance) -> (fg: NSColor, bg: NSColor)? {
        guard followsAppTheme else { return nil }
        var resolved: (NSColor, NSColor)?
        appearance.performAsCurrentDrawingAppearance {
            guard let fg = IMuxColor.nsTermFg.usingColorSpace(.sRGB),
                  let bg = IMuxColor.nsBgBlock.usingColorSpace(.sRGB) else { return }
            resolved = (fg, bg)
        }
        return resolved
    }

    /// The color of the cursor (block) and of the character inside the block, resolved to solid colors by the given appearance.
    ///
    /// SwiftTerm defaults to `NSColor.selectedControlColor`, which under the light appearance is a very pale light blue, and the cursor is almost invisible on white
    /// (user feedback, 2026-10-16). Switched to the accent color, with the character in the block inverted to the terminal background. Independent of whether the terminal follows the theme:
    /// under SwiftTerm's own palette the default cursor is equally pale.
    public static func caret(appearance: NSAppearance) -> (color: NSColor, text: NSColor)? {
        var resolved: (NSColor, NSColor)?
        appearance.performAsCurrentDrawingAppearance {
            guard let color = IMuxColor.nsAccent.usingColorSpace(.sRGB),
                  let text = IMuxColor.nsBgBlock.usingColorSpace(.sRGB) else { return }
            resolved = (color, text)
        }
        return resolved
    }

    /// The background and text color of the selection, resolved to solid colors by the given appearance.
    ///
    /// SwiftTerm's default background is hard-coded teal (RGB 0,166,178) with black text, inconsistent with the selection color elsewhere in the system
    /// (user feedback, 2026-10-16: wants a blue tone). Switched to the system text selection color (following "System Settings -> Appearance -> Highlight color",
    /// default light blue), with text in the terminal body color -- black text on dark blue is hard to read under the dark appearance.
    public static func selection(appearance: NSAppearance) -> (background: NSColor, foreground: NSColor)? {
        var resolved: (NSColor, NSColor)?
        appearance.performAsCurrentDrawingAppearance {
            guard let background = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB),
                  let foreground = IMuxColor.nsTermFg.usingColorSpace(.sRGB) else { return }
            resolved = (background, foreground)
        }
        return resolved
    }
}
