import Foundation

/// The user's changes to the notebook (spec §5.2, §8.4): pin, reorder, add manually, edit. Pure functions; time and id are injected.
extension CommandBookDocument {
    public func isPinned(_ id: UUID) -> Bool { pinned.contains(id) }

    /// Pin appends to the end; calling again unpins. `pinned` is the only record of "is pinned" (spec §6.1).
    public mutating func togglePin(_ id: UUID) {
        guard entry(id: id) != nil else { return }
        if let index = pinned.firstIndex(of: id) { pinned.remove(at: index) } else { pinned.append(id) }
    }

    /// "Move up" / "Move down": keyboard alternative to drag-reordering (spec §5.2). Does nothing when out of bounds.
    public mutating func movePinned(_ id: UUID, by offset: Int) {
        guard let index = pinned.firstIndex(of: id) else { return }
        let target = index + offset
        guard pinned.indices.contains(target) else { return }
        pinned.swapAt(index, target)
    }

    /// Manual add, auto-pinned (spec §5.2: entries the user changed are pinned automatically).
    ///
    /// The observation key takes the user's command and directory directly: when the same command is later actually observed, the observation key matches and claims this entry,
    /// so no duplicate appears. spec §6.3 step 2 says "the observation key starts empty and is claimed by command + cwd";
    /// using the same key here achieves the same effect, so `ObservationLedger` needs no extra branch.
    ///
    /// **If the same command already exists, don't create a new one; pin the existing one**: otherwise the same command would appear twice in the notebook, the collector would only update
    /// the one created first, and the manual one would never show "running" (this is exactly what manual acceptance hit on 2026-09-19).
    @discardableResult
    public mutating func addManual(command: String, cwd: String, title: String?, now: Date, note: String? = nil,
                                   makeID: () -> UUID = UUID.init) -> UUID {
        let text = Self.trimmed(command)
        let key = ObservedKey(command: text, cwd: cwd)
        if let existing = entries.first(where: { $0.observed == key }) {
            applyEdit(id: existing.id, command: text, cwd: cwd,
                      title: Self.normalizedTitle(title) ?? existing.title, now: now,
                      note: Self.normalizedNote(note) ?? existing.note ?? "")
            return existing.id
        }
        let entry = CommandEntry(
            id: makeID(), command: text, cwd: cwd, observed: ObservedKey(command: text, cwd: cwd),
            origin: .manual, needsCompletion: Self.containsPlaceholder(text),
            firstSeenAt: now, lastSeenAt: now, runCount: 0, lastRun: nil,
            title: Self.normalizedTitle(title), editedAt: now, note: Self.normalizedNote(note))
        entries.append(entry)
        pinned.append(entry.id)
        return entry.id
    }

    /// Edit: change command, directory, name, note; records the edit time and auto-pins once (spec §5.2).
    /// `note == nil` leaves the note alone; passing an empty string clears it.
    ///
    /// Entries that have been observed keep their original observation key, so the next observation still matches and no duplicate appears (spec §6.3 step 5).
    /// For entries never observed (`runCount == 0`, added manually and not run yet) the observation key changes with the edit, otherwise it could never be claimed.
    public mutating func applyEdit(id: UUID, command: String, cwd: String, title: String?, now: Date,
                                   note: String? = nil) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        var entry = entries[index]
        entry.command = Self.trimmed(command)
        entry.cwd = cwd
        entry.title = Self.normalizedTitle(title)
        if let note { entry.note = Self.normalizedNote(note) }
        entry.needsCompletion = Self.containsPlaceholder(entry.command)
        entry.editedAt = now
        if entry.runCount == 0 { entry.observed = ObservedKey(command: entry.command, cwd: cwd) }
        entries[index] = entry
        if !pinned.contains(id) { pinned.append(id) }
    }

    /// A command that still has redaction placeholders can't be launched (spec §10).
    public static func containsPlaceholder(_ command: String) -> Bool {
        command.contains(SecretRedactor.placeholder)
    }

    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A note only has leading/trailing blank lines and whitespace stripped; line breaks in the middle are kept as is.
    static func normalizedNote(_ note: String?) -> String? {
        guard let note = note.map(trimmed), !note.isEmpty else { return nil }
        return note
    }

    static func normalizedTitle(_ title: String?) -> String? {
        guard let title = title.map(trimmed), !title.isEmpty else { return nil }
        return title
    }
}
