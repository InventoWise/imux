import Foundation
import TmuxCore

extension IMuxSession {
    /// After the timed refresh (3 seconds), run `capture-pane` on each pane that has error rows in the visible area and hand it to the state machine to count row numbers.
    ///
    /// Why it is needed: the error flag (`PaneErrorOutput`) is only 0 / 1, and when an old error has not scrolled off screen and another one comes below it,
    /// the flag stays 1, the subscription cannot push it and the snapshot cannot see it (owner-measured: two `[ERROR]` lines 3 rows apart in the same pane, the second not marked).
    /// Only panes whose flag is 1 and that are running a program are scanned: on a server with no errors not one command is sent here.
    ///
    /// Fetch `history_size` first and then capture: if output arrives between the two, the absolute row number computed can only be too small (a miss, made up on the next round),
    /// whereas the reverse would be too large and report an old error as a new one.
    func scanErrorLines(epoch: Int) async {
        guard let panes = model.snapshot?.panes else { return }
        let candidates = panes.filter {
            $0.errorVisible && SessionHealth.watchesErrorOutput(
                category: ProcessCategory.classify(command: $0.currentCommand), alternateOn: $0.alternateOn)
        }
        for pane in candidates {
            guard let history = await runDirect("display -p -t \(pane.paneID) '#{history_size}'"),
                  !history.isError, let size = history.lines.first.flatMap({ Int($0) }),
                  let screen = await runDirect("capture-pane -p -t \(pane.paneID)"), !screen.isError
            else { continue }
            guard connectionEpoch == epoch else { return }
            health.observeErrorLines(sessionID: pane.sessionID, paneID: pane.paneID, history: size,
                                     rows: PaneErrorOutput.errorRows(in: screen.lines),
                                     viewing: model.selectedSessionID)
        }
    }
}
