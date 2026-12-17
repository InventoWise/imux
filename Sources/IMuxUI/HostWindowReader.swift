import AppKit
import SwiftUI

/// Reports the `NSWindow` hosting this view tree.
///
/// **Do not look up `NSApp.keyWindow` / `mainWindow` on the spot**: when `onAppear` fires the window most likely has not yet
/// become key (`contentView` is set before `makeKeyAndOrderFront`), and looking it up on the spot would get
/// `nil` or someone else's window, and this kind of timing that "depends on who happens to be it right now" has already burned this repo several times
/// (the port panel's `mainWindow`). `viewDidMoveToWindow` is
/// a definite moment AppKit itself provides: it reports only once in the tree, and what it reports is necessarily its own window.
struct HostWindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView { WindowReportingView(onWindow: onWindow) }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowReportingView: NSView {
        private let onWindow: (NSWindow?) -> Void

        init(onWindow: @escaping (NSWindow?) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not constructed from a nib") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindow(window)
        }
    }
}
