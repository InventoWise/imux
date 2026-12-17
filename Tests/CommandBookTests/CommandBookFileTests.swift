import Foundation
import Testing
@testable import CommandBook

extension CommandBookDocument {
    /// Times are whole seconds: ISO 8601 has no fractional seconds, so they must be strictly equal after a round trip.
    static func sample() -> CommandBookDocument {
        let t = Date(timeIntervalSince1970: 1_789_700_000)
        let run = RunIdentity(pid: 98107, startedAtSeconds: 1_789_690_000)
        let shell = RunIdentity(pid: 98000, startedAtSeconds: 1_789_680_000)
        let key = ObservedKey(command: "pnpm dev", cwd: "/Users/USER/p/api")
        let entry = CommandEntry(id: UUID(uuidString: "6F1C0000-0000-0000-0000-000000000001")!,
                                 command: "pnpm dev", cwd: key.cwd, observed: key,
                                 origin: .external(terminal: "Wave"), needsCompletion: false,
                                 firstSeenAt: t, lastSeenAt: t, runCount: 1, lastRun: run)
        var state = RunningState()
        state.updatedAt = t
        state.lastScanAt = t
        state.bootTime = Date(timeIntervalSince1970: 1_788_319_716)
        state.runs = [RunRecord(entryID: entry.id, run: run, shell: shell, origin: entry.origin)]
        return CommandBookDocument(entries: [entry], running: state)
    }
}

@Suite("Notebook file: atomic write, permissions, lock, corruption and version")
struct CommandBookFileTests {
    let directory: URL
    var url: URL { directory.appendingPathComponent("CommandBook.json") }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @Test("File doesn't exist: missing")
    func missing() throws {
        #expect(try CommandBookFile(url: url).load() == .missing)
    }

    /// For the round trip see "write then read, content unchanged" in SchemaUpgradeTests.
    @Test("The written file's permission is 0600")
    func permissions() throws {
        let file = try CommandBookFile(url: url)
        try file.save(.sample())
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test("Source is written as a kind field per the spec")
    func originEncodesKind() throws {
        let data = try CommandBookFile.encoder.encode(CommandBookDocument.sample())
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""kind" : "external""#))
        #expect(text.contains(#""terminal" : "Wave""#))
    }

    @Test("The second instance on the same file is read-only and writes are refused; after the first releases, the lock can be taken again")
    func singleWriter() throws {
        var first: CommandBookFile? = try CommandBookFile(url: url)
        let second = try CommandBookFile(url: url)
        #expect(first?.isWritable == true)
        #expect(!second.isWritable)
        #expect(throws: CommandBookFileError.readOnly) { try second.save(.sample()) }
        first = nil
        #expect(try CommandBookFile(url: url).isWritable)
    }

    @Test("An unreadable file is moved aside, not overwritten")
    func quarantinesCorruptFile() throws {
        try Data("not json".utf8).write(to: url)
        let result = try CommandBookFile(url: url).load()
        guard case .quarantined(let moved) = result else {
            Issue.record("Should have moved aside, got \(result)")
            return
        }
        #expect(try String(contentsOf: moved, encoding: .utf8) == "not json")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A read-only instance meeting an unreadable file: doesn't move it")
    func readOnlyDoesNotQuarantine() throws {
        try Data("not json".utf8).write(to: url)
        let owner = try CommandBookFile(url: url)
        #expect(try CommandBookFile(url: url).load() == .unreadable)
        #expect(FileManager.default.fileExists(atPath: url.path))
        _ = owner
    }

    /// An older iMux (say one that only knows up to 4) reading 5: opens read-only and doesn't overwrite in the old format — otherwise columns it doesn't know (such as `autoBackup`) would be silently lost.
    @Test("A file written by a higher version: read-only, left untouched")
    func newerVersionIsLeftAlone() throws {
        let version = CommandBookDocument.currentSchemaVersion + 1
        let newer = #"{"schemaVersion": \#(version), "entries": [], "somethingNew": true}"#
        try Data(newer.utf8).write(to: url)
        #expect(try CommandBookFile(url: url).load() == .newerVersion(version))
        #expect(try String(contentsOf: url, encoding: .utf8) == newer)
    }

    @Test("Default location: the default socket uses CommandBook.json, others carry the socket name")
    func defaultURLs() throws {
        #expect(try CommandBookFile.defaultURL(socketName: "default").lastPathComponent == "CommandBook.json")
        #expect(try CommandBookFile.defaultURL(socketName: "imux-dev").lastPathComponent
                == "CommandBook-imux-dev.json")
    }
}
