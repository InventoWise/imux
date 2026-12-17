import AppKit
import Testing
@testable import IMuxUI

/// Criteria for the terminal color-follow switch.
///
/// What is pinned is "**nothing is given** when it is off" and "the two design-mockup values are given when it is on". The step that actually feeds colors into
/// SwiftTerm (`IMuxTerminalView.applyPalette`) has no automated coverage: it needs a live
/// `NSViewRepresentable` view tree.
@MainActor
struct TerminalPaletteTests {
    private func rgb(_ c: NSColor) -> (Int, Int, Int) {
        let s = c.usingColorSpace(.sRGB)!
        return (Int((s.redComponent * 255).rounded()),
                Int((s.greenComponent * 255).rounded()),
                Int((s.blueComponent * 255).rounded()))
    }

    @Test("No colors are given when the switch is off: the terminal keeps SwiftTerm's own palette")
    func offMeansNoOverride() {
        #expect(TerminalPalette.colors(followsAppTheme: false,
                                       appearance: NSAppearance(named: .darkAqua)!) == nil)
        #expect(TerminalPalette.colors(followsAppTheme: false,
                                       appearance: NSAppearance(named: .aqua)!) == nil)
    }

    /// In dark it is `--bg-block #131315` / `--term-fg #D9D9DC`,
    /// in light `#FFFFFF` / `#26262A`: the design mockup, value for value.
    ///
    /// **Must be resolved per appearance on the spot**: a dynamic `NSColor` is flattened once handed to SwiftTerm,
    /// and resolving against the wrong appearance means feeding the wrong colors permanently.
    @Test("When the switch is on, the two design-mockup values are resolved per appearance")
    func onResolvesPerAppearance() throws {
        let dark = try #require(TerminalPalette.colors(
            followsAppTheme: true, appearance: NSAppearance(named: .darkAqua)!))
        #expect(rgb(dark.bg) == (0x13, 0x13, 0x15))
        #expect(rgb(dark.fg) == (0xD9, 0xD9, 0xDC))

        let light = try #require(TerminalPalette.colors(
            followsAppTheme: true, appearance: NSAppearance(named: .aqua)!))
        #expect(rgb(light.bg) == (0xFF, 0xFF, 0xFF))
        #expect(rgb(light.fg) == (0x26, 0x26, 0x2A))
    }

    @Test("The cursor uses the accent color and text inside the block uses the terminal background (SwiftTerm's default system light blue is hard to read on white)")
    func caretUsesAccent() throws {
        let light = try #require(TerminalPalette.caret(appearance: NSAppearance(named: .aqua)!))
        #expect(rgb(light.color) == (0x0A, 0x6C, 0xFF))
        #expect(rgb(light.text) == (0xFF, 0xFF, 0xFF))
        let dark = try #require(TerminalPalette.caret(appearance: NSAppearance(named: .darkAqua)!))
        #expect(rgb(dark.color) == (0x3F, 0x9B, 0xFF))
    }

    @Test("The selection uses the system text-selection color (blue-ish, not SwiftTerm's default teal), and the text uses the terminal foreground color")
    func selectionUsesSystemHighlight() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: name)!
            let selection = try #require(TerminalPalette.selection(appearance: appearance))
            var expected: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                expected = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB)
            }
            #expect(rgb(selection.background) == rgb(try #require(expected)))
            #expect(rgb(selection.background) != (0, 166, 178))
            let colors = try #require(TerminalPalette.colors(followsAppTheme: true, appearance: appearance))
            #expect(rgb(selection.foreground) == rgb(colors.fg))
        }
    }

    @Test("Follows the app theme by default (owner request, 2026-10-16); only an explicit false turns it off")
    func defaultsToOn() {
        UserDefaults.standard.removeObject(forKey: TerminalPalette.defaultsKey)
        #expect(TerminalPalette.followsAppTheme)
        UserDefaults.standard.set(false, forKey: TerminalPalette.defaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: TerminalPalette.defaultsKey) }
        #expect(!TerminalPalette.followsAppTheme)
    }
}
