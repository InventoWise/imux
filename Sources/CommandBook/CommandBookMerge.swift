import Foundation

/// Merges duplicate entries with the same observation key (done once when reading the file).
///
/// How duplicates arise: when a command **already collected by the collector** was added manually, the old `addManual` created a new entry directly, so the same command
/// had two entries. The collector finds the one created first by observation key (`ObservationLedger` takes the first hit), and the manual one
/// always had `runCount` 0, so the UI neither showed "running" for it nor avoided an extra row. The new `addManual` no longer creates a new one,
/// and this code cleans up duplicates already written to the file.
extension CommandBookDocument {
    /// Keeps the entry that **appeared first** (the one the collector recognizes) and merges the later ones into it:
    /// run counts are summed, times are unioned, user-edited text and names take priority, the pinned position follows the one that appeared first,
    /// and references in projects are redirected to the kept one.
    public mutating func mergeDuplicateEntries() {
        var keepByKey: [ObservedKey: UUID] = [:]
        var replacement: [UUID: UUID] = [:]   // merged-away id → kept id
        var merged: [CommandEntry] = []

        for entry in entries {
            guard let keptID = keepByKey[entry.observed],
                  let keptIndex = merged.firstIndex(where: { $0.id == keptID }) else {
                keepByKey[entry.observed] = entry.id
                merged.append(entry)
                continue
            }
            replacement[entry.id] = keptID
            var kept = merged[keptIndex]
            kept.runCount += entry.runCount
            kept.firstSeenAt = min(kept.firstSeenAt, entry.firstSeenAt)
            kept.lastSeenAt = max(kept.lastSeenAt, entry.lastSeenAt)
            // The user-edited one wins: both manual add and edit record `editedAt`.
            if let editedAt = entry.editedAt, editedAt > (kept.editedAt ?? .distantPast) {
                kept.command = entry.command
                kept.cwd = entry.cwd
                kept.needsCompletion = entry.needsCompletion
                kept.editedAt = editedAt
            }
            kept.title = kept.title ?? entry.title
            merged[keptIndex] = kept
        }

        guard !replacement.isEmpty else { return }
        entries = merged
        pinned = Self.remap(pinned, with: replacement)
        hidden = Self.remap(hidden, with: replacement)
        running.runs = running.runs.map { Self.remap($0, with: replacement) }
        running.lost = running.lost.map { Self.remap($0, with: replacement) }
        projects = projects.map { project in
            var project = project
            var seen = Set<UUID>()
            project.items = project.items.compactMap { item in
                let entryID = replacement[item.entryID] ?? item.entryID
                guard seen.insert(entryID).inserted else { return nil }
                return ProjectItem(entryID: entryID, session: item.session, window: item.window)
            }
            return project
        }
        // Commands in the auto backup are redirected the same way; one entry is kept only once in the first window (same rule as when the backup is generated).
        var backedUp = Set<UUID>()
        for s in autoBackup.sessions.indices {
            for w in autoBackup.sessions[s].windows.indices {
                autoBackup.sessions[s].windows[w].commands = autoBackup.sessions[s].windows[w].commands.compactMap {
                    let mapped = replacement[$0] ?? $0
                    return backedUp.insert(mapped).inserted ? mapped : nil
                }
            }
        }
    }

    /// Swap ids and de-duplicate, keeping the original order.
    private static func remap(_ ids: [UUID], with replacement: [UUID: UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.compactMap { id in
            let mapped = replacement[id] ?? id
            return seen.insert(mapped).inserted ? mapped : nil
        }
    }

    private static func remap(_ record: RunRecord, with replacement: [UUID: UUID]) -> RunRecord {
        guard let mapped = replacement[record.entryID] else { return record }
        var moved = RunRecord(entryID: mapped, run: record.run, shell: record.shell,
                              origin: record.session.map { .tmux(session: $0, window: record.window ?? "") }
                                  ?? .external(terminal: record.terminal))
        moved.missedScans = record.missedScans
        moved.lostAt = record.lostAt
        moved.lostReason = record.lostReason
        moved.lastSeenAt = record.lastSeenAt
        return moved
    }
}
