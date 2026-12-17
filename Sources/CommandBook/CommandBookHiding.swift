import Foundation

/// Hiding and the "stop collecting" rule (spec §5.1 ③, §5.3). Pure functions; time and id are injected.
extension CommandBookDocument {
    public func isHidden(_ id: UUID) -> Bool { hidden.contains(id) }

    /// Hide: moves to "Hidden", recoverable, not deleted; runs are still recorded, but it stays out of the restart offer and the quick-launch list.
    /// Unpins if pinned (spec §5.3). Returns the info needed to undo; returns nil if already hidden or the entry doesn't exist.
    @discardableResult
    public mutating func hide(_ id: UUID) -> CommandBookUndo? {
        guard entry(id: id) != nil, !hidden.contains(id) else { return nil }
        let pinnedIndex = pinned.firstIndex(of: id)
        if let pinnedIndex { pinned.remove(at: pinnedIndex) }
        hidden.append(id)
        return .hide(entryID: id, pinnedIndex: pinnedIndex)
    }

    public mutating func unhide(_ id: UUID) {
        hidden.removeAll { $0 == id }
    }

    /// Adds a rule; if the same rule exists it isn't added again and nil is returned.
    @discardableResult
    public mutating func addRule(_ kind: HideRule.Kind, value: String, now: Date,
                                 makeID: () -> UUID = UUID.init) -> UUID? {
        guard !hideRules.contains(where: { $0.kind == kind && $0.value == value }) else { return nil }
        let rule = HideRule(id: makeID(), kind: kind, value: value, createdAt: now)
        hideRules.append(rule)
        return rule.id
    }

    /// Remove a rule. Run records not written to the document while the rule was in effect can't be recovered (spec §5.1); undo only puts the rule itself back.
    @discardableResult
    public mutating func removeRule(_ id: UUID) -> CommandBookUndo? {
        guard let index = hideRules.firstIndex(where: { $0.id == id }) else { return nil }
        let rule = hideRules.remove(at: index)
        return .removeRule(rule, index: index)
    }

    public func matchesRule(command: String) -> Bool {
        hideRules.contains { $0.matches(command: command) }
    }
}

extension HideRule {
    /// Program name: last path component of the first word, quotes stripped. Pipelines use the first member (spec §5.1).
    public static func program(of command: String) -> String {
        let first = command.split(separator: " ", maxSplits: 1).first.map(String.init) ?? command
        let unquoted = first.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return (unquoted as NSString).lastPathComponent
    }

    public func matches(command: String) -> Bool {
        switch kind {
        case .program: HideRule.program(of: command) == value
        case .command: command == value
        }
    }

    /// Which kind of "stop collecting" the row menu offers: interpreters can only use the whole command, otherwise excluding node would also hide node server.js.
    public static func suggestion(for command: String) -> (kind: Kind, value: String) {
        let program = program(of: command)
        return CommandNormalizer.interpreters.contains(program) ? (.command, command) : (.program, program)
    }

    /// Wording in the menu and the rule list.
    public var label: String {
        switch kind {
        case .program: L10n.tr("Stop collecting \(value)", comment: "Hide rule label; argument is a program name")
        case .command: L10n.tr("Stop collecting this command: \(value)", comment: "Hide rule label")
        }
    }
}
