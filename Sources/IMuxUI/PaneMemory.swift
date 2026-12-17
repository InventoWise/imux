import CommandBook
import Foundation
import SwiftUI

// Per-session memory usage (spec 2026-10-16-imux-memory-design.md §3.1–3.3).
// The "memory" users care about is almost all in the programs running in sessions (measured: api's node 127 MB, iMux itself 59 MB),
// so footprint is summed over each pane's process tree and then per session. All pure values and pure functions.

/// One process's usage.
struct ProcessMemory: Equatable, Sendable {
    let name: String
    let bytes: UInt64
    /// Identity = pid + start time (pids get reused). Baselines are recorded by it (spec §3.6).
    var pid: Int32 = 0
    var startedAt: Int64 = 0

    var key: ProcessKey { ProcessKey(pid: pid, startedAt: startedAt) }
}

struct ProcessKey: Hashable, Sendable {
    let pid: Int32
    let startedAt: Int64
}

/// Usage of one pane's process tree (including the shell itself).
struct PaneMemory: Equatable, Sendable {
    let total: UInt64
    /// The few largest processes, largest first.
    let top: [ProcessMemory]
    /// All processes on the tree (including the shell); the reclaim plan computes from this (spec §3.6).
    var processes: [ProcessMemory] = []
    var shellPID: Int32 = 0

    static let keep = 5

    /// Processes other than the shell: what Ctrl-C stops.
    var program: [ProcessMemory] { processes.filter { $0.pid != shellPID } }

    /// Sum of the footprints of `shellPID` and all its descendants. An unreadable pid counts as 0: a process having just exited is common,
    /// and one failed read must not make the whole pane count as having no data.
    static func of(shell shellPID: Int32, in summaries: [ProcessSummary],
                   footprint: (Int32) -> UInt64?) -> PaneMemory {
        let children = Dictionary(grouping: summaries, by: \.ppid)
        let byPID = Dictionary(summaries.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var processes: [ProcessMemory] = []
        var stack = [shellPID]
        var seen: Set<Int32> = []
        while let pid = stack.popLast() {
            guard seen.insert(pid).inserted else { continue }
            let bytes = footprint(pid) ?? 0
            if let summary = byPID[pid] {
                processes.append(ProcessMemory(name: summary.name, bytes: bytes, pid: pid, startedAt: summary.startedAt))
            }
            stack += (children[pid] ?? []).map(\.pid)
        }
        return PaneMemory(total: processes.reduce(0) { $0 + $1.bytes }, top: Self.largest(processes, keep: keep),
                          processes: processes, shellPID: shellPID)
    }

    static func largest(_ processes: [ProcessMemory], keep: Int) -> [ProcessMemory] {
        Array(processes.filter { $0.bytes > 0 }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
            .prefix(keep))
    }
}

/// Usage of a process when first seen by a scan (spec §3.6 "baseline").
struct MemoryBaseline: Equatable, Sendable {
    let bytes: UInt64
    /// If seen less than `nearStartWindow` after it started: can be called "at startup"; otherwise only "when iMux began observing".
    let nearStart: Bool

    static let nearStartWindow: TimeInterval = 60

    /// Record a baseline for newly seen processes, leave existing ones alone, delete the ones that are gone. A pure function.
    static func update(_ current: [ProcessKey: MemoryBaseline], with processes: [ProcessMemory],
                       now: Date) -> [ProcessKey: MemoryBaseline] {
        var next: [ProcessKey: MemoryBaseline] = [:]
        for process in processes {
            next[process.key] = current[process.key] ?? MemoryBaseline(
                bytes: process.bytes,
                nearStart: now.timeIntervalSince1970 - TimeInterval(process.startedAt) < nearStartWindow)
        }
        return next
    }
}

/// One session's total: all its panes added up.
struct SessionMemory: Equatable {
    let total: UInt64
    let top: [ProcessMemory]

    /// Usage level, deciding the tint (spec §3.2–3.3): normal = gray, warning = yellow, severe = red.
    enum Level: Comparable { case normal, warning, critical }

    /// Threshold for the sidebar row's always-visible badge (spec §3.2, owner picked 1A), also the start of "warning":
    /// every number that appears in the sidebar has passed the threshold, so it starts at yellow.
    static let badgeThreshold: UInt64 = 100 << 20
    /// The start of "severe". 1 GB: the largest session measured on this machine (api, node dev server) was about 160 MB,
    /// and a dev server / build process reaching 1 GB is already worth noticing.
    static let criticalThreshold: UInt64 = 1 << 30

    var level: Level {
        total >= Self.criticalThreshold ? .critical : (total >= Self.badgeThreshold ? .warning : .normal)
    }

    var showsBadge: Bool { level != .normal }

    /// nil when no pane has data (command book not injected, not scanned yet), so the UI shows nothing.
    static func of(panes: [PaneMemory]) -> SessionMemory? {
        guard !panes.isEmpty else { return nil }
        return SessionMemory(total: panes.reduce(0) { $0 + $1.total },
                             top: PaneMemory.largest(panes.flatMap(\.top), keep: 3))
    }

    /// "Memory 158 MB: node 127 MB · node 16 MB".
    var detail: String {
        let parts = top.map { "\($0.name) \(Self.format($0.bytes))" }
        let amount = Self.format(total)
        return parts.isEmpty ? L10n.tr("Memory \(amount)", comment: "Session memory detail")
            : L10n.tr("Memory \(amount): \(parts.joined(separator: " · "))", comment: "Session memory detail with top processes")
    }

    /// Below 1 GB write whole MB, otherwise GB with one decimal; carries at 1024, same as Activity Monitor.
    /// No space between number and unit (`158MB`, user request): the badge and path bar are narrow, and a space makes it look loose.
    static func format(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb < 1024 { return "\(Int(mb.rounded()))MB" }
        return String(format: "%.1fGB", mb / 1024)
    }
}

/// The path bar's "line count": the focused pane's total lines in tmux = scrollback (`history_size`) + screen (`pane_height`).
enum PaneLineCount {
    /// Polling interval (spec §3.3): only the one on screen asks, one tmux command each time.
    static let interval: Duration = .seconds(2)

    static func command(pane: String) -> String { "display -p -t \(pane) '#{history_size}'" }

    /// Output of `display -p` → scrollback line count; nil for bad output.
    static func parse(_ lines: [String]) -> Int? {
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces), let value = Int(first),
              value >= 0 else { return nil }
        return value
    }

    /// "1,846 lines": the thousands separator follows the display language (the localization spec §3 overturned the original fixed comma).
    static func format(_ count: Int) -> String {
        let digits = count.formatted(.number.locale(L10n.language))
        return L10n.tr("\(digits) lines", comment: "Pane line count")
    }
}

extension SessionMemory.Level {
    /// Foreground color; nil for normal (the caller uses its own gray).
    var tint: Color? {
        switch self {
        case .normal: nil
        case .warning: IMuxColor.warn
        case .critical: IMuxColor.danger
        }
    }

    var background: Color {
        switch self {
        case .normal: IMuxColor.sel
        case .warning: IMuxColor.warnBg
        case .critical: IMuxColor.dangerBg
        }
    }
}

/// The memory badge on a sidebar session row (spec §3.2): appears only past the threshold, so it starts at warning yellow, red from 1 GB.
/// A selected row has an accent background where yellow / red text is hard to read, so use white text on a translucent white pad (same rule as the icon and corner badge).
struct MemoryBadge: View {
    let memory: SessionMemory
    let onAccent: Bool

    var body: some View {
        Text(SessionMemory.format(memory.total))
            .font(IMuxMetric.mono(IMuxMetric.fontMicro, .medium))
            .foregroundStyle(onAccent ? Color.white : (memory.level.tint ?? IMuxColor.fg3))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(onAccent ? Color.white.opacity(0.22) : memory.level.background))
            .accessibilityLabel(memory.detail)
    }
}

/// The memory button on the right of the block title bar (spec §3.3, §3.6): a permanent background tinted by level, clicking opens the "Reclaim memory" menu.
struct MemoryMenuButton: View {
    let memory: SessionMemory
    let items: () -> [BlockMenuItem]
    @State private var hovering = false
    @State private var frameInWindow: CGRect = .zero

    var body: some View {
        Button { BlockMenuItem.popUp(items(), below: frameInWindow) } label: {
            // Permanent background (user request, 2026-10-16): tinted by level, same set as the sidebar badge; hovering adds a darker layer.
            Text(SessionMemory.format(memory.total))
                .foregroundStyle(memory.level.tint ?? (hovering ? IMuxColor.fg : IMuxColor.fg2))
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                    .fill(hovering ? IMuxColor.sel : .clear))
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                    .fill(memory.level.background))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .background(GeometryReader { geometry in
            Color.clear.onChange(of: geometry.frame(in: .global), initial: true) { _, frame in
                frameInWindow = frame
            }
        })
        .help(L10n.tr("This session: \(memory.detail)\nClick to reclaim memory", comment: "Memory button tooltip"))
        .accessibilityLabel(L10n.tr("This session: \(memory.detail). Reclaim memory", comment: "Memory button, accessibility"))
    }
}
