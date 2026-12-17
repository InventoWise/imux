import Foundation

/// Undo (spec §5.3, §8.5). Each step does only its own inverse and is idempotent: pressing ⌘Z twice for the same step
/// doesn't put things back twice. If the entry or position is gone, put back as best as possible (an out-of-bounds position goes to the end).
extension CommandBookDocument {
    public mutating func undo(_ action: CommandBookUndo) {
        switch action {
        case .hide(let id, let pinnedIndex):
            hidden.removeAll { $0 == id }
            if let pinnedIndex, entry(id: id) != nil, !pinned.contains(id) {
                pinned.insert(id, at: min(pinnedIndex, pinned.count))
            }
        case .removeRule(let rule, let index):
            guard !hideRules.contains(where: { $0.id == rule.id }) else { return }
            hideRules.insert(rule, at: min(index, hideRules.count))
        case .deleteProject(let project, let index):
            guard !projects.contains(where: { $0.id == project.id }) else { return }
            projects.insert(project, at: min(index, projects.count))
        case .clearAutoBackup(let backup):
            // After a clear the current sessions have most likely been recorded again (the next trigger will): only add back sessions and windows not present now,
            // marked `carried` — otherwise the next update on the same server would treat them as "closed by the user" and delete them. Idempotent.
            guard !autoBackup.isEmpty else { autoBackup = backup; return }
            for old in backup.sessions {
                if let index = autoBackup.sessions.firstIndex(where: { $0.name == old.name }) {
                    autoBackup.sessions[index].windows += Self.unmatched(old.windows, against: autoBackup.sessions[index].windows)
                        .map { Self.markedCarried($0) }
                } else {
                    var session = old
                    session.carried = true
                    autoBackup.sessions.append(session)
                }
            }
        }
    }
}
