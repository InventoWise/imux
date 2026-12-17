import Foundation

public struct LatencySample: Sendable, Equatable {
    public let index: Int
    public let milliseconds: Double
}

public struct LatencyReport: Sendable {
    public let samples: [LatencySample]

    private var sorted: [Double] { samples.map(\.milliseconds).sorted() }

    public func percentile(_ p: Double) -> Double {
        let values = sorted
        guard !values.isEmpty else { return .infinity }
        let position = (p / 100.0) * Double(values.count - 1)
        let rank = Swift.max(0, Swift.min(values.count - 1, Int(position.rounded())))
        return values[rank]
    }

    public var p50: Double { percentile(50) }
    public var p99: Double { percentile(99) }
    public var maximum: Double { sorted.last ?? .infinity }
}

/// Measures the round-trip time "send-keys written → the corresponding byte comes back from %output to the client".
///
/// This number is the feel of typing for the user: this architecture has no local echo, so every character has to make a full round trip.
public enum LatencyProbe {
    public static func measure(client: TmuxControlClient,
                               pane: String,
                               iterations: Int = 60,
                               timeout: Duration = .seconds(2)) async throws -> LatencyReport {
        var samples: [LatencySample] = []

        for index in 0..<iterations {
            // Each round must use a globally unique token. Cycling A-Z does not work: AsyncStream buffers,
            // and a later waiter may immediately match the same character left over from an earlier round, making the latency look lower than it is.
            let marker = "q\(index)z"
            let waiter = Task { () -> Bool in
                for await message in client.events {
                    if case .output(let p, let bytes) = message, p == pane,
                       String(decoding: bytes, as: UTF8.self).contains(marker) {
                        return true
                    }
                }
                return false
            }

            let start = DispatchTime.now()
            _ = try await client.run(TmuxInput.textCommand(marker, pane: pane))

            let arrived = await withTaskGroup(of: Bool.self) { group in
                group.addTask { await waiter.value }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds
                                 - start.uptimeNanoseconds) / 1_000_000
            waiter.cancel()

            if arrived {
                samples.append(LatencySample(index: index, milliseconds: elapsed))
            }
            // Let the echo drain, to avoid adjacent rounds interfering with each other.
            try await Task.sleep(for: .milliseconds(20))
        }

        return LatencyReport(samples: samples)
    }
}
