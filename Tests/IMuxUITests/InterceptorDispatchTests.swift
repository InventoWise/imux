import AppKit
import SwiftTerm
import SwiftUI
import Testing
@testable import IMuxUI

/// Whether the interceptor fires under **real event dispatch**.
///
/// Existing tests only called the pure function `specialKey(for:)`; the full chain of monitor + first responder
/// decision + SwiftUI host was never tested — and what the T7 acceptance exposed was exactly
/// this kind of gap, "behavior in the real app does not match the unit tests". Events are injected with `NSApp.sendEvent`,
/// the same path the local monitor observes.
@Suite("interceptor under real dispatch", .serialized)
@MainActor
struct InterceptorDispatchTests {
    private func findTerminalView(in root: NSView) -> TerminalView? {
        if let terminal = root as? TerminalView { return terminal }
        for sub in root.subviews {
            if let found = findTerminalView(in: sub) { return found }
        }
        return nil
    }

    private func shiftEnterEvent(windowNumber: Int) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36)!
    }

    @Test("under the production wiring Shift+Enter goes through the interceptor, not byte by byte")
    func shiftEnterGoesThroughInterceptorUnderProductionWiring() throws {
        let controller = PaneController()
        let log = PaneControllerTests.CommandLog()
        controller.sendCommand = { log.commands.append($0) }
        controller.adopt(paneID: "%0")

        // Same host structure as main.swift: NSHostingView wrapping IMuxTerminalView.
        let hosting = NSHostingView(rootView: IMuxTerminalView(controller: controller))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false     // otherwise the release in close() stacks with ARC into a double release
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        let terminal = try #require(findTerminalView(in: hosting),
                                    "no TerminalView can be found in the host — makeNSView did not run")
        window.makeFirstResponder(terminal)
        #expect(window.firstResponder === terminal, "the terminal should become the first responder after clicking it")

        NSApp.sendEvent(shiftEnterEvent(windowNumber: window.windowNumber))

        #expect(log.commands.contains("send-keys -H -t %0 1b 0d"),
                "the interceptor did not fire or the payload is wrong, got \(log.commands)")
        window.close()
    }

    /// Control group: when the view is not the first responder the monitor must let it through —
    /// when another window / control is using the keyboard, we must not grab keystrokes.
    @Test("does not intercept when the view is not the first responder")
    func doesNotInterceptWhenViewIsNotFirstResponder() throws {
        let controller = PaneController()
        let log = PaneControllerTests.CommandLog()
        controller.sendCommand = { log.commands.append($0) }
        controller.adopt(paneID: "%0")

        let hosting = NSHostingView(rootView: IMuxTerminalView(controller: controller))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false     // otherwise the release in close() stacks with ARC into a double release
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        _ = try #require(findTerminalView(in: hosting))
        window.makeFirstResponder(nil)          // focus is elsewhere

        NSApp.sendEvent(shiftEnterEvent(windowNumber: window.windowNumber))

        #expect(!log.commands.contains { $0.hasSuffix("1b 0d") },
                "should not intercept when focus is not in the terminal, got \(log.commands)")
        window.close()
    }
}
