import Foundation
import Testing
@testable import CommandBook

/// An older version: `laterKeys` are fields added after it, and after reading these fields should be empty.
struct LegacySchemaCase: Sendable, CustomTestStringConvertible {
    let version: Int
    let laterKeys: [String]
    let laterFieldsAreEmpty: @Sendable (CommandBookDocument) -> Bool
    var testDescription: String { "Version \(version)" }
}

/// A document that is written back and read out as is.
struct RoundTripCase: Sendable, CustomTestStringConvertible {
    let name: String
    let document: CommandBookDocument
    var testDescription: String { name }
}

extension RoundTripCase {
    static let t = Date(timeIntervalSince1970: 1_789_900_000)

    /// Fields added in version 2: manual source, title, edit time, never run, pinned.
    static func manualPinned() -> RoundTripCase {
        let t = Date(timeIntervalSince1970: 1_789_800_000)
        let key = ObservedKey(command: "make serve", cwd: "/Users/USER/p")
        let manual = CommandEntry(id: UUID(), command: "make serve", cwd: "/Users/USER/p", observed: key,
                                  origin: .manual, needsCompletion: false, firstSeenAt: t, lastSeenAt: t,
                                  runCount: 0, lastRun: nil, title: "本地服务", editedAt: t)
        return RoundTripCase(name: "manual source, title, edit time, never run, pinned",
                             document: CommandBookDocument(entries: [manual], pinned: [manual.id]))
    }

    /// Fields added in versions 3 / 4: hidden, rules, projects.
    static func hiddenRulesProjects() -> RoundTripCase {
        var document = CommandBookDocument.sample()
        let entryID = document.entries[0].id
        document.hidden = [entryID]
        document.hideRules = [HideRule(id: UUID(), kind: .program, value: "vim", createdAt: t)]
        document.projects = [CommandProject(id: UUID(), name: "全套",
                                            items: [ProjectItem(entryID: entryID, session: "api", window: "pnpm dev")],
                                            createdAt: t, updatedAt: t)]
        return RoundTripCase(name: "hidden, rules, projects", document: document)
    }

    /// autoBackup added in version 5; the session name contains `|` and carried is true, confirming the format doesn't swallow them.
    static func autoBackup() -> RoundTripCase {
        var document = CommandBookDocument.sample()
        document.autoBackup = SessionBackup(server: "42:1792338814", updatedAt: t,
                                            sessions: [BackupSession(name: "a|b", path: "/p", windows: [
                                                BackupWindow(name: "w", cwd: "/p/w", commands: [UUID()]),
                                            ], carried: true)])
        return RoundTripCase(name: "auto backup", document: document)
    }
}

/// schemaVersion goes up by 1 for each field added to the file format (spec §6.1): old files still load, new fields round-trip as is.
@Suite("Notebook file: reading old versions and round trip of each field")
struct SchemaUpgradeTests {
    let directory: URL
    var url: URL { directory.appendingPathComponent("CommandBook.json") }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// An old file is written by the current encoder, then the later-added fields are removed and the version set back — no hand-written JSON, so field names can't be misspelled.
    @Test("An old-version file loads as usual: later-added fields are empty, entries aren't lost, and the version is raised to the current one", arguments: [
        // // Slice 3 raised the format to 2, adding pinned.
        LegacySchemaCase(version: 1, laterKeys: ["pinned"]) { $0.pinned.isEmpty },
        // // 3 added hidden, rules, projects.
        LegacySchemaCase(version: 2, laterKeys: ["hidden", "projects", "hideRules"]) {
            $0.hidden.isEmpty && $0.projects.isEmpty && $0.hideRules.isEmpty
        },
        // // 5 added autoBackup: a version-4 file lacks this column, so the backup is empty.
        LegacySchemaCase(version: 4, laterKeys: ["autoBackup"]) { $0.autoBackup.isEmpty },
    ])
    func readsOlderVersion(_ legacy: LegacySchemaCase) throws {
        var object = try #require(try JSONSerialization.jsonObject(
            with: try CommandBookFile.encoder.encode(CommandBookDocument.sample())) as? [String: Any])
        object["schemaVersion"] = legacy.version
        for key in legacy.laterKeys { object.removeValue(forKey: key) }
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        guard case .loaded(let document) = try CommandBookFile(url: url).load() else {
            Issue.record("Should have loaded successfully")
            return
        }
        #expect(legacy.laterFieldsAreEmpty(document))
        #expect(document.entries.count == 1)
        #expect(document.schemaVersion == CommandBookDocument.currentSchemaVersion)
    }

    /// In slice 4 this field was called `scenes`; when the UI renamed it "project" the field was renamed too. Old files must not lose data because of that.
    @Test("scenes of version 3: read as projects, written back under the new key")
    func readsLegacyScenesKey() throws {
        let t = Date(timeIntervalSince1970: 1_789_900_000)
        var document = CommandBookDocument.sample()
        let entryID = try #require(document.entries.first?.id)
        document.projects = [CommandProject(id: UUID(), name: "全套",
                                            items: [ProjectItem(entryID: entryID, session: "api", window: "w")],
                                            createdAt: t, updatedAt: t)]
        var object = try #require(try JSONSerialization.jsonObject(
            with: try CommandBookFile.encoder.encode(document)) as? [String: Any])
        object["schemaVersion"] = 3
        object["scenes"] = object.removeValue(forKey: "projects")
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        let file = try CommandBookFile(url: url)
        guard case .loaded(let loaded) = file.load() else {
            Issue.record("Should have loaded successfully")
            return
        }
        #expect(loaded.projects.map(\.name) == ["全套"])
        try file.save(loaded)
        let written = try #require(try JSONSerialization.jsonObject(
            with: try Data(contentsOf: url)) as? [String: Any])
        #expect(written["projects"] != nil && written["scenes"] == nil)
    }

    @Test("Write then read, content unchanged", arguments: [
        // // Basic fields: external source, run records, boot time.
        RoundTripCase(name: "basic fields", document: .sample()),
        RoundTripCase.manualPinned(),
        RoundTripCase.hiddenRulesProjects(),
        RoundTripCase.autoBackup(),
    ])
    func roundTrips(_ roundTrip: RoundTripCase) throws {
        let file = try CommandBookFile(url: url)
        try file.save(roundTrip.document)
        #expect(file.load() == .loaded(roundTrip.document))
    }
}
