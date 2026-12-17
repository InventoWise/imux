import Foundation

/// The URL scheme of Finder's right-click "Open in iMux" (spec 2026-10-26-imux-finder-open-design):
/// the extension encodes the selected directories into `imux://open?path=…`, and the main app decodes them back.
///
/// **Depends only on Foundation**: the `swiftc` of the Finder extension (`Extensions/FinderOpen/`, not a SwiftPM target)
/// compiles this file straight in, so both sides use the same rules.
enum FolderOpenURL {
    static let scheme = "imux"
    static let host = "open"
    /// How many sessions to open at most at once: selecting a pile of folders is most likely a mistake.
    static let limit = 8

    /// Selected items → one URL (a right-click asks for confirmation only once): files take their containing directory, deduplicated by directory (keeping selection order),
    /// at most `limit`. `isDirectory` is asked of the filesystem by the caller (in the extension it is the URL Finder gives).
    static func url(for items: [URL], isDirectory: (URL) -> Bool) -> URL? {
        var seen = Set<String>()
        var paths: [String] = []
        for item in items where item.isFileURL {
            let folder = isDirectory(item) ? item : item.deletingLastPathComponent()
            let path = folder.standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            paths.append(path)
            if paths.count == limit { break }
        }
        return make(paths: paths)
    }

    static func make(paths: [String]) -> URL? {
        guard !paths.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = paths.map { URLQueryItem(name: "path", value: $0) }
        return components.url
    }

    /// Decode the directories to open (deduplicated, at most `limit`). Only `imux://open?path=<absolute path>[&path=…]` is recognized;
    /// paths that do not exist or are not absolute are skipped; one pointing at a file takes its containing directory. Any web page or program can initiate this scheme,
    /// so here only the path is decoded and no other parameter is accepted, and before opening the main app also asks the user to confirm (`FolderOpenRequests`).
    static func folders(from url: URL,
                        isDirectory: (String) -> Bool = FolderOpenURL.directoryExists) -> [String] {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == host,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return [] }
        var result: [String] = []
        for raw in items where raw.name == "path" {
            guard let value = raw.value, value.hasPrefix("/"), isDisplaySafe(value) else { continue }
            // Resolve symlinks: the confirmation dialog shows the directory the session will actually land in.
            let path = URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath().path
            let folder: String?
            if isDirectory(path) {
                folder = path
            } else {
                let parent = (path as NSString).deletingLastPathComponent
                folder = FileManager.default.fileExists(atPath: path) && isDirectory(parent) ? parent : nil
            }
            // After resolving symlinks and taking the containing directory, check again: the directory name a link points to may likewise carry format characters.
            if let folder, isDisplaySafe(folder), !result.contains(folder) { result.append(folder) }
            if result.count == limit { break }
        }
        return result
    }

    /// Paths containing control characters (newline etc.) or format characters (bidi override U+202E and the like) are not accepted: they can make the path shown in the confirmation dialog
    /// differ from the one actually opened. Normal directory names do not have these.
    static func isDisplaySafe(_ path: String) -> Bool {
        !path.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }
    }

    /// How it is written in the confirmation dialog: only the home directory itself or what is under it shrinks to `~` (`/Users/aX` does not count as under `/Users/a`).
    static func displayPath(_ path: String, home: String = NSHomeDirectory()) -> String {
        if path == home { return "~" }
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
    }

    static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
