import Foundation

public enum CommandBookLoadResult: Equatable {
    case loaded(CommandBookDocument)
    case missing
    /// Unreadable, moved to this path; start from an empty document.
    case quarantined(URL)
    /// Unreadable, but this instance is read-only (another instance holds the lock), so it isn't moved.
    case unreadable
    /// The file version is higher (an older iMux opening a newer file): read-only, no overwrite.
    case newerVersion(Int)
}

public enum CommandBookFileError: Error, Equatable {
    case readOnly
    case writeFailed(Int32)
}

/// Notebook file (spec §6.2): atomic replace, permission 0600, single-writer lock, corruption quarantine, version check.
/// **Never overwrite data that can't be read.**
public final class CommandBookFile {
    public let url: URL
    /// Whether the single-writer lock was obtained. Failing means another iMux instance is writing the same file.
    public let isWritable: Bool
    private let lockDescriptor: Int32

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let descriptor = open(url.path + ".lock", O_RDWR | O_CREAT, 0o600)
        if descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            lockDescriptor = descriptor
            isWritable = true
        } else {
            if descriptor >= 0 { close(descriptor) }
            lockDescriptor = -1
            isWritable = false
        }
    }

    deinit {
        if lockDescriptor >= 0 { close(lockDescriptor) }   // closing releases the flock
    }

    /// `~/Library/Application Support/iMux/CommandBook.json`; a non-default socket uses
    /// `CommandBook-<socket>.json`, so a dev instance can't touch real data.
    public static func defaultURL(socketName: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
            .appendingPathComponent("iMux", isDirectory: true)
        let name = socketName == "default" ? "CommandBook.json" : "CommandBook-\(socketName).json"
        return base.appendingPathComponent(name)
    }

    /// Timestamps are written as ISO 8601 without fractional seconds (spec appendix B).
    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public func load() -> CommandBookLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return quarantine() }
        // Read only the version number first: a file of a higher version isn't fully decoded, and certainly isn't treated as corrupt and moved away.
        struct Header: Decodable { let schemaVersion: Int }
        guard let header = try? Self.decoder.decode(Header.self, from: data) else { return quarantine() }
        if header.schemaVersion > CommandBookDocument.currentSchemaVersion {
            return .newerVersion(header.schemaVersion)
        }
        guard var document = try? Self.decoder.decode(CommandBookDocument.self, from: data) else {
            return quarantine()
        }
        // For older versions (e.g. 1 written in slice 1) missing fields were filled with defaults; written back at the current version.
        document.schemaVersion = CommandBookDocument.currentSchemaVersion
        // Duplicate entries written by older versions (the same command both collected and added manually) are merged here.
        document.mergeDuplicateEntries()
        document.dropDestructiveEntries()
        return .loaded(document)
    }

    /// Write a temp file (created as 0600), then atomically replace with `rename`. `rename` keeps the temp file's permissions.
    public func save(_ document: CommandBookDocument) throws {
        guard isWritable else { throw CommandBookFileError.readOnly }
        let data = try Self.encoder.encode(document)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CommandBookFileError.writeFailed(errno)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw CommandBookFileError.writeFailed(code)
        }
    }

    private func quarantine() -> CommandBookLoadResult {
        guard isWritable else { return .unreadable }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let destination = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt-\(formatter.string(from: Date()))")
        do {
            try FileManager.default.moveItem(at: url, to: destination)
            return .quarantined(destination)
        } catch {
            return .unreadable
        }
    }
}
