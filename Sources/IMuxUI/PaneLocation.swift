import TmuxCore

/// One-line "where is this pane": `appdevapi · 0:node`.
///
/// The segment on the port-conflict banner (banner spec of design view 4). It is the **most useful**
/// part of the banner: when a port is taken, the first thing you want to know is **who** holds it; the raw error only says "someone has it".
///
/// The format deliberately matches the terminal block's bottom-bar line (`window.index:window.name`):
/// when the same thing looks different in two places, the user has to spend extra effort matching them up.
public enum PaneLocation {
    /// - Returns: `nil` = this pane is no longer in the snapshot (process exited, window killed).
    ///   **Do not invent one**: the rest of the banner (port, raw error) still holds, and one
    ///   missing segment must not tear down the whole hint, let alone show a guessed location.
    public static func describe(pane paneID: String, in snapshot: TmuxSnapshot?) -> String? {
        guard let snapshot,
              let pane = snapshot.panes.first(where: { $0.paneID == paneID }),
              let window = snapshot.windows.first(where: { $0.windowID == pane.windowID }),
              let session = snapshot.sessions.first(where: { $0.sessionID == pane.sessionID })
        else { return nil }
        return "\(session.name) · \(window.index):\(window.name)"
    }
}
