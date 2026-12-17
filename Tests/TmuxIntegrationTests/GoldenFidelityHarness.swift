import Foundation
import Testing
@testable import TmuxCore
@testable import TmuxRender

enum HarnessError: Error, CustomStringConvertible {
    case noPane
    case missingScenario(String)
    case markerNeverAppeared(String, last: String)

    var description: String {
        switch self {
        case .noPane: return "tmux side has no pane"
        case .missingScenario(let p):
            return "scenario script not found: \(p); tests must run from the repository root"
        case .markerNeverAppeared(let marker, let last):
            // // Throw rather than silently take a snapshot: this failure means "the script hasn't finished drawing", which is
            // // a different matter from "fidelity is broken", and mixing them into one red would send the investigation in the wrong direction.
            return "never saw the closing marker \(marker), last screen seen:\n\(last)"
        }
    }
}

struct FidelityResult {
    let diffs: [CellDiff]
    let characterDiffs: [CellDiff]
    let directText: String
    let tmuxText: String
    var passes: Bool { characterDiffs.isEmpty }

    var report: String {
        guard !diffs.isEmpty else { return "identical" }
        let sample = diffs.prefix(12).map(\.description).joined(separator: "\n  ")
        return """
        \(diffs.count) cell diff(s), \(characterDiffs.count) of them character-level:
          \(sample)
        """
    }
}

/// The same script goes through two rendering paths, compared cell by cell.
/// A: script → direct PTY → SwiftTerm (baseline)
/// B: script → tmux pane → attach rebuild → SwiftTerm (under test)
@MainActor
enum GoldenFidelityHarness {
    /// - Parameter marker: the text of the **last cell-changing step** of the scenario script. Both paths
    ///   poll until it appears before taking the snapshot, see the comment on `waitForMarker`.
    static func compare(scenario: String, marker: String,
                        cols: Int = 80, rows: Int = 24,
                        deadline: Duration = .seconds(10)) async throws -> FidelityResult {
        let direct = try await renderDirect(
            scenario: scenario, cols: cols, rows: rows, marker: marker, deadline: deadline)
        let viaTmux = try await renderViaTmux(
            scenario: scenario, cols: cols, rows: rows, marker: marker, deadline: deadline)
        let diffs = direct.diff(viaTmux)
        return FidelityResult(
            diffs: diffs,
            characterDiffs: diffs.filter { $0.expected != $0.actual },
            directText: direct.plainText,
            tmuxText: viaTmux.plainText)
    }

    /// Wait until the screen has **really finished drawing**, rather than waiting a fixed duration.
    ///
    /// Originally each of the two paths slept `settle` (900ms) and then took a snapshot. That is a **timing assumption** —
    /// "900 milliseconds is enough for the script to finish drawing" — which fails once the machine is busy: the two sides
    /// get cut off at different drawing progress, and the diff then reports a pile of differences that are not fidelity problems at all. T1 once reproduced such a
    /// false red and separately ruled out its causal link with that change, at the cost of a whole round of investigation.
    ///
    /// The criterion can be made deterministic because the way the scenario scripts are written supplies an arrival condition: both scenarios **draw once
    /// and then `sleep 3600`** (see `scripts/tui-scenarios/`). So
    /// "the last stroke has landed" means "drawing is done", and `marker` is exactly the output of the last
    /// cell-changing step. After it arrives, one more round of unchanged content is required, to block the instant when the marker happens to be
    /// torn across two reads.
    ///
    /// A timeout doesn't silently let it through: if no marker is obtained it throws — "the script never started" and "fidelity is really broken"
    /// are two different things and must not be mixed into the same red.
    private static func waitForMarker(
        _ marker: String, deadline: Duration, read: () throws -> String
    ) async throws {
        let poll = Duration.milliseconds(50)
        let rounds = max(1, Int(deadline / poll))
        var previous: String?
        for _ in 0..<rounds {
            let text = try read()
            if text.contains(marker), text == previous { return }
            previous = text
            try await Task.sleep(for: poll)
        }
        throw HarnessError.markerNeverAppeared(marker, last: previous ?? "")
    }

    /// Baseline path: the script runs directly on its own PTY, its output fed as is to SwiftTerm.
    private static func renderDirect(scenario: String, cols: Int, rows: Int,
                                     marker: String, deadline: Duration) async throws -> TerminalSnapshot {
        let session = PaneTerminalSession(paneID: "direct", cols: cols, rows: rows)
        let transport = PTYTransport()
        // // raw: false — the baseline must simulate a real terminal. cfmakeraw turns off ONLCR,
        // // so a bare \n in the script is no longer converted to CRLF, the screen staircases downward, and the baseline itself is wrong.
        try await transport.start(executable: "/bin/bash", arguments: [scenario],
                                  rows: UInt16(rows), cols: UInt16(cols), raw: false)
        let pump = Task {
            for await chunk in transport.bytes { session.feed(Array(chunk)) }
        }
        defer { pump.cancel() }
        // // Reaping the child must not be missed on **either** exit path: the scenario script ends with `sleep 3600`,
        // // and missing one leaves behind a bash that doesn't exit for an hour. `terminate()` is async and can't be
        // // awaited in `defer`, so it is written out twice explicitly rather than relying on defer.
        do {
            try await waitForMarker(marker, deadline: deadline) { session.snapshot.plainText }
        } catch {
            await transport.terminate()
            throw error
        }
        let snapshot = session.snapshot
        await transport.terminate()
        return snapshot
    }

    /// Path under test: the script runs in a tmux pane, and after the client attaches the state is rebuilt per T11.
    private static func renderViaTmux(scenario: String, cols: Int, rows: Int,
                                      marker: String, deadline: Duration) async throws -> TerminalSnapshot {
        let harness = try TmuxHarness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "fidelity",
                         "-x", "\(cols)", "-y", "\(rows)", "/bin/bash", scenario])
        // // Use `capture-pane` to ask tmux itself directly whether its grid has finished drawing — more deterministic than sleeping a fixed
        // // duration, and also earlier than waiting for our own rebuilt copy (the rebuild hasn't started yet).
        try await waitForMarker(marker, deadline: deadline) {
            try harness.cli(["capture-pane", "-p", "-t", "fidelity"])
        }

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: "fidelity", rows: UInt16(rows), cols: UInt16(cols)))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let snapshot = try await TmuxSnapshot.fetch(using: client)
        guard let paneInfo = snapshot.panes.first else {
            throw HarnessError.noPane
        }
        let session = PaneTerminalSession(paneID: paneInfo.paneID, cols: cols, rows: rows)
        try await PaneStateRestorer.restore(pane: paneInfo, into: session, using: client)
        return session.snapshot
    }
}
