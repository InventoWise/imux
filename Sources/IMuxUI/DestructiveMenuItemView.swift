import AppKit

/// A dangerous item in a native menu ("Kill Session…"): red text, red icon, and a light red fill on hover (owner decision, 2026-10-28, following the Claude desktop app's Delete).
///
/// `NSMenu` has no per-item interface to change the highlight color or mark "dangerous", so this item can only be swapped for a self-drawn view (`NSMenuItem.view`).
/// Size and position follow measurements of macOS 26 native items (a screenshot measured after the menu popped up): row height 24pt, icon left edge 17pt from the menu's left edge,
/// text left edge 35pt, and the text is the menu font (13pt). Mixed with native items, the icons and text line up.
///
/// A self-drawn view does not respond to clicks by itself: on mouse-up the view dismisses the menu and then fires the action; keyboard ↩ is still
/// fired by `NSMenu` as usual on the menu item's own `action`, so `BlockMenuItem.nsMenu` still attaches a target / action to this item.
final class DestructiveMenuItemView: NSView {
    static let rowHeight: CGFloat = 24
    static let iconBox = NSRect(x: 15, y: 4, width: 16, height: 16)
    static let textX: CGFloat = 35
    static let trailingPadding: CGFloat = 20
    /// The hover fill: a rounded block inset 5pt on each side (the macOS 26 native highlight likewise does not touch the edges).
    static let highlightInset: CGFloat = 5
    static let highlightRadius: CGFloat = 6

    private let title: String
    private let icon: NSImage?

    init(title: String, icon: String?) {
        self.title = title
        self.icon = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?
            // A native menu item draws the SF Symbol in the small menu font size (13pt `.small`; xmark.circle measured 11pt wide).
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular, scale: .small)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.systemRed])))
        let width = Self.textX + (title as NSString).size(withAttributes: [.font: Self.font]).width + Self.trailingPadding
        super.init(frame: NSRect(x: 0, y: 0, width: ceil(width), height: Self.rowHeight))
        autoresizingMask = [.width]
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static var font: NSFont { NSFont.menuFont(ofSize: 0) }

    override func draw(_ dirtyRect: NSRect) {
        if enclosingMenuItem?.isHighlighted == true {
            NSColor.systemRed.withAlphaComponent(0.2).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: Self.highlightInset, dy: 0),
                         xRadius: Self.highlightRadius, yRadius: Self.highlightRadius).fill()
        }
        if let icon {
            let box = Self.iconBox
            let size = icon.size
            icon.draw(in: NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                                 width: size.width, height: size.height))
        }
        let text = NSAttributedString(string: title, attributes: [.font: Self.font, .foregroundColor: NSColor.systemRed])
        let height = text.size().height
        text.draw(at: NSPoint(x: Self.textX, y: (bounds.height - height) / 2))
    }

    override func mouseUp(with event: NSEvent) { activate() }

    override func accessibilityPerformPress() -> Bool {
        activate()
        return true
    }

    private func activate() {
        guard let item = enclosingMenuItem, let menu = item.menu else { return }
        menu.cancelTracking()
        menu.performActionForItem(at: menu.index(of: item))
    }
}
