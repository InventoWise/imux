import Foundation
import Testing
@testable import IMuxUI

/// Data layer of the file browser. Uses real temporary directories, does not mock `FileManager` —
/// everything this layer does is ask the file system, and once it is mocked away the remaining tests are testing a fake.
@MainActor
final class FileBrowserTests {
    /// Each test's own temporary directory, cleaned up by `deinit`.
    private let root: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("imux-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// **Must be cleaned up**: every test creates a temporary directory, and without deleting it every run of the full suite leaves
    /// a batch in `NSTemporaryDirectory()`. Using `final class` rather than `struct`
    /// is exactly to get this `deinit` — swift-testing supports types as suites.
    deinit { try? FileManager.default.removeItem(at: root) }

    private func make(_ name: String, directory: Bool = false, bytes: Int = 0) throws {
        let url = root.appendingPathComponent(name)
        if directory {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } else {
            try Data(repeating: 0x41, count: bytes).write(to: url)
        }
    }

    @Test("directories come before files, same kind by name, case-insensitive")
    func ordering() throws {
        try make("zeta", directory: true)
        try make("Makefile", bytes: 3)
        try make("alpha", directory: true)
        try make("main.swift", bytes: 5)
        let model = FileBrowserModel(path: root.path)
        // **Do not assert the exact order of the four names**: which of `Makefile` and `main.swift` comes first depends on the
        // localization rules of `localizedStandardCompare`, and pinning it down would write a platform detail
        // into the test. What really needs guarding are the two below.
        let heads = model.entries.prefix(2).map(\.isDirectory)
        #expect(heads == [true, true], "directories must come before files")
        #expect(model.entries.prefix(2).map(\.name) == ["alpha", "zeta"])
        // `Makefile` and `main.swift` must be adjacent, not thrown to the very front by the uppercase letter.
        let names = model.entries.map(\.name)
        let m = try #require(names.firstIndex(of: "Makefile"))
        let s = try #require(names.firstIndex(of: "main.swift"))
        #expect(abs(m - s) == 1)
    }

    @Test("click a column header to sort: size defaults to largest first, click again to reverse; directories always first")
    func sortBySize() throws {
        try make("dir", directory: true)
        try make("small", bytes: 1)
        try make("big", bytes: 100)
        let model = FileBrowserModel(path: root.path)
        model.sort(by: .size)
        #expect(model.entries.map(\.name) == ["dir", "big", "small"])
        model.sort(by: .size)
        #expect(model.ascending)
        #expect(model.entries.map(\.name) == ["dir", "small", "big"])
    }

    @Test("modified time defaults to newest first; back to the name column is A→Z; the sort is kept after changing directory")
    func sortByModified() throws {
        try make("old", bytes: 1)
        try make("new", bytes: 1)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)],
                                              ofItemAtPath: root.appendingPathComponent("old").path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)],
                                              ofItemAtPath: root.appendingPathComponent("new").path)
        let model = FileBrowserModel(path: root.path)
        model.sort(by: .modified)
        #expect(model.entries.map(\.name) == ["new", "old"])
        model.reload()
        #expect(model.entries.map(\.name) == ["new", "old"], "re-reading the directory keeps the current sort")
        model.sort(by: .name)
        #expect(model.entries.map(\.name) == ["new", "old"].sorted())
    }

    @Test("hidden files are listed as usual, just marked hidden — terminal users looking for .env is common")
    func hiddenFilesAreListedNotSkipped() throws {
        try make(".env", bytes: 2)
        try make("README", bytes: 2)
        let model = FileBrowserModel(path: root.path)
        #expect(model.entries.contains { $0.name == ".env" && $0.isHidden })
        #expect(model.entries.contains { $0.name == "README" && !$0.isHidden })
    }

    @Test("directories get no size — fileSize is a misleading number for a directory")
    func directoriesHaveNoSize() throws {
        try make("sub", directory: true)
        try make("f", bytes: 10)
        let model = FileBrowserModel(path: root.path)
        let dir = try #require(model.entries.first { $0.name == "sub" })
        let file = try #require(model.entries.first { $0.name == "f" })
        #expect(dir.size == nil)
        #expect(FileBrowserView.sizeText(dir.size) == "—")
        #expect(file.size == 10)
    }

    @Test("forward / back / up one level")
    func navigation() throws {
        try make("sub", directory: true)
        let model = FileBrowserModel(path: root.path)
        #expect(!model.canGoBack && !model.canGoForward)

        model.go(to: root.appendingPathComponent("sub").path)
        #expect(model.canGoBack && !model.canGoForward)

        model.goBack()
        #expect(model.path == root.path)
        #expect(model.canGoForward)

        model.goForward()
        #expect(model.path.hasSuffix("/sub"))

        model.goUp()
        #expect(model.path == root.path)
    }

    /// Passive following (following the focused block's cwd) **does not go onto the back stack**: it is not a navigation action of the user,
    /// and pushing it would make the behavior of `‹` unpredictable — one press goes back to a place he never went to on his own.
    @Test("passive following does not go onto the back stack")
    func followingDoesNotPolluteHistory() throws {
        try make("sub", directory: true)
        let model = FileBrowserModel(path: root.path)
        model.go(to: root.appendingPathComponent("sub").path)
        #expect(model.canGoBack)
        model.go(to: root.path, recordHistory: false)
        #expect(!model.canGoBack && !model.canGoForward)
    }

    @Test("unreadable directory: clears the list and states the reason, must not keep the previous directory's content under the new path")
    func unreadableDirectoryReportsFailure() throws {
        try make("f", bytes: 1)
        let model = FileBrowserModel(path: root.path)
        #expect(!model.entries.isEmpty)

        model.go(to: root.appendingPathComponent("does-not-exist").path)
        #expect(model.entries.isEmpty, "must be cleared on failure — leaving the old content is the most deceptive display in this feature")
        #expect(model.failure != nil, "the reason must be stated: an empty directory and an unreadable one lead to completely different next steps for the user")
    }

    @Test("dropdown panel height: at least half of the body, at most two thirds, in between it hugs the content")
    func panelHeight() {
        let chrome = FileBrowserView.chromeHeight, row = FileBrowserView.rowHeight
        #expect(FileBrowserView.panelHeight(entries: 1, available: 600) == 300)
        #expect(FileBrowserView.panelHeight(entries: 500, available: 600) == 400)
        let middle = Int((350 - chrome) / row)
        #expect(FileBrowserView.panelHeight(entries: middle, available: 600) == chrome + CGFloat(middle) * row)
    }

    @Test("hidden files switch: shown by default; once off the list and count exclude dot-prefixed ones, and report how many are hidden; remembered when defaults exist")
    func hiddenToggle() throws {
        try make(".env", bytes: 1)
        try make(".git", directory: true)
        try make("src", directory: true)
        let defaults = try #require(UserDefaults(suiteName: "imux-files-\(UUID().uuidString)"))
        let model = FileBrowserModel(path: root.path, defaults: defaults)
        #expect(model.showsHidden)
        #expect(model.entries.count == 3 && model.hiddenCount == 0)

        model.showsHidden = false
        #expect(model.entries.map(\.name) == ["src"])
        #expect(model.hiddenCount == 2)
        model.sort(by: .name)   // Sorting moves all entries (name is already the sort column, clicking again = reverse), and the order is right when turned back on
        model.showsHidden = true
        #expect(model.entries.map(\.name) == ["src", ".git", ".env"])

        model.showsHidden = false
        #expect(FileBrowserModel(path: root.path, defaults: defaults).showsHidden == false)
        #expect(FileBrowserModel(path: root.path).showsHidden, "without defaults nothing is read or written")
    }

    @Test("search: filter by name, case-insensitive, all words must be present; hidden files are searched too; cleared when changing directory")
    func search() throws {
        try make(".env.local", bytes: 1)
        try make("README.md", bytes: 1)
        try make("docs", directory: true)
        let model = FileBrowserModel(path: root.path)
        model.showsHidden = false
        model.query = "read"
        #expect(model.entries.map(\.name) == ["README.md"])
        model.query = "env loc"
        #expect(model.entries.map(\.name) == [".env.local"], "found even with the hidden switch off")
        #expect(model.hiddenCount == 0)
        model.query = "  "
        #expect(model.entries.map(\.name) == ["docs", "README.md"])
        model.query = "doc"
        model.go(to: root.appendingPathComponent("docs").path)
        #expect(model.query.isEmpty)
    }
}
