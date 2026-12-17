import CommandBook
import Foundation
import Observation

/// State of the launch panel (spec §8.4), testable without opening a window. Before a batch launch, let the user see the list first.
///
/// Each row carries its own "Launch / Ignore" (owner decision, 2026-10-17), no more checkboxes: checkbox + one bottom button is two steps,
/// per-row buttons are one step and can also start just one. "Launch all" appears only when two or more can still launch:
/// after a restart you usually need to bring several services up together and a project launch is "the whole set" by nature, so clicking one by one is N times; with one left it duplicates the in-row button.
@MainActor
@Observable
public final class LaunchSheetModel: Identifiable {
    public struct Group: Identifiable, Equatable {
        public let id: String
        public let title: String
        public let items: [RestartOffer.Item]
    }

    public nonisolated let id = UUID()
    public let offer: RestartOffer
    public let groups: [Group]
    /// Items already running: shown as "Already running", cannot launch (spec §7.2). A restart proposal has none of these (the proposal already
    /// subtracted the running ones); a project launch does.
    public let alreadyRunning: Set<UUID>
    public private(set) var outcomes: [UUID: LaunchOutcome] = [:]
    /// Items being launched (spinner in the row). Only one batch at a time: new session names are deduplicated against existing ones, and concurrency would collide on names.
    public private(set) var launching: Set<UUID> = []
    /// Items ignored in this panel (row disappears). A restart proposal also removes them from the lost list via `onIgnore`, so the sidebar card's count drops too.
    public private(set) var ignored: Set<UUID> = []
    private let onIgnore: ((UUID) -> Void)?
    /// Report once per finished batch: the coordinator records "just launched" from it (`RecentLaunches`), so other entry points do not start a second copy before the scan recognizes it.
    private let onLaunched: (([UUID: LaunchOutcome]) -> Void)?

    public init(offer: RestartOffer, existingSessions: Set<String>, alreadyRunning: Set<UUID> = [],
                onIgnore: ((UUID) -> Void)? = nil, onLaunched: (([UUID: LaunchOutcome]) -> Void)? = nil) {
        self.offer = offer
        self.alreadyRunning = alreadyRunning
        self.onIgnore = onIgnore
        self.onLaunched = onLaunched
        self.groups = Self.group(offer.items, existingSessions: existingSessions)
    }

    public var isLaunching: Bool { !launching.isEmpty }

    /// Groups after removing ignored items; empty groups are not shown.
    public var visibleGroups: [Group] {
        groups.compactMap { group in
            let items = group.items.filter { !ignored.contains($0.entryID) }
            return items.isEmpty ? nil : Group(id: group.id, title: group.title, items: items)
        }
    }

    /// Still launchable: no completion needed, not running, not successfully launched, not ignored. A failed launch can be clicked again.
    public func canStart(_ item: RestartOffer.Item) -> Bool {
        !item.needsCompletion && !alreadyRunning.contains(item.entryID) && !ignored.contains(item.entryID)
            && !isLaunched(item.entryID)
    }

    public func isAlreadyRunning(_ id: UUID) -> Bool { alreadyRunning.contains(id) }

    public func isLaunched(_ id: UUID) -> Bool {
        if case .launched = outcomes[id] { return true }
        return false
    }

    public var startable: [RestartOffer.Item] { offer.items.filter(canStart) }
    /// Nothing left to launch: the bottom switches to "Done".
    public var isFinished: Bool { startable.isEmpty }
    public var showsStartAll: Bool { startable.count >= 2 }
    public var startAllTitle: String { L10n.tr("Start All (\(startable.count))", comment: "Launch sheet button") }

    public func start(_ item: RestartOffer.Item, using session: IMuxSession) async {
        guard canStart(item) else { return }
        await launch([item.entryID], using: session)
    }

    public func startAll(using session: IMuxSession) async {
        await launch(Set(startable.map(\.entryID)), using: session)
    }

    public func ignore(_ item: RestartOffer.Item) {
        guard !launching.contains(item.entryID), !isLaunched(item.entryID) else { return }
        ignored.insert(item.entryID)
        onIgnore?(item.entryID)
    }

    /// With no session, `bootstrapAndLaunch` starts up first; when already connected, go straight to `launch`.
    private func launch(_ ids: Set<UUID>, using session: IMuxSession) async {
        guard !isLaunching else { return }
        let items = LaunchPlanner.items(from: offer, selected: ids)
        guard !items.isEmpty else { return }
        launching = Set(items.map(\.entryID))
        let result = session.isConnected ? await session.launch(items) : await session.bootstrapAndLaunch(items)
        outcomes.merge(result) { _, new in new }
        onLaunched?(result)
        launching = []
    }

    /// Groups that return to the original session come first, groups from external sources (empty key) last, consistent with launch order.
    static func group(_ items: [RestartOffer.Item], existingSessions: Set<String>) -> [Group] {
        var order: [String] = []
        var buckets: [String: [RestartOffer.Item]] = [:]
        for item in items {
            let key = item.session ?? ""
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(item)
        }
        return (order.filter { !$0.isEmpty } + order.filter { $0.isEmpty }).map { key in
            let title = key.isEmpty
                ? L10n.tr("A new session for each command", comment: "Launch sheet group")
                : existingSessions.contains(key) ? L10n.tr("\(key) (existing session)", comment: "Launch sheet group")
                                                 : L10n.tr("\(key) (will be created)", comment: "Launch sheet group")
            return Group(id: key.isEmpty ? "external" : "tmux:\(key)", title: title, items: buckets[key] ?? [])
        }
    }
}
