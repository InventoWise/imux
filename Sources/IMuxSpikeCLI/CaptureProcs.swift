import CommandBook
import Foundation

/// `imux-spike capture-procs`: capture a process-table fixture (spec §12). Called only by
/// `scripts/capture-proc-fixtures.sh`: the script sets up the scenario, this only captures and redacts.
enum CaptureProcs {
    struct UsageError: Error, CustomStringConvertible {
        var description: String {
            "Usage: imux-spike capture-procs --root <pid> [--root …] [--label <pid>=<name>] "
                + "[--connected-pane <pid>] --out <file>"
        }
    }

    static func values(_ flag: String, in arguments: [String]) -> [String] {
        arguments.indices.compactMap { index in
            arguments[index] == flag && index + 1 < arguments.count ? arguments[index + 1] : nil
        }
    }

    static func run(_ arguments: [String]) throws {
        if let count = values("--bench", in: arguments).first.flatMap({ Int($0) }), count > 0 {
            try bench(count: count)
            return
        }
        let roots = values("--root", in: arguments).compactMap { Int32($0) }
        guard let out = values("--out", in: arguments).first, !roots.isEmpty else { throw UsageError() }
        var labels: [Int32: String] = [:]
        for pair in values("--label", in: arguments) {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let pid = Int32(parts[0]) { labels[pid] = String(parts[1]) }
        }
        let fixture = try ProcessFixture.capture(
            probe: LibprocProcessProbe(), roots: roots, labels: labels,
            connectedPaneShellPIDs: values("--connected-pane", in: arguments).compactMap { Int32($0) },
            uid: getuid(), now: Int64(Date().timeIntervalSince1970))
            .sanitized(home: NSHomeDirectory(), user: NSUserName())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(fixture).write(to: URL(fileURLWithPath: out))
        print("Wrote \(out): \(fixture.summaries.count) processes, \(fixture.details.count) details")
    }

    /// Time N rounds of "full-table probe + candidate filtering". Baseline: the probe measured one full scan at 0.68 ms.
    static func bench(count: Int) throws {
        let probe = LibprocProcessProbe()
        var millis: [Double] = []
        for _ in 0..<count {
            let start = DispatchTime.now().uptimeNanoseconds
            let summaries = try probe.summaries()
            _ = CandidateSelector.select(summaries: summaries, details: probe.details(pid:),
                                         uid: getuid(), connectedPaneShellPIDs: nil)
            millis.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        millis.sort()
        print(String(format: "Scanned %d rounds: median %.2f ms, slowest %.2f ms", count, millis[count / 2], millis[count - 1]))
    }
}
