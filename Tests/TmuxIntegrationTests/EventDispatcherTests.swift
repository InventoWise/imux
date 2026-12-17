import Foundation
import Testing
@testable import TmuxCore

/// Event fan-out. The bare `client.events` is unicast — two consumers steal events from each other
/// (measured: 10 commands sent, split 8 and 4). The dispatcher must give every subscriber the full set.
/// Unicast is the semantics of `AsyncStream` itself, and the earlier control test tested the standard library, so it was removed.
extension IntegrationSuite {
    @Suite("Event dispatcher")
    struct EventDispatcherTests {
        private actor Counter {
            private(set) var value = 0
            func bump() { value += 1 }
        }

        private func connected(_ harness: TmuxHarness) async throws -> TmuxControlClient {
            let client = TmuxControlClient(config: .init(
                tmuxPath: harness.tmuxPath, socketName: harness.socketName,
                sessionName: harness.sessionName, rows: 24, cols: 80))
            try await client.connect()
            return client
        }

        @Test("Under the dispatcher every subscriber gets the full set of events")
        func dispatcherFansOutToAllSubscribers() async throws {
            let harness = try TmuxHarness()
            try harness.makeSession()
            defer { harness.kill() }
            let client = try await connected(harness)
            defer { Task { await client.disconnect() } }

            let dispatcher = TmuxEventDispatcher()
            let (_, streamA) = await dispatcher.subscribe()
            let (_, streamB) = await dispatcher.subscribe()
            let (_, streamC) = await dispatcher.subscribe()
            await dispatcher.start(consuming: client)
            defer { Task { await dispatcher.finish() } }

            let a = Counter(), b = Counter(), c = Counter()
            let t1 = Task { for await m in streamA { if case .begin = m { await a.bump() } } }
            let t2 = Task { for await m in streamB { if case .begin = m { await b.bump() } } }
            let t3 = Task { for await m in streamC { if case .begin = m { await c.bump() } } }
            defer { t1.cancel(); t2.cancel(); t3.cancel() }
            try await Task.sleep(for: .milliseconds(300))

            for _ in 0..<10 { _ = try await client.run("display-message -p ping") }
            try await Task.sleep(for: .seconds(1))

            let (x, y, z) = (await a.value, await b.value, await c.value)
            print("[dispatcher] three subscribers received \(x) / \(y) / \(z) %begin respectively")
            #expect(x >= 10, "subscriber A missed events: \(x)")
            #expect(y >= 10, "subscriber B missed events: \(y)")
            #expect(z >= 10, "subscriber C missed events: \(z)")
            #expect(x == y && y == z, "the counts received by the subscribers should agree: \(x)/\(y)/\(z)")
        }

        /// The filtering of `subscribe(where:)` happens on the dispatcher side: rejected messages never enter the stream,
        /// accepted ones keep arrival order, and the filters of the two subscribers don't affect each other.
        @Test("subscribe(where:): each subscriber only receives what it accepts, order is intact")
        func filteredSubscribersSeeOnlyAcceptedInOrder() async throws {
            let harness = try TmuxHarness()
            try harness.makeSession()
            defer { harness.kill() }
            let client = try await connected(harness)
            defer { Task { await client.disconnect() } }

            let dispatcher = TmuxEventDispatcher()
            let (_, beginStream) = await dispatcher.subscribe(where: {
                if case .begin = $0 { true } else { false }
            })
            let (_, endStream) = await dispatcher.subscribe(where: {
                if case .end = $0 { true } else { false }
            })
            await dispatcher.start(consuming: client)
            defer { Task { await dispatcher.finish() } }

            let commands = 5
            // // Also collect the events of the whole attach period: only assert "no rejected kinds" and "numbers monotonic",
            // // without assuming how many %begin/%end pairs there are at attach.
            let collectBegins = Task { () -> [ControlMessage] in
                var seen: [ControlMessage] = []
                for await m in beginStream { seen.append(m) }
                return seen
            }
            let collectEnds = Task { () -> [ControlMessage] in
                var seen: [ControlMessage] = []
                for await m in endStream { seen.append(m) }
                return seen
            }
            try await Task.sleep(for: .milliseconds(300))
            for _ in 0..<commands { _ = try await client.run("display-message -p ping") }
            try await Task.sleep(for: .seconds(1))
            await dispatcher.finish()           // close the stream so the collector task can return
            let begins = await collectBegins.value
            let ends = await collectEnds.value

            let beginNumbers = begins.compactMap { m -> Int? in
                if case .begin(let n, _, _) = m { n } else { nil }
            }
            let endNumbers = ends.compactMap { m -> Int? in
                if case .end(let n, _, _) = m { n } else { nil }
            }
            #expect(beginNumbers.count == begins.count, "the begin subscriber received rejected kinds: \(begins)")
            #expect(endNumbers.count == ends.count, "the end subscriber received rejected kinds: \(ends)")
            #expect(beginNumbers.count >= commands)
            #expect(endNumbers.count >= commands)
            // // tmux command numbers strictly increase: monotonic numbers = arrival order wasn't disturbed.
            #expect(beginNumbers == beginNumbers.sorted() && Set(beginNumbers).count == beginNumbers.count,
                    "begin order is scrambled: \(beginNumbers)")
            #expect(endNumbers == endNumbers.sorted() && Set(endNumbers).count == endNumbers.count,
                    "end order is scrambled: \(endNumbers)")
        }

        @Test("After unsubscribing no more events arrive, other subscribers are unaffected")
        func unsubscribeStopsDeliveryWithoutAffectingOthers() async throws {
            let harness = try TmuxHarness()
            try harness.makeSession()
            defer { harness.kill() }
            let client = try await connected(harness)
            defer { Task { await client.disconnect() } }

            let dispatcher = TmuxEventDispatcher()
            let (subA, streamA) = await dispatcher.subscribe()
            let (_, streamB) = await dispatcher.subscribe()
            await dispatcher.start(consuming: client)
            defer { Task { await dispatcher.finish() } }

            let a = Counter(), b = Counter()
            let t1 = Task { for await m in streamA { if case .begin = m { await a.bump() } } }
            let t2 = Task { for await m in streamB { if case .begin = m { await b.bump() } } }
            defer { t1.cancel(); t2.cancel() }
            try await Task.sleep(for: .milliseconds(300))

            for _ in 0..<5 { _ = try await client.run("display-message -p ping") }
            try await Task.sleep(for: .milliseconds(800))
            let aBeforeUnsub = await a.value
            #expect(await dispatcher.subscriberCount == 2)

            await dispatcher.unsubscribe(subA)
            #expect(await dispatcher.subscriberCount == 1)

            for _ in 0..<5 { _ = try await client.run("display-message -p ping") }
            try await Task.sleep(for: .seconds(1))

            let aAfter = await a.value, bAfter = await b.value
            #expect(aAfter == aBeforeUnsub, "still receiving events after unsubscribing: \(aBeforeUnsub) → \(aAfter)")
            #expect(bAfter > aAfter, "the other subscriber should keep receiving events: \(bAfter) vs \(aAfter)")
        }

        @Test("After the client ends the dispatcher closes all subscription streams")
        func finishClosesAllSubscriberStreams() async throws {
            let harness = try TmuxHarness()
            try harness.makeSession()
            defer { harness.kill() }
            let client = try await connected(harness)

            let dispatcher = TmuxEventDispatcher()
            let (_, streamA) = await dispatcher.subscribe()
            let (_, streamB) = await dispatcher.subscribe()
            await dispatcher.start(consuming: client)

            let closedA = Task { for await _ in streamA {}; return true }
            let closedB = Task { for await _ in streamB {}; return true }

            await client.disconnect()

            let bothClosed = await withTaskGroup(of: Bool.self) { group in
                group.addTask { _ = await closedA.value; _ = await closedB.value; return true }
                group.addTask { try? await Task.sleep(for: .seconds(5)); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            #expect(bothClosed, "the subscription streams weren't closed after the client disconnected, the consumer would hang forever")
        }
    }
}
