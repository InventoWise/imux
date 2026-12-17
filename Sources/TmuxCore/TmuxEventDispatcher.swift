import Foundation

/// Fans the **unicast** stream `TmuxControlClient.events` out to multiple subscribers.
///
/// `AsyncStream` is unicast: two consumers iterating the same stream at once steal events from each other
/// (measured: sending 10 commands, the two consumers got 8 and 4). In the spike phase only one pump was started each time,
/// which happened to mask this; in the GUI the renderer, reconciler and flow controller are three independent subscribers,
/// so a fan-out layer is required.
///
/// A dispatcher was chosen over swapping the underlying stream for a multicast one: the subscription relationship itself is information the GUI needs
/// (which pane is being watched), and the visibility-driven subscription switch (§13) hangs right here.
public actor TmuxEventDispatcher {
    public struct Subscription: Sendable, Hashable {
        let id: UUID
    }

    public typealias Filter = @Sendable (ControlMessage) -> Bool

    private struct Subscriber {
        let continuation: AsyncStream<ControlMessage>.Continuation
        let accepts: Filter
    }

    private var subscribers: [UUID: Subscriber] = [:]
    private var pump: Task<Void, Never>?
    private var finished = false

    public private(set) var deliveredCount = 0

    public init() {}

    /// Subscribe. The returned stream receives everything in later events that `accepts` lets through, independent of other subscribers.
    ///
    /// - Parameter accepts: filters on the dispatcher side; **do not** accept everything and drop it on the consumer side.
    ///   Every line of the control stream (`%begin`/`%end`/reply data lines) is one message, and command replies are already paired and delivered by
    ///   `TmuxCommandQueue`; when the consumer runs on the MainActor, every line accepted and then dropped
    ///   costs one MainActor hop. Measured in a full `swift test` (2026-10-15, two full-run reds of PaneZoomTests):
    ///   when the MainActor was congested the consumer took about 0.35 seconds per message, and `%layout-change`
    ///   sat behind about 45 reply lines and did not get its turn for 10 seconds. A single `capture-pane -S -2000` is over two thousand lines.
    public func subscribe(where accepts: @escaping Filter = { _ in true })
        -> (subscription: Subscription, stream: AsyncStream<ControlMessage>) {
        let id = UUID()
        var continuation: AsyncStream<ControlMessage>.Continuation!
        let stream = AsyncStream<ControlMessage> { continuation = $0 }
        if finished {
            continuation.finish()
        } else {
            subscribers[id] = Subscriber(continuation: continuation, accepts: accepts)
        }
        return (Subscription(id: id), stream)
    }

    public func unsubscribe(_ subscription: Subscription) {
        subscribers.removeValue(forKey: subscription.id)?.continuation.finish()
    }

    public var subscriberCount: Int { subscribers.count }

    /// Start consuming the client's event stream. **May be called only once** — it is the sole consumer of that unicast stream.
    public func start(consuming client: TmuxControlClient) {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            for await message in client.events {
                await self?.broadcast(message)
            }
            await self?.finish()
        }
    }

    private func broadcast(_ message: ControlMessage) {
        guard !finished else { return }
        deliveredCount += 1
        for subscriber in subscribers.values where subscriber.accepts(message) {
            subscriber.continuation.yield(message)
        }
    }

    public func finish() {
        guard !finished else { return }
        finished = true
        pump?.cancel()
        pump = nil
        for subscriber in subscribers.values { subscriber.continuation.finish() }
        subscribers.removeAll()
    }
}
