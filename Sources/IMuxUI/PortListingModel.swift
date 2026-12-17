import Foundation
import PortForensics
import TmuxCore

/// Full list of the ports view (spec 2026-10-16-imux-port-view-design §3.3, §3.5).
///
/// Only answers "who is listening on which port, and whether in a pane". The detail of the expanded row, kill and re-check are still
/// the `PortForensicsModel.report` machinery -- the safety discipline is all over there, not duplicated here.
@MainActor
@Observable
public final class PortListingModel {
    public struct Row: Equatable, Identifiable {
        public let entry: PortListEntry
        public let attribution: PortAttribution
        /// Docker's port-forwarding process: the list only says "Docker"; the container name is asked via `docker ps` after expanding.
        public let isDockerProxy: Bool
        /// Full command line (the one from the process tree), used by the right-click "Copy command line"; nil when the process tree query failed.
        public var commandLine: String? = nil
        public var id: String { entry.id }
        public var port: Int { entry.port }
    }

    public private(set) var rows: [Row] = []
    /// The moment the `rows` below were produced; nil = never succeeded once.
    public private(set) var lastUpdated: Date?
    /// Reason the latest **background** refresh failed; cleared on success. On failure the previous list is kept (same rule as a single port).
    public private(set) var lastFailure: String?

    public init() {}

    func refresh(inspector: PortInspector, panes: [Int32: TmuxPaneInfo], sessionNames: [String: String],
                 isBackgroundRefresh: Bool) async {
        let outcome = await inspector.listAll()
        guard case .listeners(let listeners) = outcome else {
            guard !Task.isCancelled else { return }
            if case .probeUnavailable(let reason) = outcome {
                lastFailure = reason
                // Foreground refresh and never succeeded: there is no old list to keep, an empty table plus the reason is all the truth.
                if !isBackgroundRefresh, lastUpdated == nil { rows = [] }
            }
            return
        }
        let probed = await inspector.processTree()
        let tree = (probed?.isEmpty == false) ? probed : nil
        guard !Task.isCancelled else { return }
        rows = Self.makeRows(PortListing.entries(from: listeners), tree: tree, panes: panes, sessionNames: sessionNames)
        lastUpdated = Date()
        lastFailure = nil
    }

    /// Attribution and sorting. Pure function: those in an iMux pane first, the rest by ascending port number.
    nonisolated static func makeRows(_ entries: [PortListEntry], tree: [Int32: ProcessFacts]?,
                                 panes: [Int32: TmuxPaneInfo], sessionNames: [String: String]) -> [Row] {
        let rows = entries.map { entry in
            let isDocker = DockerOutput.isDockerProxy(entry.listener.commandName)
            let attribution: PortAttribution = tree.map {
                PortAttributor.attribute(chain: ProcessTree.chain(from: entry.listener.pid, in: $0),
                                         panePIDs: panes, sessionNames: sessionNames)
            } ?? .attributionUnavailable
            return Row(entry: entry, attribution: attribution, isDockerProxy: isDocker,
                       commandLine: tree?[entry.listener.pid]?.command)
        }
        return rows.sorted { a, b in
            let (pa, pb) = (a.attribution.isPane, b.attribution.isPane)
            if pa != pb { return pa }
            return (a.entry.port, a.entry.listener.pid) < (b.entry.port, b.entry.listener.pid)
        }
    }

    /// Columns whose header is clickable for sorting (as in the file browser / Finder). nil = default order (in-pane first, then by port).
    public enum SortKey: Sendable { case port, process, pid, owner, address }

    nonisolated static func sorted(_ rows: [Row], by key: SortKey?, ascending: Bool) -> [Row] {
        guard let key else { return rows }
        func text(_ row: Row) -> String {
            switch key {
            case .process: row.entry.listener.commandName.lowercased()
            case .owner: row.attribution.sortText
            case .address: row.entry.addresses.first ?? ""
            case .port, .pid: ""
            }
        }
        return rows.sorted { a, b in
            let result: ComparisonResult = switch key {
            case .port: a.port == b.port ? .orderedSame : (a.port < b.port ? .orderedAscending : .orderedDescending)
            case .pid: a.entry.listener.pid == b.entry.listener.pid ? .orderedSame
                : (a.entry.listener.pid < b.entry.listener.pid ? .orderedAscending : .orderedDescending)
            default: text(a).compare(text(b))
            }
            // Finish with ascending port on ties, so the order is stable.
            if result == .orderedSame { return (a.port, a.entry.listener.pid) < (b.port, b.entry.listener.pid) }
            return ascending == (result == .orderedAscending)
        }
    }

    /// Filter: port-number prefix, or process-name substring (case-insensitive). Empty string = all.
    nonisolated static func filter(_ rows: [Row], query: String) -> [Row] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return rows }
        if q.allSatisfy(\.isNumber) { return rows.filter { String($0.port).hasPrefix(q) } }
        return rows.filter { $0.entry.listener.commandName.localizedCaseInsensitiveContains(q) }
    }
}

extension PortAttribution {
    var isPane: Bool { if case .pane = self { true } else { false } }
    /// For sorting by attribution: pane as "session name window pane", the rest after panes.
    var sortText: String {
        switch self {
        case let .pane(_, name, _, index, paneID): "0 \(name.lowercased()) \(index) \(paneID)"
        case .docker(let c): "1 docker \(c.name)"
        default: "2"
        }
    }
}
