import Testing
@testable import IMuxUI
@testable import TmuxCore

/// `IMuxSession.isRenderEvent` is the subscription filter of the event task in `connect`, and is kept in sync with the switch there
/// only by hand (the filter moved into the dispatcher in 30fccdc). Letting one kind fewer through = that branch never receives the
/// message and silently fails; letting more through = command reply lines occupy the MainActor line by line again.
@Suite("IMuxSession render event filter")
struct IMuxSessionRenderEventTests {
    /// One sample per kind of message.
    static let everyKind: [ControlMessage] = [
        .begin(command: 1, timestamp: 0, flags: 0),
        .end(command: 1, timestamp: 0, flags: 0),
        .error(command: 1, timestamp: 0, flags: 0),
        .output(pane: "%0", bytes: [0x41]),
        .extendedOutput(pane: "%0", age: 0, bytes: [0x41]),
        .pause(pane: "%0"),
        .continued(pane: "%0"),
        .sessionChanged(session: "$0", name: "a"),
        .sessionRenamed(session: "$0", name: "a"),
        .sessionsChanged,
        .sessionWindowChanged(session: "$0", window: "@0"),
        .windowAdd(window: "@0"),
        .windowClose(window: "@0"),
        .unlinkedWindowClose(window: "@0"),
        .windowRenamed(window: "@0", name: "a"),
        .windowPaneChanged(window: "@0", pane: "%0"),
        .layoutChange(window: "@0", layout: "x", visibleLayout: "x", flags: "*Z"),
        .subscriptionChanged(name: "imux-panes"),
        .exit(reason: nil),
        .data("line"),
        .unknown("%whatever"),
    ]

    /// Names correspond one to one with the cases. No default: adding a new case to `ControlMessage` fails to compile,
    /// forcing whoever changes it to come back and decide whether the event task needs it.
    static func kind(_ message: ControlMessage) -> String {
        switch message {
        case .begin: "begin"
        case .end: "end"
        case .error: "error"
        case .output: "output"
        case .extendedOutput: "extendedOutput"
        case .pause: "pause"
        case .continued: "continued"
        case .sessionChanged: "sessionChanged"
        case .sessionRenamed: "sessionRenamed"
        case .sessionsChanged: "sessionsChanged"
        case .sessionWindowChanged: "sessionWindowChanged"
        case .windowAdd: "windowAdd"
        case .windowClose: "windowClose"
        case .unlinkedWindowClose: "unlinkedWindowClose"
        case .windowRenamed: "windowRenamed"
        case .windowPaneChanged: "windowPaneChanged"
        case .layoutChange: "layoutChange"
        case .subscriptionChanged: "subscriptionChanged"
        case .exit: "exit"
        case .data: "data"
        case .unknown: "unknown"
        }
    }

    @Test("lets through exactly the four the event task's switch handles: output / extendedOutput / layoutChange / exit")
    func acceptsExactlyTheEventTaskKinds() throws {
        // Premise: the samples cover every kind of ControlMessage. 21 = the number of `ControlMessage` cases;
        // together with the exhaustive switch of `kind(_:)`, a missing sample goes red here — for a missing one nobody checks whether it is let through.
        try #require(Set(Self.everyKind.map(Self.kind)).count == 21)
        let accepted = Set(Self.everyKind.filter(IMuxSession.isRenderEvent).map(Self.kind))
        #expect(accepted == ["output", "extendedOutput", "layoutChange", "exit"])
    }
}
