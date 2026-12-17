import Foundation
import Testing
@testable import CommandBook

@Suite("Hide, restore and the stop-collecting rule")
struct CommandBookHidingTests {
    let t0 = Date(timeIntervalSince1970: 1_789_900_000)

    private func entry(_ command: String, cwd: String = "/p") -> CommandEntry {
        CommandEntry(id: UUID(), command: command, cwd: cwd, observed: ObservedKey(command: command, cwd: cwd),
                     origin: .external(terminal: "Wave"), needsCompletion: false, firstSeenAt: t0,
                     lastSeenAt: t0, runCount: 1, lastRun: RunIdentity(pid: 5, startedAt: t0))
    }

    private func observation(_ command: String, pid: Int32 = 77) -> ScanObservation {
        ScanObservation(key: ObservedKey(command: command, cwd: "/p"), needsCompletion: false,
                        origin: .external(terminal: "Wave"),
                        run: RunIdentity(pid: pid, startedAt: t0.addingTimeInterval(-600)),
                        shell: RunIdentity(pid: 1, startedAt: t0.addingTimeInterval(-900)))
    }

    @Test("Hide: moves to Hidden and unpins, returns undo info; hiding again does nothing")
    func hideUnpins() {
        let a = entry("a"), b = entry("b")
        var doc = CommandBookDocument(entries: [a, b], pinned: [a.id, b.id])
        #expect(doc.hide(b.id) == .hide(entryID: b.id, pinnedIndex: 1))
        #expect(doc.pinned == [a.id] && doc.hidden == [b.id] && doc.isHidden(b.id))
        #expect(doc.hide(b.id) == nil)
        doc.unhide(b.id)
        #expect(!doc.isHidden(b.id))
    }

    @Test("Rule: the same one isn't added twice; removal returns undo info")
    func rules() throws {
        var doc = CommandBookDocument()
        // // A mutating call can't be written straight into #require (after macro expansion it is an immutable $0 and compilation fails); put it in a local variable first.
        let added = doc.addRule(.program, value: "vim", now: t0)
        let id = try #require(added)
        #expect(doc.addRule(.program, value: "vim", now: t0) == nil)
        let rule = try #require(doc.hideRules.first)
        #expect(doc.removeRule(id) == .removeRule(rule, index: 0))
        #expect(doc.hideRules.isEmpty)
    }

    @Test("Program name: last path component of the first word; quotes stripped")
    func programName() {
        #expect(HideRule.program(of: "/usr/bin/vim notes.md") == "vim")
        #expect(HideRule.program(of: "'ssh' host") == "ssh")
        #expect(HideRule.program(of: "top") == "top")
    }

    @Test("Suggested rule: interpreters by the whole command, the rest by program name; the wording is clear")
    func suggestion() {
        let interpreter = HideRule.suggestion(for: "node server.js")
        #expect(interpreter.kind == .command && interpreter.value == "node server.js")
        let editor = HideRule.suggestion(for: "vim notes.md")
        #expect(editor.kind == .program && editor.value == "vim")
        let program = HideRule(id: UUID(), kind: .program, value: "vim", createdAt: t0)
        let command = HideRule(id: UUID(), kind: .command, value: "node server.js", createdAt: t0)
        #expect(program.label == "Stop collecting vim")
        #expect(command.label == "Stop collecting this command: node server.js")
    }

    @Test("Observations matching a rule aren't written into the document; pinned entries are an exception and update as usual")
    func ledgerHonorsRules() throws {
        var doc = CommandBookDocument()
        doc.addRule(.program, value: "vim", now: t0)
        var next = ObservationLedger.applyScan([observation("vim notes.md")], isAlive: { _ in true },
                                               now: t0, to: doc)
        #expect(next.entries.isEmpty)

        let pinned = entry("vim notes.md")
        doc.entries = [pinned]
        doc.pinned = [pinned.id]
        next = ObservationLedger.applyScan([observation("vim notes.md")], isAlive: { _ in true },
                                           now: t0, to: doc)
        #expect(try #require(next.entry(id: pinned.id)).runCount == 2)
    }

    @Test("Hidden entries: not in the restart offer, not in the quick-launch columns, only in hiddenRows")
    func hiddenExcluded() {
        let a = entry("pnpm dev"), b = entry("ngrok http 3000")
        var doc = CommandBookDocument(entries: [a, b])
        for item in [a, b] {
            var record = RunRecord(entryID: item.id, run: RunIdentity(pid: 9, startedAt: t0),
                                   shell: RunIdentity(pid: 8, startedAt: t0), origin: item.origin)
            record.lostAt = t0
            record.lostReason = .terminal
            record.lastSeenAt = t0
            doc.running.lost.append(record)
        }
        doc.hide(b.id)
        #expect(RestartOffer.make(from: doc, now: t0)?.items.map(\.entryID) == [a.id])
        #expect(CommandCatalog.sections(doc, query: "", home: "/Users/u").flatMap(\.rows).map(\.id) == [a.id])
        #expect(CommandCatalog.hiddenRows(doc, query: "", home: "/Users/u").map(\.id) == [b.id])
        #expect(CommandCatalog.hiddenRows(doc, query: "pnpm", home: "/Users/u").isEmpty)
    }
}
