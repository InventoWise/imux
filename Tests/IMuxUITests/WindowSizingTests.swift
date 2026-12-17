import Foundation
import Testing
@testable import IMuxUI

/// Window size at startup: **prefer the size from the last close, and only when there is none stretch it by block count**.
///
/// Only the second level is tested here: pure geometry. The first level (restoring via `setFrameUsingName`) is AppKit behavior,
/// and testing it would be testing AppKit.
///
/// The key design point: chrome (sidebar + title bar + status bar + grid inset, plus the right sidebar when open)
/// is **measured** and passed in, not hard-computed as `sidebarWidth + 16`. When the layout changes, a hard-computed one would
/// silently go off with no test turning red: that is exactly why it is made a parameter.
struct WindowSizingTests {
    /// With the baseline window 1112x700, a single block alone gets a block grid of 856x621.
    /// So chrome = 256x79.
    private let chrome = CGSize(width: 256, height: 79)

    @Test("With one block it is the baseline window: today's behavior is unchanged")
    func singleBlockKeepsBaseSize() {
        let size = WindowSizing.desiredContentSize(columns: 1, rows: 1, chrome: chrome)
        #expect(size == WindowSizing.baseContentSize)
    }

    // ── Placement on screen ──────────────────────────────────────────────
    private let visible = CGRect(x: 0, y: 0, width: 2560, height: 1400)

    @Test("If it fits, use it as given and the top-left corner stays put")
    func fitsKeepsTopLeft() {
        let current = CGRect(x: 100, y: 500, width: 1112, height: 700)   // top edge y=1200
        let placed = WindowSizing.place(frameSize: CGSize(width: 1964, height: 700),
                                        anchoredAt: current, in: visible)
        #expect(placed.width == 1964)
        #expect(placed.origin.x == 100)
        #expect(placed.maxY == current.maxY)   // top edge pinned, grows downward/rightward
    }

    @Test("If it sticks out past the right edge of the screen, shift the whole thing left without shrinking it")
    func shiftsLeftInsteadOfShrinking() {
        let current = CGRect(x: 2000, y: 500, width: 1112, height: 700)
        let placed = WindowSizing.place(frameSize: CGSize(width: 1964, height: 700),
                                        anchoredAt: current, in: visible)
        #expect(placed.width == 1964)          // not shrunk
        #expect(placed.maxX == visible.maxX)   // flush with the right edge
    }

    @Test("Only when wider than the screen is it clamped to the screen width: compression is the last step, not the default")
    func clampsOnlyWhenWiderThanScreen() {
        let current = CGRect(x: 0, y: 500, width: 1112, height: 700)
        let placed = WindowSizing.place(frameSize: CGSize(width: 2816, height: 700),
                                        anchoredAt: current, in: visible)
        #expect(placed.width == visible.width)
        #expect(placed.origin.x == visible.minX)
    }

    @Test("Height likewise: grow first, clamp only if it exceeds the screen")
    func heightGrowsThenClamps() {
        let current = CGRect(x: 0, y: 700, width: 1112, height: 700)   // top edge flush with the top of the screen
        let grown = WindowSizing.place(frameSize: CGSize(width: 1112, height: 1329),
                                       anchoredAt: current, in: visible)
        #expect(grown.height == 1329)
        #expect(grown.maxY == current.maxY)

        let clamped = WindowSizing.place(frameSize: CGSize(width: 1112, height: 4000),
                                         anchoredAt: current, in: visible)
        #expect(clamped.height == visible.height)
        #expect(clamped.maxY == visible.maxY)
    }
}
