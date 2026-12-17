import CommandBook
import Foundation
import Observation

/// The command book's in-memory document; after a change it is debounced 1 second before hitting disk (spec §6.2).
///
/// By default memory only; only `main.swift` uses `persistent(socketName:)` to write to disk. So
/// tests are naturally isolated and never write into the user's real data.
/// It holds just one lifecycle: the debounced save task.
@MainActor
@Observable
public final class CommandBookStore {
    public private(set) var document: CommandBookDocument
    /// A problem that needs a permanent hint to the user: read-only, corruption moved aside, save failed. nil means everything is fine.
    public private(set) var problem: String?
    /// The current `problem` is a save failure: cleared when the next save succeeds. It used to be decided by the text prefix, which is unreliable once the text is localized.
    @ObservationIgnored private var saveFailed = false

    @ObservationIgnored private let file: CommandBookFile?
    @ObservationIgnored private let writable: Bool
    @ObservationIgnored private let saveDelay: Duration
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored private var lastSaved: CommandBookDocument

    /// Only when `lastScanAt` changes, write to disk at most once every 5 minutes (spec §6.1).
    nonisolated public static let heartbeat: TimeInterval = 300

    public init(file: CommandBookFile? = nil, saveDelay: Duration = .seconds(1)) {
        self.file = file
        self.saveDelay = saveDelay
        var document = CommandBookDocument()
        var problem: String?
        var writable = file?.isWritable ?? false
        if let file {
            switch file.load() {
            case .loaded(let loaded):
                document = loaded
            case .missing:
                break
            case .quarantined(let moved):
                problem = L10n.tr("The command book file couldn't be read. It was moved to \(moved.lastPathComponent) and a blank one was started.", comment: "Command book problem")
            case .unreadable:
                problem = L10n.tr("The command book file couldn't be read, and another iMux is using it; read-only here.", comment: "Command book problem")
            case .newerVersion(let version):
                writable = false
                problem = L10n.tr("The command book was written by a newer iMux (version \(version)); read-only here, and it won't be changed.", comment: "Command book problem")
            }
            if problem == nil, !file.isWritable {
                problem = L10n.tr("Another iMux is using the command book; read-only here.", comment: "Command book problem")
            }
        }
        self.document = document
        self.problem = problem
        self.writable = writable
        self.lastSaved = document
    }

    public var isReadOnly: Bool { file != nil && !writable }

    /// Production entry. When the file cannot be opened, fall back to memory only and leave a permanent hint, never silently dropping data.
    public static func persistent(socketName: String) -> CommandBookStore {
        do {
            return CommandBookStore(file: try CommandBookFile(
                url: CommandBookFile.defaultURL(socketName: socketName)))
        } catch {
            let store = CommandBookStore()
            store.problem = L10n.tr("The command book file couldn't be opened (\(error.localizedDescription)); this session keeps it in memory only.", comment: "Command book problem")
            return store
        }
    }

    public func update(_ transform: (inout CommandBookDocument) -> Void) {
        var next = document
        transform(&next)
        // @Observable notifies even when assigned an equal value, so compare before writing (measured on Swift 6.2.4, see the repo memory).
        guard next != document else { return }
        document = next
        if Self.needsSave(saved: lastSaved, current: next) { scheduleSave() }
    }

    /// Write to disk synchronously, called at exit.
    public func flush() {
        saveTask?.cancel()
        saveTask = nil
        if document != lastSaved { writeNow() }
    }

    public func clearProblem() { problem = nil }

    nonisolated static func needsSave(saved: CommandBookDocument, current: CommandBookDocument) -> Bool {
        var previous = saved
        var next = current
        previous.running.lastScanAt = nil
        next.running.lastScanAt = nil
        if previous != next { return true }
        guard let now = current.running.lastScanAt else { return false }
        guard let then = saved.running.lastScanAt else { return true }
        return now.timeIntervalSince(then) >= heartbeat
    }

    private func scheduleSave() {
        guard file != nil, writable else { return }
        saveGeneration += 1
        let generation = saveGeneration
        let delay = saveDelay
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            // There is a race between cancellation and sleep: a task that was already cancelled may still wake normally, so check the generation (same as AppModel.setNotice).
            guard let self, self.saveGeneration == generation else { return }
            self.writeNow()
        }
    }

    private func writeNow() {
        guard let file, writable else { return }
        do {
            try file.save(document)
            lastSaved = document
            if saveFailed { problem = nil; saveFailed = false }
        } catch {
            problem = L10n.tr("Command book save failed: \(String(describing: error)). The data is still in memory; it retries on the next change.", comment: "Command book problem")
            saveFailed = true
        }
    }
}
