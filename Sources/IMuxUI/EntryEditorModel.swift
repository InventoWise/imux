import CommandBook
import Foundation
import Observation

/// The state of the edit / add sheet (spec §8.4), testable without opening a window.
@MainActor
@Observable
public final class EntryEditorModel: Identifiable {
    public enum Mode: Equatable, Sendable {
        case add
        case edit(UUID)
    }

    public nonisolated let id = UUID()
    public let mode: Mode
    public var command: String
    public var cwd: String
    /// The name field. When editing, it holds the name seen in the Runbook: one the user set, or one automatically inferred from the command
    /// (`CommandNaming`; owner feedback, 2026-10-22: "opening the edit box does not show this name either").
    public var title: String
    /// Multi-line note.
    public var note: String
    @ObservationIgnored private let initial: [String]
    @ObservationIgnored private let home: String
    /// The name automatically inferred from the command at open time. If on save the name still equals it (or equals the name inferred from the edited command), it is treated as the user not naming it,
    /// and not stored as a fixed name — otherwise merely opening and saving again would stop the name following the command forever.
    @ObservationIgnored private let initialAutoName: String

    public init(mode: Mode, command: String, cwd: String, title: String, note: String = "",
                home: String = NSHomeDirectory()) {
        self.mode = mode
        self.command = command
        self.cwd = cwd
        self.title = title
        self.note = note
        self.initial = [command, cwd, title, note]
        self.home = home
        self.initialAutoName = CommandNaming.displayName(command: command)
    }

    public static func adding(prefill: String, cwd: String) -> EntryEditorModel {
        EntryEditorModel(mode: .add, command: prefill, cwd: cwd, title: "")
    }

    public static func editing(_ entry: CommandEntry) -> EntryEditorModel {
        EntryEditorModel(mode: .edit(entry.id), command: entry.command, cwd: entry.cwd,
                         title: CommandNaming.displayName(for: entry), note: entry.note ?? "")
    }

    /// The gray placeholder in the field when the name is left empty: the name automatically inferred from the current command.
    public var autoName: String {
        command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : CommandNaming.displayName(command: command)
    }

    /// The name to save: nil when empty or equal to the automatically inferred name (stay automatic).
    public var titleToSave: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != autoName, trimmed != initialAutoName else { return nil }
        return trimmed
    }

    public var heading: String {
        mode == .add ? L10n.tr("Add Command", comment: "Command editor title") : L10n.tr("Edit Command", comment: "Command editor title")
    }
    /// There are unsaved changes: pressing Esc asks for confirmation before closing (spec §8.4).
    public var isDirty: Bool { [command, cwd, title, note] != initial }
    public var canSave: Bool { !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var needsCompletion: Bool { CommandBookDocument.containsPlaceholder(command) }
    public var canSaveAndRun: Bool { canSave && !needsCompletion }

    /// Blank means the home directory; `~` is expanded into an absolute path (spec §6.1: `cwd` stores an absolute path).
    public var normalizedCwd: String {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") { return home + String(trimmed.dropFirst()) }
        return trimmed
    }

    /// A nonexistent directory only warns and still allows saving: it may be on an unmounted volume (spec §8.4).
    public var directoryWarning: String? {
        guard !IMuxSession.isDirectory(normalizedCwd) else { return nil }
        return L10n.tr("Folder not found: \(normalizedCwd). You can still save it (it may be on an unmounted volume), but running it now will fail", comment: "Command editor warning")
    }

    /// The explanation under the field when "Save and Run" is unavailable (spec §8.4).
    public var runBlockedReason: String? {
        needsCompletion ? L10n.tr("The command still contains “\(SecretRedactor.placeholder)”. Fill it in before running.", comment: "Command editor warning") : nil
    }

    /// Write into the document and return the entry id; when the command is empty write nothing and return nil.
    @discardableResult
    public func save(into store: CommandBookStore, now: Date) -> UUID? {
        guard canSave else { return nil }
        let command = self.command, cwd = normalizedCwd, title = titleToSave, note = self.note
        switch mode {
        case .add:
            var created: UUID?
            store.update { created = $0.addManual(command: command, cwd: cwd, title: title, now: now, note: note) }
            return created
        case .edit(let id):
            store.update { $0.applyEdit(id: id, command: command, cwd: cwd, title: title, now: now, note: note) }
            return id
        }
    }
}
