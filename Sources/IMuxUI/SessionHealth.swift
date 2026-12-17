import Foundation
import Observation
import TmuxCore

/// Status marker under the sidebar session row icon (spec 2026-10-16 §3.3).
enum SessionStatus: Equatable {
    /// The last command ended with a non-zero exit code (`at` = the moment the hook wrote it).
    case failed(code: Int, at: Date)
    /// A long-running program fell back to the shell, exit code unknown (`command` = name of the program that exited).
    case exited(command: String, at: Date)
    /// The program is still running and an error line appeared in the visible area (`PaneErrorOutput`; `command` = foreground program name).
    case errorOutput(command: String, at: Date)

    /// Hover tooltip, doubling as the accessibility label. Time uses the local time zone `HH:mm`.
    var tooltip: String {
        switch self {
        case .failed(let code, let at):
            L10n.tr("The last command failed (exit code \(code)), \(Self.clock(at))", comment: "Session row tooltip")
        case .exited(let command, let at):
            L10n.tr("\(command) exited, \(Self.clock(at))", comment: "Session row tooltip")
        case .errorOutput(let command, let at):
            L10n.tr("\(command) printed an error, \(Self.clock(at))", comment: "Session row tooltip")
        }
    }

    private static func clock(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }
}

/// Pane-level state machine + session summary. **A pure value type, the clock is injected via `now`** (tests do not sleep).
///
/// Why `%output` is not parsed for OSC 133: tmux does not push background session output to the control client at all
/// (spec §2), so all input comes from snapshots -- the foreground command (category change), `@imux_exit` (exit code written by the hook)
/// and the error flag the server finds by searching the visible area (`errorVisible`).
struct SessionHealth {
    /// "Exited" requires that the program was observed to run at least this long, to rule out short commands like `ls` and `docker ps`.
    /// The number from spec §3.3, to be tuned after measurement.
    static let minRuntime: TimeInterval = 30
    /// Exit codes 130 (Ctrl-C) and 148 (Ctrl-Z) are pressed by the user and do not count as failures (spec §3.3).
    static let userInterruptCodes: Set<Int> = [130, 148]

    /// Key = (session, pane): linked windows make the same pane appear under several sessions in `list-panes -a`;
    /// with a key of paneID only, the session that appears later always wins and the other session is never marked.
    /// Periodic refresh interval (used by the `IMuxSession` loop; it lives here because IMuxSession is on the MainActor).
    static let refreshInterval: Duration = .seconds(3)

    /// Retraction window for late exit codes: within two refresh periods after marking. Counting snapshots alone is not enough -- a skipped tick does not call
    /// `observe`, and when the server stays quiet the "next one" may be a long way off, and a successful command arriving then was typed by someone else.
    static let retractWindow: TimeInterval =
        2 * Double(refreshInterval.components.seconds)

    private struct PaneKey: Hashable {
        let sessionID: String
        let paneID: String
    }

    private struct PaneRecord {
        var category: ProcessCategory
        var command: String
        /// The moment the current foreground program (category) was first seen.
        var since: Date
        /// The last raw `@imux_exit` value seen. A new event is judged by "not equal", not by magnitude:
        /// a huge future epoch handwritten by the user does not disable the hook for good, and two endings within the same second are not lost.
        var seenExit: PaneExit?
        /// Whether the visible area of the previous snapshot had an error line. Mark only on "none -> some": an error that stays on the screen
        /// (the program stuck there) is not flagged again and again after the user has seen it.
        var seenError = false
        /// The absolute row number of the bottom-most error line seen by the last `capture-pane` (`history_size` + visible-area row number).
        /// While output scrolls the absolute row of the same line does not change, so "greater than it" = a newly appeared error. nil = not scanned yet (baseline only).
        var lastErrorLine: Int?
        /// `history_size` at that scan: when it shrinks (`clear-history`) the absolute row numbers all shift forward, and the baseline is rebuilt.
        var lastHistory = 0
        var alternateOn = false
        /// Just marked "Exited": the hook may arrive later than the snapshot (<= one refresh period), and **only the immediately next snapshot**
        /// may retract / upgrade based on a late exit code. Later 0 / 130 / 148 belong to other commands (other clients,
        /// send-keys, scripts) and must not quietly wipe a mark nobody has seen.
        var awaitingExitCode = false
        /// The moment "Exited" was marked, used with `retractWindow` to put a time limit on retraction.
        var markedAt: Date?
        var status: SessionStatus?
    }

    private var records: [PaneKey: PaneRecord] = [:]

    /// Feed one snapshot. `viewing` = the session the user is looking at right now: its panes are never marked, and existing marks are cleared.
    mutating func observe(panes: [TmuxPaneInfo], viewing: String?, now: Date) {
        var next: [PaneKey: PaneRecord] = [:]
        for pane in panes {
            let key = PaneKey(sessionID: pane.sessionID, paneID: pane.paneID)
            let category = ProcessCategory.classify(command: pane.currentCommand)
            guard var rec = records[key] else {
                // First sighting: only build a baseline, do not trigger -- at startup do not treat historical exit codes as new events.
                next[key] = PaneRecord(category: category, command: pane.currentCommand,
                                       since: now, seenExit: pane.lastExit,
                                       seenError: pane.errorVisible)
                continue
            }
            let exit = pane.lastExit.flatMap { $0 != rec.seenExit ? $0 : nil }
            let late = rec.awaitingExitCode
            rec.awaitingExitCode = false
            rec.alternateOn = pane.alternateOn
            if pane.sessionID == viewing {
                rec.status = nil
            } else {
                let returnedToShell = rec.category != .idleShell && category == .idleShell
                let longRunning = rec.category != .editor
                    && now.timeIntervalSince(rec.since) >= Self.minRuntime
                if let exit {
                    if exit.code != 0, !Self.userInterruptCodes.contains(exit.code) {
                        rec.status = .failed(
                            code: exit.code, at: Date(timeIntervalSince1970: TimeInterval(exit.epoch)))
                    } else if late, case .exited = rec.status,
                              let m = rec.markedAt, now.timeIntervalSince(m) <= Self.retractWindow {
                        // Exit code reported late (the immediately next snapshot): 0 / user interrupt = normal end, retract.
                        rec.status = nil
                    }
                } else if returnedToShell, longRunning {
                    // With an existing "Exited", the newer one overwrites (name and time); an existing "Failed" is not downgraded.
                    if case .failed? = rec.status {} else {
                        rec.status = .exited(command: rec.command, at: now)
                        rec.awaitingExitCode = true
                        rec.markedAt = now
                    }
                } else if pane.errorVisible, !rec.seenError, rec.status == nil,
                          Self.watchesErrorOutput(category: category, alternateOn: pane.alternateOn) {
                    rec.status = .errorOutput(command: pane.currentCommand, at: now)
                }
            }
            if category != rec.category { rec.since = now }
            rec.category = category
            rec.command = pane.currentCommand
            if let e = pane.lastExit { rec.seenExit = e }
            rec.seenError = pane.errorVisible
            // All errors scrolled off the screen: the next one is "none -> some", marked by the path above; the row-number baseline is void.
            if !pane.errorVisible { rec.lastErrorLine = nil }
            next[key] = rec
        }
        // Panes that no longer exist are dropped with the snapshot, so the dictionary does not grow without bound as panes come and go.
        records = next
    }

    /// The user looked at a session: clear all marks under it. More timely than waiting for the next snapshot.
    mutating func markViewing(_ sessionID: String?) {
        guard let sessionID else { return }
        for (key, rec) in records where key.sessionID == sessionID && rec.status != nil {
            records[key]?.status = nil
        }
    }

    /// Only look at programs that are running and drawn on the main screen: errors on an idle shell's screen are left by commands that have ended (exit codes have their own mark);
    /// full-screen programs like editors, `less`, `htop` (alternate screen) show file contents, not their own errors.
    static func watchesErrorOutput(category: ProcessCategory, alternateOn: Bool) -> Bool {
        category != .idleShell && category != .editor && !alternateOn
    }

    /// Feed the result of one `capture-pane` (`IMuxSession.scanErrorLines`): the row number of the error line in the visible area and the
    /// `history_size` at that time. It fills the gap "an old error is still on screen and another arrives below it" -- the error flag stays 1 and `observe` cannot see it.
    /// A viewed session only updates the baseline; an existing "Failed / Exited" is not downgraded; an existing "error while running" mark refreshes its time.
    mutating func observeErrorLines(sessionID: String, paneID: String, history: Int, rows: [Int],
                                    viewing: String?, now: Date) {
        let key = PaneKey(sessionID: sessionID, paneID: paneID)
        guard var rec = records[key] else { return }
        let newest = rows.max().map { history + $0 }
        if let newest, let last = rec.lastErrorLine, history >= rec.lastHistory, newest > last,
           sessionID != viewing,
           Self.watchesErrorOutput(category: rec.category, alternateOn: rec.alternateOn) {
            switch rec.status {
            case nil, .errorOutput?: rec.status = .errorOutput(command: rec.command, at: now)
            case .failed?, .exited?: break
            }
        }
        rec.lastErrorLine = newest
        rec.lastHistory = history
        records[key] = rec
    }

    /// Summary: any pane failed -> failed (the most recent of several); otherwise any exited -> exited; otherwise error while running.
    func status(for sessionID: String) -> SessionStatus? {
        let all = records.filter { $0.key.sessionID == sessionID }.values.compactMap(\.status)
        let failed = all.compactMap { s -> (Int, Date)? in
            if case .failed(let c, let t) = s { (c, t) } else { nil }
        }.max { $0.1 < $1.1 }
        if let failed { return .failed(code: failed.0, at: failed.1) }
        if let exited = all.compactMap({ s -> SessionStatus? in
            if case .exited = s { s } else { nil }
        }).max(by: { Self.time($0) < Self.time($1) }) { return exited }
        return all.compactMap { s -> SessionStatus? in
            if case .errorOutput = s { s } else { nil }
        }.max { Self.time($0) < Self.time($1) }
    }

    var statuses: [String: SessionStatus] {
        var out: [String: SessionStatus] = [:]
        for id in Set(records.keys.map(\.sessionID)) {
            if let s = status(for: id) { out[id] = s }
        }
        return out
    }

    private static func time(_ s: SessionStatus) -> Date {
        switch s { case .failed(_, let t), .exited(_, let t), .errorOutput(_, let t): t }
    }
}

/// Observable shell read by views: the state machine itself is not observed, and notifies only when the summary changes
/// (`@Observable` also notifies on an equal assignment, so compare before writing).
@MainActor
@Observable
public final class SessionStatusBoard {
    init() {}

    private(set) var statuses: [String: SessionStatus] = [:]
    @ObservationIgnored private var health = SessionHealth()

    func observe(snapshot: TmuxSnapshot, viewing: String?, now: Date = Date()) {
        health.observe(panes: snapshot.panes, viewing: viewing, now: now)
        publish()
    }

    func markViewing(_ sessionID: String?) {
        health.markViewing(sessionID)
        publish()
    }

    func observeErrorLines(sessionID: String, paneID: String, history: Int, rows: [Int],
                           viewing: String?, now: Date = Date()) {
        health.observeErrorLines(sessionID: sessionID, paneID: paneID, history: history, rows: rows,
                                 viewing: viewing, now: now)
        publish()
    }

    /// Records across connections are meaningless (the new server renumbers ids).
    func reset() {
        health = SessionHealth()
        publish()
    }

    func status(for sessionID: String) -> SessionStatus? { statuses[sessionID] }

    private func publish() {
        let next = health.statuses
        if next != statuses { statuses = next }
    }
}
