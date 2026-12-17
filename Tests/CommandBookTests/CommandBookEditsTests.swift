import Foundation
import Testing
@testable import CommandBook

@Suite("Pin, reorder, add manually, edit")
struct CommandBookEditsTests {
    let t0 = Date(timeIntervalSince1970: 1_789_800_000)

    private func observedEntry(_ command: String, cwd: String = "/p") -> CommandEntry {
        let run = RunIdentity(pid: 10, startedAtSeconds: 1_789_700_000)
        return CommandEntry(id: UUID(), command: command, cwd: cwd,
                            observed: ObservedKey(command: command, cwd: cwd),
                            origin: .external(terminal: "Wave"), needsCompletion: false,
                            firstSeenAt: t0, lastSeenAt: t0, runCount: 1, lastRun: run)
    }

    @Test("Pin appends to the end, clicking again unpins; a nonexistent id does nothing")
    func togglePin() {
        let a = observedEntry("a"), b = observedEntry("b")
        var doc = CommandBookDocument(entries: [a, b])
        doc.togglePin(b.id)
        doc.togglePin(a.id)
        #expect(doc.pinned == [b.id, a.id])
        doc.togglePin(b.id)
        #expect(doc.pinned == [a.id])
        doc.togglePin(UUID())
        #expect(doc.pinned == [a.id])
    }

    @Test("Move up / down: swap adjacent; out of bounds does nothing")
    func movePinned() {
        let a = observedEntry("a"), b = observedEntry("b"), c = observedEntry("c")
        var doc = CommandBookDocument(entries: [a, b, c], pinned: [a.id, b.id, c.id])
        doc.movePinned(c.id, by: -1)
        #expect(doc.pinned == [a.id, c.id, b.id])
        doc.movePinned(a.id, by: -1)
        #expect(doc.pinned == [a.id, c.id, b.id])
        doc.movePinned(b.id, by: 1)
        #expect(doc.pinned == [a.id, c.id, b.id])
    }

    @Test("Manual add: auto-pinned, source manual, never run; a blank title counts as none")
    func addManual() throws {
        var doc = CommandBookDocument()
        let id = doc.addManual(command: "  make serve \n", cwd: "/p", title: "  ", now: t0)
        let entry = try #require(doc.entry(id: id))
        #expect(entry.command == "make serve")
        #expect(entry.origin == .manual)
        #expect(entry.runCount == 0 && entry.lastRun == nil)
        #expect(entry.title == nil)
        #expect(entry.observed == ObservedKey(command: "make serve", cwd: "/p"))
        #expect(entry.editedAt == t0)
        #expect(doc.pinned == [id])
        #expect(!entry.needsCompletion)
    }

    @Test("The note is an optional field: when empty the key isn't written (old files and old versions unaffected), when present it round-trips as is; passing nil on edit leaves it alone")
    func noteIsOptional() throws {
        var doc = CommandBookDocument()
        let id = doc.addManual(command: "make", cwd: "/p", title: nil, now: t0)
        let plain = try #require(doc.entry(id: id))
        let json = String(decoding: try CommandBookFile.encoder.encode(plain), as: UTF8.self)
        #expect(!json.contains("\"note\""))
        #expect(try CommandBookFile.decoder.decode(CommandEntry.self, from: Data(json.utf8)).note == nil)
        doc.applyEdit(id: id, command: "make", cwd: "/p", title: nil, now: t0, note: "line one\nline two")
        let noted = try #require(doc.entry(id: id))
        let back = try CommandBookFile.decoder.decode(CommandEntry.self, from: CommandBookFile.encoder.encode(noted))
        #expect(back.note == "line one\nline two")
        doc.applyEdit(id: id, command: "make all", cwd: "/p", title: nil, now: t0)
        #expect(doc.entry(id: id)?.note == "line one\nline two", "nil = leave the note alone")
        doc.applyEdit(id: id, command: "make all", cwd: "/p", title: nil, now: t0, note: "")
        #expect(doc.entry(id: id)?.note == nil)
    }

    @Test("Placeholder in the command: marked as needing completion")
    func placeholderMarksCompletion() throws {
        var doc = CommandBookDocument()
        let id = doc.addManual(command: "deploy --token=\(SecretRedactor.placeholder)", cwd: "/p",
                               title: nil, now: t0)
        #expect(try #require(doc.entry(id: id)).needsCompletion)
    }

    @Test("Edit an observed entry: keeps the original observation key, auto-pins, records the edit time")
    func editObservedEntry() throws {
        let entry = observedEntry("pnpm dev")
        var doc = CommandBookDocument(entries: [entry])
        let t1 = t0.addingTimeInterval(60)
        doc.applyEdit(id: entry.id, command: "pnpm dev --port 3001", cwd: "/q", title: "api", now: t1)
        let edited = try #require(doc.entry(id: entry.id))
        #expect(edited.command == "pnpm dev --port 3001")
        #expect(edited.cwd == "/q")
        #expect(edited.title == "api")
        #expect(edited.observed == entry.observed)
        #expect(edited.editedAt == t1)
        #expect(doc.pinned == [entry.id])
    }

    @Test("Edit a manual entry that hasn't run yet: the observation key changes with it, otherwise it can never be claimed")
    func editUnrunManualEntry() throws {
        var doc = CommandBookDocument()
        let id = doc.addManual(command: "make serve", cwd: "/p", title: nil, now: t0)
        doc.applyEdit(id: id, command: "make run", cwd: "/p", title: nil, now: t0)
        #expect(try #require(doc.entry(id: id)).observed == ObservedKey(command: "make run", cwd: "/p"))
        #expect(doc.pinned == [id])
    }

    @Test("Observing a manually added command: claims that entry, creates no new one; the 30-second threshold doesn't block")
    func observationClaimsManualEntry() throws {
        var doc = CommandBookDocument()
        let id = doc.addManual(command: "make serve", cwd: "/p", title: nil, now: t0)
        let now = t0.addingTimeInterval(120)
        let run = RunIdentity(pid: 42, startedAt: now.addingTimeInterval(-3))   // just started, 3 seconds ago
        let observation = ScanObservation(
            key: ObservedKey(command: "make serve", cwd: "/p"), needsCompletion: false,
            origin: .tmux(session: "s", window: "make serve"), run: run,
            shell: RunIdentity(pid: 41, startedAt: now.addingTimeInterval(-60)))
        let next = ObservationLedger.applyScan([observation], isAlive: { _ in true }, now: now, to: doc)
        #expect(next.entries.count == 1)
        let entry = try #require(next.entry(id: id))
        #expect(entry.runCount == 1)
        #expect(entry.origin == .tmux(session: "s", window: "make serve"))
        #expect(next.running.runs.map(\.entryID) == [id])
    }

    @Test("Edit an entry that was completed: the observation still carries the placeholder, and it isn't turned back to needs-completion")
    func editedEntryKeepsCompletion() throws {
        let redacted = "deploy --token=\(SecretRedactor.placeholder)"
        var entry = observedEntry(redacted)
        entry.needsCompletion = true
        var doc = CommandBookDocument(entries: [entry])
        doc.applyEdit(id: entry.id, command: "deploy --token=$DEPLOY_TOKEN", cwd: "/p", title: nil, now: t0)
        let observation = ScanObservation(
            key: entry.observed, needsCompletion: true, origin: .external(terminal: "Wave"),
            run: RunIdentity(pid: 99, startedAtSeconds: 1_789_700_500),
            shell: RunIdentity(pid: 98, startedAtSeconds: 1_789_700_400))
        let next = ObservationLedger.applyScan([observation], isAlive: { _ in true },
                                               now: t0.addingTimeInterval(10), to: doc)
        #expect(try #require(next.entry(id: entry.id)).needsCompletion == false)
    }
}
