import Foundation
import Testing

/// Gate tiers (spec 2026-10-24-imux-gate-tiers-design): a suite that starts real tmux is tagged with the area it guards.
///
/// `scripts/gate.sh` picks areas by the changed files and passes them in through the environment variable `MUX_GATE_AREAS` (comma separated);
/// when this variable is unset (plain `swift test`, full tier) = everything runs. The quick tier sets it to an empty string and points `MUX_TMUX_PATH`
/// at a stand-in that must fail: a newly written end-to-end suite that misses this tag goes red as soon as it starts tmux in the quick tier, forcing it to be added.
enum GateArea: String, CaseIterable, Sendable {
    /// Connection, episode, pane / window / session operations, reconnect, visibility: the main area itself.
    case session
    /// Command notebook: collection, launch, auto backup and restore, memory reclaim.
    case commandBook
    /// Shell hook: reload, per-session command history, arrow-key echo hint.
    case shell
    /// tmux install, upgrade and version mismatch.
    case tmuxSetup

    static func isSelected(_ area: GateArea,
                           environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment["MUX_GATE_AREAS"] else { return true }
        return raw.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == area.rawValue }
    }
}

extension Trait where Self == ConditionTrait {
    /// A suite that starts real tmux: `@Suite("…", .serialized, .tmux(.session))`.
    static func tmux(_ area: GateArea) -> Self {
        .enabled(if: GateArea.isSelected(area), "this gate tier did not select the end-to-end tests of the \"\(area.rawValue)\" area (MUX_GATE_AREAS)")
    }
}
