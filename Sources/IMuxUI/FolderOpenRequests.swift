import AppKit
import Foundation
import Observation

/// Received "Open in iMux" requests queue here, waiting to build sessions after tmux connects (`ContentView.drainFolderRequests`).
/// On a cold start the URL arrives before the connection, so it cannot build on receipt.
///
/// `imux://` can be sent by any web page or program, so there are two gates before queueing (spec 2026-10-26-imux-finder-open-design §3):
/// 1. Rate limit: at most `FolderOpenURL.limit` directories within `window` seconds, the excess dropped outright — blocks rapid-fire spamming of sessions / confirmation dialogs.
/// 2. User confirmation (`confirm`, an `NSAlert` in the main app, Return = open, a Return within 0.8 seconds of appearing does not count): some shell themes and direnv execute
///    things in the directory as soon as they enter it (`git status`, `.envrc`), and an outside program must not decide for the user which directory to open a shell in.
///    With no `confirm` wired, nothing is ever opened.
@MainActor
@Observable
public final class FolderOpenRequests {
    public static let shared = FolderOpenRequests()
    public private(set) var paths: [String] = []

    /// The directories the user confirmed to open; true = open.
    @ObservationIgnored public var confirm: (([String]) -> Bool)?
    @ObservationIgnored var now: () -> Date = Date.init
    static let window: TimeInterval = 10
    static let returnKeyDelay: TimeInterval = 0.8
    /// The times of directories already accepted (and asked about) within the rate-limit window.
    @ObservationIgnored private var admitted: [Date] = []

    public init() {}

    public func receive(_ urls: [URL]) {
        var folders: [String] = []
        for folder in urls.flatMap({ FolderOpenURL.folders(from: $0) }) where !folders.contains(folder) {
            folders.append(folder)
        }
        let time = now()
        admitted.removeAll { time.timeIntervalSince($0) >= Self.window }
        let room = max(0, FolderOpenURL.limit - admitted.count)
        let allowed = Array(folders.prefix(room))
        guard !allowed.isEmpty else { return }
        admitted += Array(repeating: time, count: allowed.count)
        guard confirm?(allowed) == true else { return }
        paths += allowed
    }

    /// Take them all (when connected, build them all at once).
    func takeAll() -> [String] {
        defer { paths = [] }
        return paths
    }

    /// Take the first (with no session, use it to bring up the first session, and the rest wait until connected).
    func takeFirst() -> String? {
        paths.isEmpty ? nil : paths.removeFirst()
    }

    /// The main app's confirmation dialog: lists the directories, "Open" is the default button (Return), Esc = cancel.
    static func confirmWithAlert(_ folders: [String]) -> Bool {
        let shown = folders.map { FolderOpenURL.displayPath($0) }
        let alert = NSAlert()
        alert.messageText = folders.count == 1
            ? L10n.tr("Open “\(shown[0])” in iMux?", comment: "Finder open confirmation")
            : L10n.tr("Open \(folders.count) folders in iMux?", comment: "Finder open confirmation")
        alert.informativeText = (folders.count == 1 ? "" : shown.joined(separator: "\n") + "\n\n")
            + L10n.tr("Each folder gets a new session.", comment: "Finder open confirmation")
        let open = alert.addButton(withTitle: L10n.tr("Open", comment: "Finder open confirmation button"))
        let cancel = alert.addButton(withTitle: L10n.tr("Cancel", comment: "Sheet button"))
        cancel.keyEquivalent = "\u{1b}"
        // A Return within 0.8 seconds of appearing does not count: the confirmation dialog steals focus, and a Return pressed by someone typing in another app must not click "Open" for them.
        // During this time the mouse can still click.
        open.keyEquivalent = ""
        let arm = Timer(timeInterval: Self.returnKeyDelay, repeats: false) { _ in
            MainActor.assumeIsolated { open.keyEquivalent = "\r" }
        }
        RunLoop.main.add(arm, forMode: .modalPanel)
        NSApp.activate(ignoringOtherApps: true)
        defer { arm.invalidate() }
        return alert.runModal() == .alertFirstButtonReturn
    }
}
