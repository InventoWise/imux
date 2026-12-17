import IMuxUI
import IMuxUpdater
import SwiftUI

/// Top-level view: owns the IMuxSession and drives attach when the selection changes.
struct RootView: View {
    // By default connect to the default server (that is the point of the product). For development and acceptance, use
    // MUX_SOCKET=<name> to point at an isolated socket, to avoid risking the real working sessions —
    // especially since the window size is shared server-side state (design doc §58).
    // (The letterbox protection is implemented: when someone else is also attached the size is not taken over, see
    // `PaneController.letterboxSize`. But an isolated socket is still the default practice during development,
    // because running tests / trying dangerous operations should not use real working sessions as the target.)
    @State private var session: IMuxSession
    // The command book is also persisted here, and only here (not persisted by default; see the comment on `CommandBookStore` for why).
    @State private var commandBook: CommandBookCoordinator

    init() {
        let socket = ProcessInfo.processInfo.environment["MUX_SOCKET"] ?? "default"
        let session = IMuxSession(socketName: socket)
        _session = State(initialValue: session)
        _commandBook = State(initialValue: CommandBookCoordinator(
            session: session, store: .persistent(socketName: socket), panelDefaults: .standard,
            makeShellInstaller: { .live() },
            // In-app update: development builds (source directory, isolated socket, no update feed configured) do not start Sparkle, see `AppUpdatePolicy`.
            updates: makeAppUpdates()))
    }

    var body: some View {
        ContentView(session: session)
            .environment(commandBook)
            .task {
                commandBook.start()
                try? await session.start()
            }
            // Rebuild whenever the selection changes. task(id:) cancels the previous run when the id changes —
            // which matches "when switching quickly only the last one takes effect".
            .task(id: session.model.selectedSessionID) {
                guard let id = session.model.selectedSessionID else { return }
                try? await session.select(sessionID: id)
            }
    }
}

runIMuxApp(title: "iMux", rootView: RootView())
