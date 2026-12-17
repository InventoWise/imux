import Foundation

/// Flow control and subscription management for tmux control mode.
///
/// Two things:
/// 1. Pay only for panes that are visible — invisible panes get their stream shut off directly with `refresh-client -A '%N:off'`.
/// 2. When the client cannot keep up tmux sends %pause; we must resync via capture and then continue.
public actor FlowController {
    public typealias Resync = @Sendable (String) async throws -> Void

    private let client: TmuxControlClient
    private var resync: Resync?
    private var pausedPanes: Set<String> = []

    public private(set) var resyncCount = 0
    /// The largest age (milliseconds) among received %extended-output, for observing the lag watermark.
    public private(set) var maxObservedAge = 0

    public init(client: TmuxControlClient, resync: Resync? = nil) {
        self.client = client
        self.resync = resync
    }

    public func setResync(_ handler: @escaping Resync) {
        self.resync = handler
    }

    public func enable(pauseAfterSeconds: Int) async throws {
        _ = try await client.run("refresh-client -f pause-after=\(pauseAfterSeconds)")
    }

    public func setVisible(_ visible: Bool, pane: String) async throws {
        _ = try await client.run("refresh-client -A '\(pane):\(visible ? "on" : "off")'")
    }

    public func handle(_ message: ControlMessage) async throws {
        switch message {
        case .pause(let pane):
            guard !pausedPanes.contains(pane) else { return }
            pausedPanes.insert(pane)
            // Atomic resync: freeze → capture rebuild → continue. No incremental stream is fed in between,
            // otherwise the screen would flash old content before jumping to the new content.
            try await resync?(pane)
            resyncCount += 1
            _ = try await client.run("refresh-client -A '\(pane):continue'")
            pausedPanes.remove(pane)

        case .continued(let pane):
            pausedPanes.remove(pane)

        case .extendedOutput(_, let age, _):
            maxObservedAge = Swift.max(maxObservedAge, age)

        default:
            break
        }
    }
}
