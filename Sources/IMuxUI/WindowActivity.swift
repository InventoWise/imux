import Foundation
import Observation
import TmuxCore

/// Which tabs have "new output you have not seen yet".
///
/// **Does not use tmux's `window_activity_flag`**, counts by itself. The T0 measurement overturned the original design:
/// we send `-A off` to invisible panes (§13), and once the stream is closed tmux does not even read the pty --
/// without reading it does not know there is output, and the flag is always 0. To make the flag usable the stream must stay open;
/// and once it stays open, `%output` reaches us anyway, and detouring to ask tmux is pure redundancy.
///
/// Counting by ourselves also solves three more things: real time (no 2-second polling), no need for the user to turn on
/// `monitor-activity` (that would change the global config of his own server), and we decide when to clear
/// (tmux's flag is cleared only when "a client is really watching", while under D1 lazy focus we often have not
/// `select-window`ed over yet).
///
/// **Only one state.** Bell is not done: judging it means scanning `%output` for `0x07`, while the shell sends `ESC]0;<title>BEL`
/// (OSC set window title) every time it redraws the prompt -- that `BEL` is the terminator,
/// not a bell, and a bare scan would misreport every prompt as a bell.
@MainActor
@Observable
public final class WindowActivity {
    /// Windows with new output the user has not seen yet.
    public private(set) var unseen: Set<String> = []

    /// Which window the GUI is looking at right now. **It never enters `unseen`** -- otherwise the one the user is staring at
    /// would stay lit all the time, and the badge would lose its meaning on the spot.
    public private(set) var viewing: String?

    /// paneID -> windowID.
    ///
    /// `%output` carries only the paneID, while the badge is window-level. A table lookup rather than a linear `first(where:)` scan of the
    /// snapshot for every output: under a flood there are thousands of `%output` per second, and the snapshot
    /// may hold hundreds of panes (the acceptance scale of §52), which makes it a genuinely hot path.
    /// Not observed -- it is an internal index and the views do not care.
    @ObservationIgnored private var windowOfPane: [String: String] = [:]

    public init() {}

    /// Rebuild the index when a snapshot lands.
    public func noteSnapshot(_ snapshot: TmuxSnapshot) {
        windowOfPane = Dictionary(snapshot.panes.map { ($0.paneID, $0.windowID) }) { first, _ in
            first
        }
        // Windows that no longer exist are dropped from unseen. A badge for a vanished tab cannot be seen anyway,
        // but keeping them would make this set grow without bound as windows come and go -- and its lifetime is
        // the whole connection, not one episode.
        let alive = Set(snapshot.windows.map(\.windowID))
        let kept = unseen.intersection(alive)
        if kept != unseen { unseen = kept }
    }

    /// Output received from some pane.
    public func noteOutput(pane: String) {
        guard let windowID = windowOfPane[pane] else { return }
        guard windowID != viewing else { return }
        // Check before writing: `@Observable` notifies even on an equal assignment, and under a flood every `%output` would make
        // the sidebar recompute (`repeatedNoOpUpdatesDoNotNotify`).
        guard !unseen.contains(windowID) else { return }
        unseen.insert(windowID)
    }

    /// The GUI switched to some window (`nil` = looking at nothing).
    public func markViewing(_ windowID: String?) {
        if viewing != windowID { viewing = windowID }
        if let windowID, unseen.contains(windowID) { unseen.remove(windowID) }
    }

    /// Session switch / disconnect. Activity records across connections are meaningless -- window ids in the new connection
    /// are renumbered from `@0`, and keeping them leaves a batch of wrong marks that happen to line up.
    public func reset() {
        unseen.removeAll()
        viewing = nil
        windowOfPane.removeAll()
    }

    public func hasUnseen(_ windowID: String) -> Bool { unseen.contains(windowID) }
}
