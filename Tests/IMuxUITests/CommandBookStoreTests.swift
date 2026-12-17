import CommandBook
import Foundation
import Testing
@testable import IMuxUI

@Suite("command notebook store: debounced writes, read-only, corruption")
@MainActor
struct CommandBookStoreTests {
    let url: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("CommandBook.json")
    }

    @Test("only lastScanAt changed: write at most once every 5 minutes; any other change writes")
    func saveRule() {
        var saved = CommandBookDocument()
        saved.running.lastScanAt = Date(timeIntervalSince1970: 1_000)
        var current = saved
        #expect(!CommandBookStore.needsSave(saved: saved, current: current))
        current.running.lastScanAt = Date(timeIntervalSince1970: 1_060)
        #expect(!CommandBookStore.needsSave(saved: saved, current: current))
        current.running.lastScanAt = Date(timeIntervalSince1970: 1_300)
        #expect(CommandBookStore.needsSave(saved: saved, current: current))
        current = saved
        current.running.bootTime = Date(timeIntervalSince1970: 5)
        #expect(CommandBookStore.needsSave(saved: saved, current: current))
    }

    @Test("in memory only by default: changes take effect, no notice")
    func inMemory() {
        let store = CommandBookStore()
        store.update { $0.running.bootTime = Date(timeIntervalSince1970: 1) }
        #expect(store.document.running.bootTime == Date(timeIntervalSince1970: 1))
        #expect(store.problem == nil)
        #expect(!store.isReadOnly)
    }

    @Test("no disk write during debounce; flush writes immediately")
    func debounceThenFlush() throws {
        let store = CommandBookStore(file: try CommandBookFile(url: url), saveDelay: .seconds(60))
        store.update { $0.running.bootTime = Date(timeIntervalSince1970: 1_000) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        store.flush()
        let reader = try CommandBookFile(url: url)   // a read-only instance can read just the same
        guard case .loaded(let doc) = reader.load() else {
            Issue.record("The file should be readable after flush")
            return
        }
        #expect(doc.running.bootTime == Date(timeIntervalSince1970: 1_000))
    }

    @Test("unreadable file: moved aside and a persistent notice left")
    func corruptFile() throws {
        try Data("garbage".utf8).write(to: url)
        let store = CommandBookStore(file: try CommandBookFile(url: url))
        #expect(store.problem?.contains("was moved to") == true)
        #expect(store.document == CommandBookDocument())
    }

    @Test("second store on the same file: read-only, changes are not written to disk")
    func secondStoreIsReadOnly() throws {
        let owner = CommandBookStore(file: try CommandBookFile(url: url))
        owner.update { $0.running.bootTime = Date(timeIntervalSince1970: 1) }
        owner.flush()
        let second = CommandBookStore(file: try CommandBookFile(url: url))
        #expect(second.isReadOnly)
        #expect(second.problem?.contains("read-only") == true)
        second.update { $0.running.bootTime = Date(timeIntervalSince1970: 2) }
        second.flush()
        let reader = try CommandBookFile(url: url)
        guard case .loaded(let doc) = reader.load() else {
            Issue.record("Should be able to read the file the owner wrote")
            return
        }
        #expect(doc.running.bootTime == Date(timeIntervalSince1970: 1))
    }
}
