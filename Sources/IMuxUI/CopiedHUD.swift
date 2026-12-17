import AppKit

/// The "Copied" little bubble (AppKit version): appears at the mouse when copying on select in the terminal, and fades out after 1.2 seconds (owner decision, 2026-10-16).
/// It looks the same as the SwiftUI bubble in the port view; the terminal is an AppKit view, so adding a subview directly is the easiest, bypassing SwiftUI state.
@MainActor
enum CopiedHUD {
    static let duration: TimeInterval = 1.2

    /// `point` is the mouse position in `view`'s own coordinate system; the bubble's bottom edge is 6pt above it.
    static func show(in view: NSView, at point: NSPoint) {
        view.subviews.filter { $0.identifier == identifier }.forEach { $0.removeFromSuperview() }
        let label = NSTextField(labelWithString: L10n.tr("Copied", comment: "Copy bubble"))
        label.font = .systemFont(ofSize: IMuxMetric.fontSmall, weight: .medium)
        label.textColor = NSColor(IMuxColor.fg)
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 16, height: label.frame.height + 6)
        let bubble = NSView()
        bubble.identifier = identifier
        bubble.wantsLayer = true
        bubble.layer?.backgroundColor = NSColor(IMuxColor.menuBg).cgColor
        bubble.layer?.borderColor = NSColor(IMuxColor.menuBorder).cgColor
        bubble.layer?.borderWidth = 1
        bubble.layer?.cornerRadius = size.height / 2
        let up: CGFloat = view.isFlipped ? -1 : 1
        var origin = NSPoint(x: point.x - size.width / 2, y: point.y + up * 6 + (view.isFlipped ? -size.height : 0))
        origin.x = min(max(4, origin.x), max(4, view.bounds.width - size.width - 4))
        bubble.frame = NSRect(origin: origin, size: size)
        label.frame = NSRect(x: 8, y: 3, width: label.frame.width, height: label.frame.height)
        bubble.addSubview(label)
        bubble.setAccessibilityLabel(L10n.tr("Copied", comment: "Copy bubble"))
        view.addSubview(bubble)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; bubble.animator().alphaValue = 0 },
                                                completionHandler: { bubble.removeFromSuperview() })
        }
    }

    private static let identifier = NSUserInterfaceItemIdentifier("imux.copiedHUD")
}
