import SwiftUI
import TmuxCore

/// Menu items and execution for the "package.json" submenu (shared by the terminal area, the file browser and the sidebar). Rules: see `ScriptRunPolicy`.
extension OverlayCoordinator {
    var scriptStopBinding: Binding<Bool> {
        Binding(get: { [weak self] in self?.scriptStop != nil },
                set: { [weak self] in if !$0 { self?.scriptStop = nil } })
    }

    var scriptStopFailureBinding: Binding<Bool> {
        Binding(get: { [weak self] in self?.scriptStopFailure != nil },
                set: { [weak self] in if !$0 { self?.scriptStopFailure = nil } })
    }

    /// If `directory` has a package.json, provide the submenu; clicking an entry runs it in `pane`; `beforeRun` runs first at click time
    /// (collapse the file panel, switch to that session). Not provided without a pane: nowhere to run.
    func packageScriptsItem(directory: String, pane: TmuxPaneInfo?, session: IMuxSession,
                            environment: ScriptRunEnvironment,
                            beforeRun: @escaping () -> Void = {}) -> BlockMenuItem? {
        guard let pane, let scripts = PackageScripts.load(directory: directory) else { return nil }
        return scripts.menuItem(decision: environment.decision(for: pane)) { [weak self] command in
            beforeRun()
            self?.runScript(ScriptRunPolicy.command(command, directory: directory, paneCwd: pane.currentPath),
                            paneID: pane.paneID, session: session, environment: environment)
        }
    }

    /// "Stop X (Ctrl-C)": offered when the pane is running a program Ctrl-C can stop (dev server / watcher / other, same as `ScriptRunPolicy`),
    /// whether or not a script started it (owner decision, 2026-11-01); not offered for editors, ssh, etc. The user clicking it means stop, so no confirmation:
    /// it is the same as pressing Ctrl-C in the terminal and does not wait for the result. `beforeStop` runs first (sidebar: switch to that session so the stop is visible).
    func stopItem(pane: TmuxPaneInfo?, session: IMuxSession, environment: ScriptRunEnvironment,
                  beforeStop: @escaping () -> Void = {}) -> BlockMenuItem? {
        guard let pane, case .confirmStop(let running) = environment.decision(for: pane) else { return nil }
        return BlockMenuItem(title: L10n.tr("Stop \(running) (Ctrl-C)", comment: "Menu item, stop the foreground program"),
                             icon: "stop.circle") {
            beforeStop()
            session.enqueue("send-keys -t \(pane.paneID) C-c")
        }
    }

    /// Judge again at the moment of the click: the foreground may have changed while the menu was open.
    func runScript(_ command: String, paneID: String, session: IMuxSession, environment: ScriptRunEnvironment) {
        guard let pane = session.model.snapshot?.pane(paneID) else { return }
        switch environment.decision(for: pane) {
        case .run:
            session.insertCommand(command, pane: paneID, run: true)
        case .confirmStop(let running):
            scriptStop = ScriptStopRequest(paneID: paneID, command: command, running: running, environment: environment)
        case .blocked:
            return
        }
    }

    /// The confirmation dialog's "Stop and run". **Take the request on the spot**: clicking the button closes the dialog, and setting `isPresented` to false clears `scriptStop`,
    /// so reading it after the Task starts yields only nil (measured 2026-11-01: after confirming, dev did not stop and the pane had no ^C).
    /// Returns the Task for tests to await.
    @discardableResult
    func stopAndRun(session: IMuxSession) -> Task<Void, Never>? {
        guard let request = scriptStop else { return nil }
        scriptStop = nil
        return Task { await confirmScriptStop(request, session: session) }
    }

    /// Ctrl-C, wait to return to the prompt, then type; if it cannot be stopped, do not type and say so (never escalates to SIGKILL).
    func confirmScriptStop(_ request: ScriptStopRequest, session: IMuxSession) async {
        if await request.environment.stop(request.paneID) {
            session.insertCommand(request.command, pane: request.paneID, run: true)
        } else {
            scriptStopFailure = request.running
        }
    }
}
