import CommandBook
import Foundation
import Observation

/// State of the project editor sheet (spec §8.4): project name, ordered entry list (move up / down is the keyboard substitute for dragging), removal,
/// and adding from existing entries (with search). Testable without opening a window.
@MainActor
@Observable
public final class ProjectEditorModel: Identifiable {
    public enum Mode: Equatable, Sendable {
        case create
        case edit(UUID)
    }

    public nonisolated let id = UUID()
    public let mode: Mode
    public var name: String
    public private(set) var items: [ProjectItem]
    /// Search of the "Add command" column.
    public var pickerQuery = ""
    @ObservationIgnored private let initialName: String
    @ObservationIgnored private let initialItems: [ProjectItem]
    @ObservationIgnored private let document: @MainActor () -> CommandBookDocument

    public init(mode: Mode, name: String, items: [ProjectItem],
                document: @escaping @MainActor () -> CommandBookDocument) {
        self.mode = mode
        self.name = name
        self.items = items
        self.initialName = name
        self.initialItems = items
        self.document = document
    }

    public static func creating(items: [ProjectItem],
                                document: @escaping @MainActor () -> CommandBookDocument) -> ProjectEditorModel {
        ProjectEditorModel(mode: .create, name: document().nextProjectName(), items: items, document: document)
    }

    public static func editing(_ project: CommandProject,
                               document: @escaping @MainActor () -> CommandBookDocument) -> ProjectEditorModel {
        ProjectEditorModel(mode: .edit(project.id), name: project.name, items: project.items, document: document)
    }

    public var heading: String {
        mode == .create ? L10n.tr("New Project", comment: "Project editor title") : L10n.tr("Edit Project", comment: "Project editor title")
    }
    /// An empty project is meaningless; saving is not allowed. Saving with an empty name uses the default name (new) or keeps the original name (edit).
    public var canSave: Bool { !items.isEmpty }
    public var isDirty: Bool { name != initialName || items != initialItems }

    public func move(at index: Int, by offset: Int) {
        let target = index + offset
        guard items.indices.contains(index), items.indices.contains(target) else { return }
        items.swapAt(index, target)
    }

    public func remove(at index: Int) {
        guard items.indices.contains(index) else { return }
        items.remove(at: index)
    }

    public func add(_ entryID: UUID) {
        guard !items.contains(where: { $0.entryID == entryID }),
              let item = document().projectItem(for: entryID) else { return }
        items.append(item)
    }

    /// Commands that can be added: not hidden, not yet in the project; filtered by search (command or directory), most recently seen first.
    public var candidates: [CommandEntry] {
        let doc = document()
        let needle = pickerQuery.trimmingCharacters(in: .whitespaces).lowercased()
        let taken = Set(items.map(\.entryID))
        return doc.entries
            .filter { !taken.contains($0.id) && !doc.isHidden($0.id) }
            .filter { needle.isEmpty || $0.command.lowercased().contains(needle) || $0.cwd.lowercased().contains(needle) }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    public func command(for item: ProjectItem) -> String {
        document().entry(id: item.entryID)?.command ?? L10n.tr("(This command is no longer in the command book)", comment: "Project editor row")
    }

    /// Which session this entry enters when launched (spec §7.2).
    public func destination(for item: ProjectItem) -> String {
        item.session.map { name in L10n.tr("Back to session “\(name)”", comment: "Project editor row target") }
            ?? L10n.tr("In a new session", comment: "Project editor row target")
    }

    @discardableResult
    public func save(into store: CommandBookStore, now: Date) -> UUID? {
        guard canSave else { return nil }
        let name = self.name, items = self.items
        switch mode {
        case .create:
            var created: UUID?
            store.update { created = $0.addProject(name: name, items: items, now: now) }
            return created
        case .edit(let id):
            store.update { $0.updateProject(id: id, name: name, items: items, now: now) }
            return id
        }
    }
}
