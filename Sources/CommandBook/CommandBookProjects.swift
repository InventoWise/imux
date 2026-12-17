import Foundation

/// Projects (spec §7.2): add, delete, edit, generate from "running", turn into a launch list. Pure functions; time and id are injected.
extension CommandBookDocument {
    public func project(id: UUID) -> CommandProject? { projects.first { $0.id == id } }

    /// How an entry looks when put into a project: a tmux source returns to its original session and window;
    /// the rest share one new session named by tmux for the same launch (spec §7.2).
    public func projectItem(for entryID: UUID) -> ProjectItem? {
        guard let entry = entry(id: entryID) else { return nil }
        if case .tmux(let session, let window) = entry.origin {
            return ProjectItem(entryID: entryID, session: session, window: window)
        }
        return ProjectItem(entryID: entryID, session: nil, window: nil)
    }

    /// "Save running as a project": one item per running entry, in the order they started; hidden ones don't count.
    /// session / window are taken from where this run is.
    public func runningProjectItems() -> [ProjectItem] {
        var seen = Set<UUID>()
        return running.activeRuns
            .sorted { $0.run.startedAt < $1.run.startedAt }
            .filter { !isHidden($0.entryID) && entry(id: $0.entryID) != nil && seen.insert($0.entryID).inserted }
            .map { ProjectItem(entryID: $0.entryID, session: $0.session, window: $0.window) }
    }

    /// The default name follows the display language ("Project 1" in English, localized in zh-Hans); duplicate checks only look at names in the same language.
    static func defaultProjectName(_ number: Int) -> String {
        L10n.tr("Project \(number)", comment: "Default project name")
    }

    /// "Project N", where N is the smallest positive integer not clashing with an existing name.
    public func nextProjectName() -> String {
        let names = Set(projects.map(\.name))
        var number = 1
        while names.contains(Self.defaultProjectName(number)) { number += 1 }
        return Self.defaultProjectName(number)
    }

    @discardableResult
    public mutating func addProject(name: String, items: [ProjectItem], now: Date,
                                  makeID: () -> UUID = UUID.init) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = CommandProject(id: makeID(), name: trimmed.isEmpty ? nextProjectName() : trimmed,
                                 items: items, createdAt: now, updatedAt: now)
        projects.append(project)
        return project.id
    }

    /// Edit. A cleared name keeps the original name, so a project never becomes a nameless row.
    public mutating func updateProject(id: UUID, name: String, items: [ProjectItem], now: Date) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { projects[index].name = trimmed }
        projects[index].items = items
        projects[index].updatedAt = now
    }

    /// Delete, returning undo info (spec §8.5: undoable, no confirm dialog).
    @discardableResult
    public mutating func deleteProject(_ id: UUID) -> CommandBookUndo? {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return nil }
        let project = projects.remove(at: index)
        return .deleteProject(project, index: index)
    }

    /// Row menu "Add to Project ▸". Entries already in it aren't added twice.
    public mutating func addToProject(_ projectID: UUID, entryID: UUID, now: Date) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }),
              !projects[index].items.contains(where: { $0.entryID == entryID }),
              let item = projectItem(for: entryID) else { return }
        projects[index].items.append(item)
        projects[index].updatedAt = now
    }

    /// Row menu "Remove from "X"".
    public mutating func removeFromProject(_ projectID: UUID, entryID: UUID, now: Date) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }),
              projects[index].items.contains(where: { $0.entryID == entryID }) else { return }
        projects[index].items.removeAll { $0.entryID == entryID }
        projects[index].updatedAt = now
    }

    /// Project → launch list (spec §7.2). Entries no longer present are skipped; ones already running go into `running`, and the launch sheet shows
    /// "Already running, skipped" and they can't be ticked. Returns nil when nothing is launchable.
    public func launchOffer(for projectID: UUID) -> (offer: RestartOffer, running: Set<UUID>)? {
        guard let project = project(id: projectID) else { return nil }
        let items = project.items.compactMap { item -> RestartOffer.Item? in
            guard let entry = entry(id: item.entryID) else { return nil }
            return RestartOffer.Item(entryID: entry.id, command: entry.command, cwd: entry.cwd,
                                     session: item.session, window: item.window ?? entry.title,
                                     needsCompletion: entry.needsCompletion, title: entry.title)
        }
        guard !items.isEmpty else { return nil }
        let runningIDs = running.activeEntryIDs.intersection(items.map(\.entryID))
        let offer = RestartOffer(items: items, headline: L10n.tr("Start project “\(project.name)”", comment: "Launch sheet title"), staleNote: nil,
                                 newestLossAt: project.updatedAt)
        return (offer, runningIDs)
    }
}
