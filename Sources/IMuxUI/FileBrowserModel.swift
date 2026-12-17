import Foundation
import Observation
import UniformTypeIdentifiers

/// The file browser's data layer (design spec view 4).
///
/// **Reads directories only and does no write operation** — no create, rename, delete or drag-and-drop. In the design spec this column's
/// only action is sending commands into the terminal (double-click the `.` row for cd, the context menu); changes to the filesystem
/// are left for the user to make in the terminal. One fewer entry that can delete files means one fewer whole class of things needing confirmation dialogs,
/// undo and permission handling.
@MainActor
@Observable
public final class FileBrowserModel {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let name: String
        public let isDirectory: Bool
        public let size: Int64?
        public let modified: Date?
        /// Text-type files (UTType conforming to `public.text`, including source, JSON, YAML); ones with no extension
        /// (`Makefile`, `.gitignore`, `.env`) count too — in a terminal these are almost all text.
        /// Decides whether the context menu offers the cat / nano group or only "Open with Default App".
        public var isText: Bool = false
        public var id: String { name }
        /// Starts with `.`. The whole row drops to 55% opacity by default — **shown but not emphasized**: terminal users looking for `.env`, `.git`
        /// is routine; the eye toggle in the title bar can hide them altogether (`showsHidden`).
        public var isHidden: Bool { name.hasPrefix(".") }
    }

    /// Column-header sorting (like Finder's list view): click a header to sort by that column, click the same column again to reverse.
    public enum SortKey: Sendable { case name, modified, size }
    public private(set) var sortKey: SortKey = .name
    public private(set) var ascending = true

    public private(set) var path: String
    /// All entries in the directory (including hidden files); the list shows `entries`.
    public private(set) var allEntries: [Entry] = []
    /// Show hidden files (title bar eye toggle, ⇧⌘., same as Finder; owner decision, 2026-10-26). Shown by default.
    /// When `defaults` exists it is persisted (UserDefaults `FileBrowserShowsHidden`) and stays the same next time it opens.
    public var showsHidden: Bool {
        didSet { defaults?.set(showsHidden, forKey: Self.showsHiddenKey) }
    }
    static let showsHiddenKey = "FileBrowserShowsHidden"
    @ObservationIgnored private let defaults: UserDefaults?

    /// The title bar search field: filters the current directory by name (case-insensitive; all space-separated words must appear). Cleared when the directory changes.
    /// **With a query, hidden files are searched too**: the hide toggle governs noise while browsing, and typing `.env` and finding nothing would only make people think it is not there.
    public var query = ""

    public var entries: [Entry] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return showsHidden ? allEntries : allEntries.filter { !$0.isHidden } }
        return allEntries.filter { entry in
            let name = entry.name.lowercased()
            return words.allSatisfy { name.contains($0) }
        }
    }
    /// The number hidden away: the bottom says "N more hidden" so it is not assumed the directory has only this much. Not counted while searching (a search includes hidden files anyway).
    public var hiddenCount: Int {
        guard !showsHidden, query.allSatisfy(\.isWhitespace) else { return 0 }
        return allEntries.count - entries.count
    }
    /// The reason listing the directory failed (permissions, path gone). **It must be shown** — an empty list can mean either
    /// "this directory is empty" or "I cannot read it", and the two lead to completely different next actions for the user.
    public private(set) var failure: String?

    /// The forward / back stacks. Same meaning as in a browser: `back` pushes the current one onto `forwardStack`.
    @ObservationIgnored private var backStack: [String] = []
    @ObservationIgnored private var forwardStack: [String] = []

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }
    public var canGoUp: Bool { path != "/" }

    public init(path: String, defaults: UserDefaults? = nil) {
        self.path = path
        self.defaults = defaults
        self.showsHidden = defaults?.object(forKey: Self.showsHiddenKey) as? Bool ?? true
        reload()
    }

    /// Switch to another directory (click into a subdirectory, or follow the focused block's cwd).
    /// - Parameter recordHistory: `false` is for passive following such as "follow the focused block" —
    ///   that is not a user navigation action, and pushing it onto the back stack would make `‹` behave unpredictably.
    public func go(to newPath: String, recordHistory: Bool = true) {
        guard newPath != path else { return }
        if recordHistory {
            backStack.append(path)
            forwardStack.removeAll()
        } else {
            backStack.removeAll()
            forwardStack.removeAll()
        }
        path = newPath
        query = ""
        reload()
    }

    public func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(path)
        path = previous
        query = ""
        reload()
    }

    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(path)
        path = next
        query = ""
        reload()
    }

    public func goUp() {
        guard canGoUp else { return }
        go(to: (path as NSString).deletingLastPathComponent)
    }

    public func reload() {
        do {
            let url = URL(fileURLWithPath: path)
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .contentTypeKey]
            let contents = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: keys,
                options: [])   // **Do not pass skipsHiddenFiles**: see `Entry.isHidden`
            allEntries = contents.map { item in
                let values = try? item.resourceValues(forKeys: Set(keys))
                let isDir = values?.isDirectory ?? false
                return Entry(name: item.lastPathComponent,
                             isDirectory: isDir,
                             // a directory's fileSize is meaningless, do not show a misleading number
                             size: isDir ? nil : values?.fileSize.map(Int64.init),
                             modified: values?.contentModificationDate,
                             isText: !isDir && Self.isText(name: item.lastPathComponent,
                                                           type: values?.contentType))
            }
            .sorted { Self.order($0, $1, by: sortKey, ascending: ascending) }
            failure = nil
        } catch {
            // On failure **clear the list and state the reason** — leaving the previous directory's content next to the new path
            // is the display in this feature that most easily fools people.
            allEntries = []
            failure = (error as NSError).localizedDescription
        }
    }

    static func isText(name: String, type: UTType?) -> Bool {
        if (name as NSString).pathExtension.isEmpty { return true }
        return type?.conforms(to: .text) ?? false
    }

    /// Click a column header: when switching to another column use that column's default direction (same as Finder: name A→Z, modified time newest first,
    /// size largest first); clicking the current column reverses. Only re-sorts existing entries, without re-reading the directory.
    public func sort(by key: SortKey) {
        if key == sortKey { ascending.toggle() } else { sortKey = key; ascending = key == .name }
        allEntries.sort { Self.order($0, $1, by: sortKey, ascending: ascending) }
    }

    /// Directories always first (in a terminal you look for directories more than files, so do not let files scatter them); within a kind compare by the sort column,
    /// finishing by name A→Z when equal or the value is missing, so the order is stable. Those with no date / size (directories give no size) go last.
    static func order(_ a: Entry, _ b: Entry, by key: SortKey, ascending: Bool) -> Bool {
        if a.isDirectory != b.isDirectory { return a.isDirectory }
        let primary: ComparisonResult
        switch key {
        case .name: primary = a.name.localizedStandardCompare(b.name)
        case .modified: primary = compare(a.modified, b.modified)
        case .size: primary = compare(a.size, b.size)
        }
        switch (primary, key) {
        case (.orderedSame, _): return order(a, b)
        case (_, .modified) where a.modified == nil || b.modified == nil: return b.modified == nil
        case (_, .size) where a.size == nil || b.size == nil: return b.size == nil
        default: return (primary == .orderedAscending) == ascending
        }
    }

    private static func compare<T: Comparable>(_ a: T?, _ b: T?) -> ComparisonResult {
        guard let a, let b else { return a == nil && b == nil ? .orderedSame : .orderedDescending }
        return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }

    /// Directories first, then by name. **Case-insensitive**: `Makefile` and `main.swift` sort together,
    /// whereas sorting by ASCII would throw everything starting with a capital to the front, unlike both Finder and `ls`.
    static func order(_ a: Entry, _ b: Entry) -> Bool {
        if a.isDirectory != b.isDirectory { return a.isDirectory }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }
}
