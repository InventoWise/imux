import Foundation
import TmuxCore

/// How a click in the "package.json" submenu runs (owner decision, 2026-11-01): always run in the **current pane**,
/// and when the pane is busy, handle it by the category of the foreground program --
///
/// - Idle shell: type it in directly.
/// - Dev server / monitor / other (`pnpm dev`, `tail -f`): clickable; a click first asks "Stop X and run?",
///   after confirmation Ctrl-C, wait for the prompt to return, then type (`CommandBookCoordinator.stopPane`); if it cannot be stopped, nothing is typed.
/// - Editor / ssh / tunnel / AI assistant / container / database: greyed out. Ctrl-C either cannot stop it (vim, Claude Code would just wait until timeout),
///   or the cost of stopping is too high; ssh is even more dangerous -- Ctrl-C stops a program on the remote side, the foreground is still ssh, and the command would be typed on the remote host.
enum ScriptRunPolicy {
    enum Decision: Equatable {
        case run
        /// Foreground program name: stop it first after confirmation.
        case confirmStop(String)
        /// Foreground program name: cannot run before it exits.
        case blocked(String)
    }

    static func decide(category: ProcessCategory, command: String) -> Decision {
        switch category {
        case .idleShell: .run
        case .devServer, .monitor, .other: .confirmStop(command)
        case .remote, .tunnel, .aiAssistant, .editor, .container, .database: .blocked(command)
        }
    }

    /// The script runs in the directory where package.json lives: when the pane is already there, plain `pnpm run dev`, otherwise `cd <dir> && pnpm run dev`.
    /// No `(cd … && …)` subshell: after running the pane stays in the project directory, so the terminal-area right-click lists the same set of scripts.
    ///
    /// Both sides resolve symlinks before comparing: the cwd reported by tmux is `/private/var/…`, while the file panel may give `/var/…`,
    /// and without resolving the relative path cannot be computed, and the command would be a long absolute path.
    static func command(_ command: String, directory: String, paneCwd: String?) -> String {
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        let argument = FileCommands.argument(resolved(directory), cwd: paneCwd.map(resolved))
        return argument == "." ? command : "cd \(argument) && \(command)"
    }
}

/// Decides whether the pane is busy and how to stop it: injected by `ContentView` from the command book's process table, replaced in tests.
struct ScriptRunEnvironment {
    /// Foreground program name and category (same basis as `stopPane` uses to decide "back to an idle shell").
    var foreground: @MainActor (TmuxPaneInfo) -> (command: String, category: ProcessCategory)
    /// Ctrl-C and wait to return to an idle shell; returns false if it cannot be stopped.
    var stop: @MainActor (String) async -> Bool

    /// With no command book (headless) it goes only by the foreground command tmux reports, and cannot stop anything.
    static let tmuxOnly = ScriptRunEnvironment(
        foreground: { pane in (pane.currentCommand, ProcessCategory.classify(command: pane.currentCommand)) },
        stop: { _ in false })

    @MainActor
    func decision(for pane: TmuxPaneInfo) -> ScriptRunPolicy.Decision {
        let (command, category) = foreground(pane)
        return ScriptRunPolicy.decide(category: category, command: command)
    }
}

/// The "Stop X and run" awaiting user confirmation.
struct ScriptStopRequest: Identifiable {
    let id = UUID()
    let paneID: String
    let command: String
    let running: String
    let environment: ScriptRunEnvironment
}
