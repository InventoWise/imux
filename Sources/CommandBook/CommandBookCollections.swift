import Foundation

/// "Stop collecting" rule (spec §5.1 ③). Matching observations are not written into the document.
public struct HideRule: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// By program name, e.g. "stop collecting vim". Offered only for non-interpreters; pipelines match on the first member.
        case program
        /// By the whole command (ignoring the directory). Interpreters can only use this one, otherwise excluding node would also hide node server.js.
        case command
    }

    public let id: UUID
    public let kind: Kind
    public let value: String
    public let createdAt: Date

    public init(id: UUID, kind: Kind, value: String, createdAt: Date) {
        self.id = id; self.kind = kind; self.value = value; self.createdAt = createdAt
    }
}

/// One item in a project. A tmux source records the original session name (rebuilt under that name after a restart); external and manual sources are nil,
/// and one launch shares a single new session named by tmux (spec §7.2).
public struct ProjectItem: Codable, Equatable, Sendable {
    public let entryID: UUID
    public let session: String?
    public let window: String?

    public init(entryID: UUID, session: String?, window: String?) {
        self.entryID = entryID; self.session = session; self.window = window
    }
}

/// Project: a group of commands launched in order (the "scene" of spec §7.2; called a project in the UI, which is closer to what users say).
/// The type name has a `Command` prefix so it doesn't collide with SwiftUI's `Project` and the like.
public struct CommandProject: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var items: [ProjectItem]
    public let createdAt: Date
    public var updatedAt: Date

    public init(id: UUID, name: String, items: [ProjectItem], createdAt: Date, updatedAt: Date) {
        self.id = id; self.name = name; self.items = items
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

/// Undoable operations (spec §5.3, §8.5: hide, remove rule and delete project can all be undone, with no confirm dialog).
/// Each case carries everything needed to restore, so undo depends on no other state.
public enum CommandBookUndo: Equatable, Sendable {
    /// Hid one entry; if it was pinned before hiding, remembers its position in `pinned` so undo puts it back in place.
    case hide(entryID: UUID, pinnedIndex: Int?)
    case removeRule(HideRule, index: Int)
    case deleteProject(CommandProject, index: Int)
    /// Cleared the auto backup: undo puts the whole thing back.
    case clearAutoBackup(SessionBackup)
}
