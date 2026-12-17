import Foundation
import Testing
@testable import CommandBook

/// Pure logic of the auto backup (spec 2026-10-18-imux-runbook-auto-backup-design §3, §5).
@Suite("Auto backup")
struct AutoBackupTests {
    let now = Date(timeIntervalSince1970: 1_789_900_000)
    let shell = RunIdentity(pid: 1, startedAtSeconds: 1)

    /// Adds an entry and records one run in a session / window (`started` decides the order).
    @discardableResult
    private func addRun(_ doc: inout CommandBookDocument, _ command: String, cwd: String = "/p",
                        session: String, window: String, started: Int = 10) -> UUID {
        let key = ObservedKey(command: command, cwd: cwd)
        let run = RunIdentity(pid: Int32(100 + doc.entries.count), startedAtSeconds: Int64(started))
        let origin = EntryOrigin.tmux(session: session, window: window)
        let entry = CommandEntry(id: UUID(), command: command, cwd: cwd, observed: key, origin: origin,
                                 needsCompletion: false, firstSeenAt: now, lastSeenAt: now, runCount: 1, lastRun: run)
        doc.entries.append(entry)
        doc.running.runs.append(RunRecord(entryID: entry.id, run: run, shell: shell, origin: origin))
        return entry.id
    }

    private func live(_ sessions: [(String, [String])]) -> [BackupSession] {
        sessions.map { name, windows in
            BackupSession(name: name, path: "/home/\(name)", windows: windows.map { BackupWindow(name: $0, cwd: "/w/\($0)") })
        }
    }

    private func refreshed(_ doc: inout CommandBookDocument, _ sessions: [(String, [String])],
                           server: String = "1:100", at: Date? = nil) {
        if let next = doc.refreshedBackup(live: live(sessions), server: server, now: at ?? now) { doc.autoBackup = next }
    }

    @Test("Snapshot: session name, starting directory, windows and the commands running in them (in start order)")
    func snapshot() throws {
        var doc = CommandBookDocument()
        let late = addRun(&doc, "ngrok http 3000", session: "api", window: "tunnel", started: 20)
        let early = addRun(&doc, "pnpm dev", session: "api", window: "tunnel", started: 5)
        refreshed(&doc, [("api", ["tunnel", "shell"]), ("web", ["zsh"])])
        let backup = doc.autoBackup
        #expect(backup.server == "1:100")
        #expect(backup.updatedAt == now)
        #expect(backup.sessions.map(\.name) == ["api", "web"])
        #expect(backup.sessions[0].path == "/home/api")
        #expect(backup.sessions[0].windows.map(\.name) == ["tunnel", "shell"])
        #expect(backup.sessions[0].windows[0].commands == [early, late])
        #expect(backup.sessions[0].windows[1].commands.isEmpty)
        #expect(backup.sessions[0].windows[0].cwd == "/w/tunnel")
    }

    @Test("One entry is recorded only once; a same-named window goes to the first")
    func dedup() {
        var doc = CommandBookDocument()
        let id = addRun(&doc, "pnpm dev", session: "api", window: "w", started: 5)
        // // A second run of the same entry (in another session)
        let run = RunIdentity(pid: 999, startedAtSeconds: 6)
        doc.running.runs.append(RunRecord(entryID: id, run: run, shell: shell, origin: .tmux(session: "web", window: "w")))
        refreshed(&doc, [("api", ["w", "w"]), ("web", ["w"])])
        let windows = doc.autoBackup.sessions.flatMap(\.windows)
        #expect(windows.map(\.commands) == [[id], [], []])
    }

    @Test("Hidden and destructive ones don't go into the backup")
    func excludesHiddenAndDestructive() {
        var doc = CommandBookDocument()
        let kept = addRun(&doc, "pnpm dev", session: "api", window: "w", started: 1)
        let hidden = addRun(&doc, "tail -f log", session: "api", window: "w", started: 2)
        addRun(&doc, "rm -rf build", session: "api", window: "w", started: 3)
        doc.hidden = [hidden]
        refreshed(&doc, [("api", ["w"])])
        #expect(doc.autoBackup.sessions[0].windows[0].commands == [kept])
    }

    @Test("Content unchanged: no change (updatedAt doesn't move either, so nothing is written to disk)")
    func unchanged() {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["w"])])
        #expect(doc.refreshedBackup(live: live([("api", ["w"])]), server: "1:100", now: now.addingTimeInterval(60)) == nil)
    }

    @Test("No session at all right now: don't overwrite")
    func emptyDoesNotOverwrite() {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["w"])])
        #expect(doc.refreshedBackup(live: [], server: "1:100", now: now) == nil)
        #expect(doc.refreshedBackup(live: [], server: "2:200", now: now) == nil)
    }

    @Test("A session closed within the same server: deleted from the backup")
    func closedInSameServer() {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["w"]), ("web", ["w"])])
        refreshed(&doc, [("api", ["w"])])
        #expect(doc.autoBackup.sessions.map(\.name) == ["api"])
    }

    @Test("Server changed: earlier sessions are kept and marked carried; once a same-named one appears after restore it becomes ordinary again")
    func carriedAcrossServers() {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["w"]), ("web", ["a", "b"])])
        // // The new server is up, with only one newly created session
        refreshed(&doc, [("0", ["zsh"])], server: "2:200")
        #expect(doc.autoBackup.sessions.map(\.name) == ["0", "api", "web"])
        #expect(doc.autoBackup.sessions.map(\.carried) == [false, true, true])
        #expect(doc.autoBackup.sessions[2].windows.map(\.name) == ["a", "b"])
        // // Update again within the same new server: carried ones stay, and after the user closes "0" it is deleted
        refreshed(&doc, [("0", ["zsh"]), ("tmp", ["zsh"])], server: "2:200")
        refreshed(&doc, [("tmp", ["zsh"])], server: "2:200")
        #expect(doc.autoBackup.sessions.map(\.name) == ["tmp", "api", "web"])
        // // api was restored
        refreshed(&doc, [("tmp", ["zsh"]), ("api", ["w"])], server: "2:200")
        #expect(doc.autoBackup.sessions.map(\.name) == ["tmp", "api", "web"])
        #expect(doc.autoBackup.sessions.map(\.carried) == [false, false, true])
    }

    @Test("Clear: undoable; on undo, ones already recorded now aren't duplicated, and ones put back are marked carried")
    func clearAndUndo() throws {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["w"]), ("web", ["w"])])
        refreshed(&doc, [("0", ["zsh"])], server: "2:200")
        let cleared = doc.clearAutoBackup()
        let undo = try #require(cleared)
        #expect(doc.autoBackup.isEmpty && doc.autoBackup.server == nil)
        #expect(doc.clearAutoBackup() == nil, "Already empty")
        // // Next trigger after the clear: only record the current ones
        refreshed(&doc, [("0", ["zsh"])], server: "2:200")
        #expect(doc.autoBackup.sessions.map(\.name) == ["0"])
        doc.undo(undo)
        #expect(doc.autoBackup.sessions.map(\.name) == ["0", "api", "web"])
        #expect(doc.autoBackup.sessions.map(\.carried) == [false, true, true])
        doc.undo(undo)
        #expect(doc.autoBackup.sessions.count == 3, "Undo is idempotent")
        // // Ones put back won't be treated as "closed by the user" in the next update on the same server
        refreshed(&doc, [("0", ["zsh"])], server: "2:200")
        #expect(doc.autoBackup.sessions.map(\.name) == ["0", "api", "web"])
    }

    @Test("Restore planning: skip sessions whose name already exists; one row per command, and one shell row for a window without commands")
    func launchOffer() throws {
        var doc = CommandBookDocument()
        let dev = addRun(&doc, "pnpm dev", cwd: "/repo/api", session: "api", window: "server", started: 1)
        let hidden = addRun(&doc, "tail -f x", session: "api", window: "logs", started: 2)
        refreshed(&doc, [("api", ["server", "logs", "shell"]), ("web", ["zsh"])])
        doc.hidden = [hidden]
        doc.running.runs = []
        var ids = [UUID(), UUID(), UUID()].makeIterator()
        let result = try #require(doc.backupLaunchOffer(existing: ["web"], now: now.addingTimeInterval(7_200),
                                                        makeID: { ids.next()! }))
        let items = result.offer.items
        #expect(items.map(\.session) == ["api", "api", "api"])
        #expect(items.map(\.window) == ["server", "logs", "shell"])
        #expect(items[0].entryID == dev && items[0].command == "pnpm dev" && items[0].cwd == "/repo/api")
        #expect(items[1].isShellOnly, "A window whose commands are hidden opens only a shell")
        #expect(items[2].isShellOnly && items[2].cwd == "/w/shell")
        #expect(items.allSatisfy { $0.sessionPath == "/home/api" })
        #expect(result.running.isEmpty)
        #expect(result.offer.headline == "Restore sessions from the auto backup")
        #expect(result.offer.staleNote == "2 hours ago")
        #expect(doc.backupLaunchOffer(existing: ["api", "web"], now: now) == nil)
    }

    @Test("Restore planning: already-running commands are marked")
    func launchOfferMarksRunning() throws {
        var doc = CommandBookDocument()
        let dev = addRun(&doc, "pnpm dev", session: "api", window: "w")
        refreshed(&doc, [("api", ["w"])])
        let result = try #require(doc.backupLaunchOffer(existing: [], now: now))
        #expect(result.running == [dev])
    }
}

/// Keep not-yet-restored ones per window (spec §3 item 4): a same-named session being present doesn't mean all its original windows are back.
@Suite("Auto backup: kept per window")
struct AutoBackupWindowTests {
    let now = Date(timeIntervalSince1970: 1_789_900_000)

    private func live(_ sessions: [(String, [String])]) -> [BackupSession] {
        sessions.map { name, windows in
            BackupSession(name: name, path: "/home/\(name)", windows: windows.map { BackupWindow(name: $0, cwd: "/w/\($0)") })
        }
    }

    private func refreshed(_ doc: inout CommandBookDocument, _ sessions: [(String, [String])], server: String) {
        if let next = doc.refreshedBackup(live: live(sessions), server: server, now: now) { doc.autoBackup = next }
    }

    private func windows(_ doc: CommandBookDocument, _ name: String) -> [String] {
        doc.autoBackup.sessions.first { $0.name == name }?.windows.map(\.name) ?? []
    }

    @Test("Same names are matched by count: 3 zsh before, 1 now, keeps 2")
    func unmatchedCountsDuplicates() {
        let before = ["zsh", "vim", "zsh", "zsh"].map { BackupWindow(name: $0, cwd: "/") }
        let live = ["zsh"].map { BackupWindow(name: $0, cwd: "/") }
        #expect(CommandBookDocument.unmatched(before, against: live).map(\.name) == ["vim", "zsh", "zsh"])
    }

    @Test("tmux default name collision: the new server's 0 exists, and windows of the old 0 that it lacks are kept and restorable into it")
    func defaultNameCollision() {
        var doc = CommandBookDocument()
        refreshed(&doc, [("0", ["zsh", "server", "logs"])], server: "1:1")
        refreshed(&doc, [("0", ["zsh"])], server: "2:2")
        #expect(windows(doc, "0") == ["zsh", "server", "logs"])
        #expect(doc.autoBackup.sessions[0].windows.map(\.carried) == [false, true, true])
        let restorable = doc.restorableBackupSessions(existing: ["0"])
        #expect(restorable.map(\.name) == ["0"])
        #expect(restorable[0].windows.map(\.name) == ["server", "logs"])
        // // Update again within the same server: not-yet-restored ones are still kept
        refreshed(&doc, [("0", ["zsh"])], server: "2:2")
        #expect(windows(doc, "0") == ["zsh", "server", "logs"])
    }

    @Test("Only partly restored: the other windows stay; after a full restore carried disappears")
    func partialRestore() {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["main", "logs", "shell"])], server: "1:1")
        refreshed(&doc, [("fresh", ["zsh"])], server: "2:2")
        refreshed(&doc, [("fresh", ["zsh"]), ("api", ["main"])], server: "2:2")
        #expect(windows(doc, "api") == ["main", "logs", "shell"])
        #expect(doc.restorableBackupSessions(existing: ["fresh", "api"]).first?.windows.map(\.name) == ["logs", "shell"])
        refreshed(&doc, [("fresh", ["zsh"]), ("api", ["main", "logs", "shell"])], server: "2:2")
        #expect(doc.autoBackup.sessions.flatMap(\.windows).allSatisfy { !$0.carried })
        #expect(doc.restorableBackupSessions(existing: ["fresh", "api"]).isEmpty)
    }

    @Test("A window closed within the same server is deleted; a session with unrestored windows that gets closed keeps only those windows")
    func closingInSameServer() {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["a", "b"])], server: "1:1")
        refreshed(&doc, [("api", ["a"])], server: "1:1")
        #expect(windows(doc, "api") == ["a"])

        refreshed(&doc, [("0", ["zsh", "server"])], server: "1:1")
        refreshed(&doc, [("0", ["zsh"])], server: "2:2")       // new server: server stays as carried
        refreshed(&doc, [("other", ["zsh"])], server: "2:2")   // the user closed the new 0
        #expect(windows(doc, "0") == ["server"])
        #expect(doc.autoBackup.sessions.first { $0.name == "0" }?.carried == true)
    }

    @Test("Restore list: when a same-named session already exists only the missing windows are listed, into the existing session")
    func offerIntoExistingSession() throws {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["main", "logs"])], server: "1:1")
        refreshed(&doc, [("api", ["main"])], server: "2:2")
        let result = try #require(doc.backupLaunchOffer(existing: ["api"], now: now))
        #expect(result.offer.items.map(\.window) == ["logs"])
        #expect(result.offer.items.map(\.session) == ["api"])
    }

    @Test("Undo clear: when a same-named session has been recorded again, the windows it lacks are put back")
    func undoRestoresWindows() throws {
        var doc = CommandBookDocument()
        refreshed(&doc, [("api", ["main", "logs"])], server: "1:1")
        refreshed(&doc, [("api", ["main"])], server: "2:2")
        let cleared = doc.clearAutoBackup()
        let undo = try #require(cleared)
        refreshed(&doc, [("api", ["main"])], server: "2:2")
        doc.undo(undo)
        doc.undo(undo)
        #expect(windows(doc, "api") == ["main", "logs"])
        #expect(doc.autoBackup.sessions[0].windows.map(\.carried) == [false, true])
    }

    @Test("Old format (window without a carried field) is read as usual")
    func decodesWithoutCarried() throws {
        let json = #"{"name":"w","cwd":"/p","commands":[]}"#
        let window = try JSONDecoder().decode(BackupWindow.self, from: Data(json.utf8))
        #expect(!window.carried)
    }
}

/// Pure logic used by auto-restore (spec §5.0).
@Suite("Auto backup: auto-restore")
struct AutoRestoreLogicTests {
    let now = Date(timeIntervalSince1970: 1_789_900_000)

    private func document(_ sessions: [BackupSession], commands: [(String, Bool)] = []) -> (CommandBookDocument, [UUID]) {
        var doc = CommandBookDocument()
        var ids: [UUID] = []
        for (command, incomplete) in commands {
            let id = doc.addManual(command: command, cwd: "/p", title: nil, now: now)
            if incomplete, let index = doc.entries.firstIndex(where: { $0.id == id }) { doc.entries[index].needsCompletion = true }
            ids.append(id)
        }
        doc.autoBackup = SessionBackup(server: "1:1", updatedAt: now, sessions: sessions)
        return (doc, ids)
    }

    @Test("Auto-build only when the previous server had ≥ 2 sessions; carried ones don't count")
    func eligibility() {
        let one = [BackupSession(name: "a", path: "/", windows: [BackupWindow(name: "w", cwd: "/")])]
        #expect(!document(one).0.autoRestoreEligible)
        let two = one + [BackupSession(name: "b", path: "/", windows: [BackupWindow(name: "w", cwd: "/")])]
        #expect(document(two).0.autoRestoreEligible)
        let carried = one + [BackupSession(name: "b", path: "/", windows: [BackupWindow(name: "w", cwd: "/")], carried: true)]
        #expect(!document(carried).0.autoRestoreEligible)
    }

    @Test("Structure only: one shell row per window, using the window's own directory, no command")
    func structureOnly() {
        var (doc, ids) = document([], commands: [("pnpm dev", false)])
        doc.autoBackup.sessions = [BackupSession(name: "api", path: "/home", windows: [
            BackupWindow(name: "srv", cwd: "/w/srv", commands: [ids[0]]), BackupWindow(name: "logs", cwd: "/w/logs"),
        ])]
        let items = doc.backupRestoreItems(existing: [], includeCommands: false)
        #expect(items.map(\.window) == ["srv", "logs"])
        #expect(items.allSatisfy { $0.isShellOnly })
        #expect(items.map(\.cwd) == ["/w/srv", "/w/logs"])
        #expect(items.allSatisfy { $0.sessionPath == "/home" })
    }

    @Test("With commands, only directly runnable ones: commands needing completion are dropped, and their windows are still created as shells")
    func runnableOnly() {
        var (doc, ids) = document([], commands: [("pnpm dev", false), ("curl -H <redacted>", true)])
        doc.autoBackup.sessions = [BackupSession(name: "api", path: "/home", windows: [
            BackupWindow(name: "srv", cwd: "/w/srv", commands: [ids[0]]), BackupWindow(name: "tok", cwd: "/w/tok", commands: [ids[1]]),
        ])]
        let items = doc.backupRestoreItems(existing: [], includeCommands: true, runnableOnly: true)
        #expect(items.map(\.command) == ["pnpm dev", ""])
        #expect(items.map(\.window) == ["srv", "tok"])
    }
}
