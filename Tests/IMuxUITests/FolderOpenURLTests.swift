import Foundation
import Testing
@testable import IMuxUI

/// URL rules for Finder "Open in iMux" and the two gates for enqueuing (spec 2026-10-26-imux-finder-open-design §3).
@Suite("Open in iMux: URL scheme")
@MainActor
struct FolderOpenURLTests {
    private let dirs: Set<String> = ["/u", "/u/p", "/u/p q", "/u/r"]
    private func isDir(_ path: String) -> Bool { dirs.contains(path) }

    @Test("encode then decode back: spaces, Chinese, # and & unchanged; multiple directories in one URL")
    func roundTrip() throws {
        let paths = ["/u/p q", "/u/项目 #1 & a=b"]
        let url = try #require(FolderOpenURL.make(paths: paths))
        #expect(url.scheme == "imux" && url.host == "open")
        #expect(FolderOpenURL.folders(from: url) { paths.contains($0) } == paths)
        #expect(FolderOpenURL.make(paths: []) == nil)
    }

    @Test("only imux://open?path=<absolute path> is accepted; nonexistent, relative paths and other hosts are skipped; duplicates count once")
    func rejects() {
        func parse(_ s: String) -> [String] { FolderOpenURL.folders(from: URL(string: s)!, isDirectory: isDir) }
        #expect(parse("imux://open?path=/u/p") == ["/u/p"])
        #expect(parse("IMUX://OPEN?path=/u/p") == ["/u/p"])
        #expect(parse("imux://run?path=/u/p").isEmpty)
        #expect(parse("https://open?path=/u/p").isEmpty)
        #expect(parse("imux://open?path=u/p&path=/nope&cmd=rm").isEmpty)
        #expect(parse("imux://open?path=/u/p/../r&path=/u/r&path=/u") == ["/u/r", "/u"], "normalize first, then judge, and deduplicate")
    }

    @Test("pointing at a file: open the directory it is in")
    func fileOpensParent() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("imux-open-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.txt")
        try Data().write(to: file)
        let url = try #require(FolderOpenURL.make(paths: [file.path]))
        #expect(FolderOpenURL.folders(from: url) == [root.standardizedFileURL.path])
    }

    @Test("multi-select: a file takes its directory, deduplicated by directory keeping order, at most 8, merged into one URL")
    func selection() throws {
        let items = ["/u/p", "/u/p/a.txt", "/u/r/b.txt", "/u/p q"].map { URL(fileURLWithPath: $0) }
        let url = try #require(FolderOpenURL.url(for: items) { isDir($0.path) })
        #expect(FolderOpenURL.folders(from: url, isDirectory: isDir) == ["/u/p", "/u/r", "/u/p q"])

        let many = (0..<20).map { URL(fileURLWithPath: "/d\($0)") }
        let capped = try #require(FolderOpenURL.url(for: many) { _ in true })
        #expect(FolderOpenURL.folders(from: capped) { _ in true }.count == FolderOpenURL.limit)
    }

    private func url(_ paths: [String]) -> URL { FolderOpenURL.make(paths: paths)! }

    @Test("confirm: only enqueued after the user clicks \"Open\"; never opens when no confirm dialog is wired")
    func confirmation() {
        let requests = FolderOpenRequests()
        requests.receive([url(["/tmp"])])
        #expect(requests.paths.isEmpty, "confirm not wired")

        var asked: [[String]] = []
        var answer = false
        requests.confirm = { (folders: [String]) -> Bool in asked.append(folders); return answer }
        requests.receive([url(["/tmp"])])
        #expect(requests.paths.isEmpty)
        answer = true
        requests.receive([url(["/tmp"])])
        #expect(requests.paths == [URL(fileURLWithPath: "/tmp").standardizedFileURL.path])
        #expect(asked.count == 2, "one question each time")
    }

    @Test("rate limit: at most 8 directories within 10 seconds (asked ones all count, cancelled ones too), recovers after the window")
    func rateLimit() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("imux-rate-\(UUID().uuidString)")
        let folders = (0..<10).map { root.appendingPathComponent("d\($0)").path }
        for folder in folders { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }

        let requests = FolderOpenRequests()
        var clock = Date(timeIntervalSince1970: 0)
        requests.now = { clock }
        var asked = 0
        requests.confirm = { (_: [String]) -> Bool in asked += 1; return true }
        for folder in folders.prefix(6) { requests.receive([url([folder])]) }
        requests.receive([url(Array(folders.suffix(4)))])   // only 2 slots left
        #expect(requests.paths.count == 8)
        requests.receive([url([folders[0]])])
        #expect(requests.paths.count == 8 && asked == 7, "no more dialogs when full")

        clock += FolderOpenRequests.window
        requests.receive([url([folders[9]])])
        #expect(requests.paths.count == 9)
    }

    @Test("the path shown in the confirm dialog cannot be forged: control / newline / bidi-override characters are not accepted; ~ only abbreviates the home directory itself and what is under it")
    func displaySafety() {
        func parse(_ path: String) -> [String] {
            FolderOpenURL.folders(from: FolderOpenURL.make(paths: [path])!) { _ in true }
        }
        #expect(parse("/u/a\nb").isEmpty)
        #expect(parse("/u/\u{202E}txt.exe").isEmpty)
        #expect(parse("/u/a\u{7}").isEmpty)
        #expect(parse("/u/项目 #1") == ["/u/项目 #1"])
        // The path itself is clean, but the directory name the symlink points to carries format characters: check once more after resolving.
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("imux-link-\(UUID().uuidString)")
        let target = root.appendingPathComponent("evil\u{202E}gpj")
        let link = root.appendingPathComponent("clean")
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(FolderOpenURL.folders(from: FolderOpenURL.make(paths: [link.path])!).isEmpty)
        #expect(FolderOpenURL.displayPath("/Users/a", home: "/Users/a") == "~")
        #expect(FolderOpenURL.displayPath("/Users/a/x", home: "/Users/a") == "~/x")
        #expect(FolderOpenURL.displayPath("/Users/aX/y", home: "/Users/a") == "/Users/aX/y")
    }
}
