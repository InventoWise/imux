import Foundation

/// Per-session command history (spec 2026-10-24-imux-per-session-history-design): reads the files the shell hook writes.
///
/// The files are appended only by the hook (`docs/shell-integration.md`, "per-session command history"); iMux only reads, and additionally renames the files along when a session is renamed
/// in iMux. The location and session-name encoding must match the hook body character for character, otherwise this side cannot read what the other side wrote.
enum SessionHistory {
    struct Entry: Equatable, Sendable {
        let command: String
        let date: Date?
    }

    /// Number of entries shown when the panel is not searching, and the maximum number of matches shown when searching (owner decision, 2026-10-24).
    static let limit = 50
    private static let extensions = ["zsh_history", "bash_history"]
    /// Fallback for judging "the foreground is a shell" when there is no process table (tests, the collector not started).
    static let shells: Set<String> = ["zsh", "bash", "sh", "fish"]

    /// `~/Library/Application Support/iMux/History`; `IMUX_HISTORY_DIR` overrides this level (same convention as the hook, used by tests).
    static func root(environment: [String: String] = ProcessInfo.processInfo.environment,
                     home: String = NSHomeDirectory()) -> URL {
        if let override = environment["IMUX_HISTORY_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/iMux/History", isDirectory: true)
    }

    /// Session name -> file name stem: `%` becomes `%25`, `/` becomes `%2F` (replace `%` first, same order as the hook's `${${name//\%/%25}//\//%2F}`).
    static func fileStem(_ session: String) -> String {
        session.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
    }

    static func files(root: URL, socket: String, session: String) -> [URL] {
        let directory = root.appendingPathComponent(socket, isDirectory: true)
        return extensions.map { directory.appendingPathComponent("\(fileStem(session)).\($0)") }
    }

    /// All records of this session, newest first, keeping only the most recent occurrence of the same command. File absent = empty.
    static func load(root: URL, socket: String, session: String) -> [Entry] {
        let lists = files(root: root, socket: socket, session: session).map { url -> [Entry] in
            guard let data = try? Data(contentsOf: url) else { return [] }
            let text = String(decoding: data, as: UTF8.self)
            return url.pathExtension == "bash_history" ? parseBash(text) : parseZsh(text)
        }
        return merged(lists)
    }

    // MARK: - Parsing

    /// zsh extended history: `: <epoch>:<duration>;<command>`; a trailing backslash means the command continues on the next line (zsh's own multi-line form).
    /// A line without the prefix is taken as one command without a time (a half command cut in the middle of a multi-line command during trimming also lands here).
    static func parseZsh(_ text: String) -> [Entry] {
        var entries: [Entry] = []
        var pending: (command: String, date: Date?)?
        func flush() {
            if let pending, !pending.command.trimmingCharacters(in: .whitespaces).isEmpty {
                entries.append(Entry(command: pending.command, date: pending.date))
            }
            pending = nil
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if let current = pending, current.command.hasSuffix("\\") {
                pending = (String(current.command.dropLast()) + "\n" + line, current.date)
                continue
            }
            flush()
            guard !line.isEmpty else { continue }
            pending = extendedLine(line) ?? (line, nil)
        }
        flush()
        return entries
    }

    private static func extendedLine(_ line: String) -> (command: String, date: Date?)? {
        guard line.hasPrefix(": "), let colon = line.dropFirst(2).firstIndex(of: ":"),
              let semicolon = line[colon...].firstIndex(of: ";"),
              let epoch = TimeInterval(line[line.index(line.startIndex, offsetBy: 2)..<colon]),
              Int(line[line.index(after: colon)..<semicolon]) != nil else { return nil }
        return (String(line[line.index(after: semicolon)...]), Date(timeIntervalSince1970: epoch))
    }

    /// bash timestamped history: a `#<epoch>` line, then everything up to the next timestamp is one command (a multi-line command stays multi-line verbatim).
    /// Lines before the first timestamp (the old format without timestamps) are one command per line.
    static func parseBash(_ text: String) -> [Entry] {
        var entries: [Entry] = []
        var current: (lines: [String], date: Date)?
        func flush() {
            if let current, !current.lines.isEmpty {
                entries.append(Entry(command: current.lines.joined(separator: "\n"), date: current.date))
            }
            current = nil
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            if line.hasPrefix("#"), let epoch = TimeInterval(line.dropFirst()) {
                flush()
                current = ([], Date(timeIntervalSince1970: epoch))
            } else if current != nil {
                current?.lines.append(line)
            } else {
                entries.append(Entry(command: line, date: nil))
            }
        }
        flush()
        return entries
    }

    /// Files are merged by time (each file is already in append order; an entry without a time inherits the time of the one before it),
    /// then reversed: newest first, keeping only the most recent occurrence of the same command.
    static func merged(_ lists: [[Entry]]) -> [Entry] {
        var dated: [(entry: Entry, date: Date, order: Int)] = []
        for list in lists {
            var last = Date.distantPast
            for entry in list {
                last = entry.date ?? last
                dated.append((entry, last, dated.count))
            }
        }
        dated.sort { ($0.date, $0.order) < ($1.date, $1.order) }
        var seen = Set<String>()
        return dated.reversed().compactMap { seen.insert($0.entry.command).inserted ? $0.entry : nil }
    }

    // MARK: - Search

    /// Case-insensitive, every space-separated word must appear; empty query = the latest `limit` entries.
    static func search(_ entries: [Entry], query: String, limit: Int = SessionHistory.limit) -> [Entry] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return Array(entries.prefix(limit)) }
        return Array(entries.lazy.filter { entry in
            let command = entry.command.lowercased()
            return words.allSatisfy { command.contains($0) }
        }.prefix(limit))
    }

    /// How a row looks in the list: a multi-line command is joined into one line, with newlines written as ` ↵ `.
    static func singleLine(_ command: String) -> String {
        command.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: " ↵ ")
    }

    // MARK: - Rename

    /// After a session is renamed in iMux, rename its history along: if the target does not exist, just rename; if it exists (left by an older session with the same name), append and then delete the source file.
    /// Already-open shells write the new-name file from the next prompt on (the hook asks for the session name at every prompt).
    static func rename(root: URL, socket: String, from old: String, to new: String,
                       fileManager: FileManager = .default) {
        guard old != new else { return }
        for (source, target) in zip(files(root: root, socket: socket, session: old),
                                    files(root: root, socket: socket, session: new))
        where fileManager.fileExists(atPath: source.path) {
            if !fileManager.fileExists(atPath: target.path) {
                try? fileManager.moveItem(at: source, to: target)
            } else if let data = try? Data(contentsOf: source), let handle = try? FileHandle(forWritingTo: target) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? fileManager.removeItem(at: source)
            }
        }
    }
}
