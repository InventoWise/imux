import Foundation
import Testing
@testable import CommandBook

@Suite("Restart offer")
struct RestartOfferTests {
    let now = Date(timeIntervalSince1970: 3_000_000)
    let shell = RunIdentity(pid: 1, startedAtSeconds: 1)

    /// A document: each argument is a lost record (source + reason + lost time + last seen time).
    private func document(_ lost: [(EntryOrigin, LostReason, lostAt: Date, seen: Date?)],
                          running: [Int] = []) -> CommandBookDocument {
        var doc = CommandBookDocument()
        for (index, item) in lost.enumerated() {
            let run = RunIdentity(pid: Int32(100 + index), startedAtSeconds: 10)
            let key = ObservedKey(command: "cmd\(index)", cwd: "/p\(index)")
            let entry = CommandEntry(id: UUID(), command: key.command, cwd: key.cwd, observed: key,
                                     origin: item.0, needsCompletion: false, firstSeenAt: now,
                                     lastSeenAt: now, runCount: 1, lastRun: run)
            doc.entries.append(entry)
            var record = RunRecord(entryID: entry.id, run: run, shell: shell, origin: item.0)
            record.lostAt = item.lostAt
            record.lostReason = item.1
            record.lastSeenAt = item.seen
            doc.running.lost.append(record)
            if running.contains(index) {
                doc.running.runs.append(RunRecord(entryID: entry.id, run: run, shell: shell, origin: item.0))
            }
        }
        return doc
    }

    @Test("No losses: no offer")
    func noLoss() { #expect(RestartOffer.make(from: CommandBookDocument(), now: now) == nil) }

    @Test("Wording differs by situation")
    func headlines() throws {
        let wave = EntryOrigin.external(terminal: "Wave")
        let tmux = EntryOrigin.tmux(session: "s", window: "w")
        func headline(_ lost: [(EntryOrigin, LostReason, lostAt: Date, seen: Date?)]) throws -> String {
            try #require(RestartOffer.make(from: document(lost), now: now)).headline
        }
        #expect(try headline([(wave, .reboot, now, now), (tmux, .reboot, now, now)]) == "2 commands stopped by a system restart")
        #expect(try headline([(tmux, .tmux, now, now)]) == "1 command stopped when tmux exited")
        #expect(try headline([(wave, .terminal, now, now), (wave, .terminal, now, now)]) == "2 commands stopped when Wave quit")
        #expect(try headline([(wave, .terminal, now, now), (tmux, .tmux, now, now)]) == "2 commands stopped when the terminal closed")
    }

    @Test("Only noted when last seen more than 1 hour ago", arguments: [
        (1_800.0, nil), (3.0 * 3_600, "3 hours ago"),
        (3.0 * 86_400, "3 days ago"),
    ] as [(TimeInterval, String?)])
    func staleNote(age: TimeInterval, expected: String?) throws {
        let doc = document([(.external(terminal: nil), .terminal, now, now.addingTimeInterval(-age))])
        #expect(try #require(RestartOffer.make(from: doc, now: now)).staleNote == expected)
    }

    @Test("Entries running now are not in the offer")
    func excludesRunning() throws {
        let doc = document([(.external(terminal: nil), .terminal, now, now),
                            (.external(terminal: nil), .terminal, now, now)], running: [0])
        let offer = try #require(RestartOffer.make(from: doc, now: now))
        #expect(offer.items.map(\.command) == ["cmd1"])
    }

    @Test("The banner only appears for a loss newer than the last dismissal")
    func bannerVisibility() throws {
        let offer = try #require(RestartOffer.make(
            from: document([(.external(terminal: nil), .terminal, now, now)]), now: now))
        #expect(offer.showsBanner(dismissedAt: nil))
        #expect(offer.showsBanner(dismissedAt: now.addingTimeInterval(-1)))
        #expect(!offer.showsBanner(dismissedAt: now))
    }
}

@Suite("Restart offer: localization")
struct RestartOfferLocalizationTests {
    @Test("English uses plural variants, Chinese spot check (spec 2026-10-16-imux-localization-design §5)")
    func localized() {
        let one = 1, three = 3
        #expect(L10n.tr("\(one) commands stopped when the terminal closed") == "1 command stopped when the terminal closed")
        #expect(L10n.tr("\(three) commands stopped when the terminal closed") == "3 commands stopped when the terminal closed")
        #expect(L10n.tr(key: "%lld commands stopped when the terminal closed", language: "zh-Hans", three) == "3 个命令已随终端终止")
        #expect(L10n.tr(key: "%lld days ago", language: "zh-Hans", one) == "1 天前")
    }
}
