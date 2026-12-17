import Foundation

public enum ControlMessage: Equatable, Sendable {
    case begin(command: Int, timestamp: Int, flags: Int)
    case end(command: Int, timestamp: Int, flags: Int)
    case error(command: Int, timestamp: Int, flags: Int)

    case output(pane: String, bytes: [UInt8])
    /// Replaces %output once pause-after is enabled; age is the server-side lag in milliseconds.
    case extendedOutput(pane: String, age: Int, bytes: [UInt8])
    case pause(pane: String)
    case continued(pane: String)

    case sessionChanged(session: String, name: String)
    case sessionRenamed(session: String, name: String)
    case sessionsChanged
    case sessionWindowChanged(session: String, window: String)

    case windowAdd(window: String)
    case windowClose(window: String)
    /// Emitted by kill-window when the window is no longer linked by any session. Measured on 3.6a, this is the one that fires.
    case unlinkedWindowClose(window: String)
    case windowRenamed(window: String, name: String)
    case windowPaneChanged(window: String, pane: String)
    case layoutChange(window: String, layout: String, visibleLayout: String, flags: String)
    /// The format value of a `refresh-client -B` subscription changed (the server compares once per second). The value itself is not parsed:
    /// on receipt, re-list as for structural events; the snapshot is the only source of data.
    case subscriptionChanged(name: String)

    case exit(reason: String?)
    /// Plain output lines between %begin/%end.
    case data(String)
    case unknown(String)

    /// Structural change events — on receipt the corresponding entities must be re-listed (design doc §12).
    public var isStructural: Bool {
        switch self {
        case .windowAdd, .windowClose, .unlinkedWindowClose, .windowRenamed,
             .windowPaneChanged, .layoutChange, .sessionChanged, .sessionRenamed,
             .sessionsChanged, .sessionWindowChanged, .subscriptionChanged:
            return true
        default:
            return false
        }
    }
}
