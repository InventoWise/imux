import AppKit
import Foundation
import SwiftUI

/// The specific reason tmux cannot be used (design doc §33). iMux does not bundle tmux and uses the one in the system: if it bundled one,
/// then when the tmux in the user's terminal differs in version it could not connect to the same server (symptoms see `TmuxVersionMismatch`).
/// So this screen must explain "how to install / how to upgrade" until it can be followed.
public struct TmuxProblem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Neither the login shell's PATH nor the fallback paths has it.
        case notFound
        /// Found, but the version is below `TmuxDiscovery.minimumVersion`.
        case tooOld(version: String, path: String)
        /// Found, but `tmux -V` did not return within the time limit (shell config too slow, tmux stuck).
        case unresponsive
    }

    public var kind: Kind
    /// Homebrew's `brew` path; nil = not installed. Decides whether to give the `brew` command or point to brew.sh first.
    public var homebrew: String?

    public init(_ kind: Kind, homebrew: String?) {
        self.kind = kind
        self.homebrew = homebrew
    }

    /// Check Homebrew on the spot: only the two official prefixes (/opt/homebrew on Apple silicon, /usr/local on Intel).
    /// Not through a login shell -- this screen wants "installed or not", not "on the PATH or not".
    public static func detect(_ kind: Kind,
                              isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) })
        -> TmuxProblem {
        let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: isExecutable)
        return TmuxProblem(kind, homebrew: brew)
    }
}

/// A reason -> this screen's explanation, copyable command, supplementary note, web page to open. Pure function, used by `RecoveryPrompt`.
struct TmuxSetupAdvice: Equatable {
    let detail: String
    /// The command the user is to run in a terminal (the page carries a "Copy" button); nil = not solved by typing a command.
    let command: String?
    /// Supplement after the command (side effects of an upgrade, the reason an old version was found).
    let note: String?
    /// The web page to open first (points to brew.sh when Homebrew is not installed).
    let link: URL?

    static let homebrewSite = URL(string: "https://brew.sh")!

    init(_ problem: TmuxProblem) {
        let hasBrew = problem.homebrew != nil
        let installBrewFirst = L10n.tr("Homebrew isn't installed either. Click Install in Terminal… to install Homebrew and then tmux (it asks for your login password), or set up Homebrew yourself from brew.sh and run:", comment: "tmux setup page")
        switch problem.kind {
        case .notFound:
            let base = L10n.tr("iMux uses the tmux installed on your Mac (3.3 or later) and couldn't find it.", comment: "tmux setup page")
            detail = hasBrew
                ? base + " " + L10n.tr("Click Install tmux and iMux installs it with Homebrew, then connects. Or run this in Terminal:", comment: "tmux setup page")
                : base + " " + installBrewFirst
            command = "brew install tmux"
            note = nil
            link = hasBrew ? nil : Self.homebrewSite
        case .tooOld(let version, let path):
            let base = L10n.tr("Found tmux \(version) at \(path), but iMux needs 3.3 or later.", comment: "tmux setup page")
            if path.hasPrefix("/opt/local/") {
                // Installed by MacPorts, so upgrade with MacPorts; mixing two package managers leaves two copies of tmux.
                detail = base + " " + L10n.tr("It was installed with MacPorts. Upgrade it, then click Check Again:", comment: "tmux setup page")
                command = "sudo port selfupdate && sudo port upgrade tmux"
                note = Self.runningServerNote
                link = nil
            } else if let brew = problem.homebrew, path.hasPrefix(Self.prefix(ofBrew: brew) + "/") {
                detail = base + " " + L10n.tr("Click Upgrade tmux and iMux upgrades it with Homebrew, then connects. Or run this in Terminal:", comment: "tmux setup page")
                command = "brew upgrade tmux"
                note = Self.runningServerNote
                link = nil
            } else {
                // An old version from the system or elsewhere (such as /usr/bin/tmux): install a new one separately with Homebrew.
                detail = base + " " + (hasBrew
                    ? L10n.tr("Click Install tmux to install a current version with Homebrew. Or run this in Terminal:", comment: "tmux setup page")
                    : installBrewFirst)
                command = "brew install tmux"
                let folder = (path as NSString).deletingLastPathComponent
                note = L10n.tr("If iMux still finds the old one, put Homebrew's bin folder before \(folder) in your PATH.", comment: "tmux setup page")
                link = hasBrew ? nil : Self.homebrewSite
            }
        case .unresponsive:
            detail = L10n.tr("Found tmux, but `tmux -V` didn't return within 5 seconds", comment: "Recovery page detail")
            command = nil
            note = L10n.tr("Your shell setup may be slow to start, or tmux may be stuck. Click Check Again in a moment.", comment: "tmux setup page")
            link = nil
        }
    }

    /// `/opt/homebrew/bin/brew` -> `/opt/homebrew`.
    static func prefix(ofBrew brew: String) -> String {
        ((brew as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
    }

    /// An upgrade only replaces the program on disk: the running server is still the old version, and a new client connecting to it may report a version mismatch.
    static var runningServerNote: String {
        L10n.tr("Upgrading doesn't touch the tmux server that's already running or the programs inside it. If iMux still can't connect afterwards, quit all tmux sessions when convenient so the server restarts on the new version.", comment: "tmux setup page")
    }
}


/// The command on the recovery page: monospaced, selectable, "Copy" on the right. After a click the button briefly shows "Copied".
struct RecoveryCommandView: View {
    let command: String
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            Text(command)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
            Button(copied ? L10n.tr("Copied", comment: "tmux setup page") : L10n.tr("Copy", comment: "tmux setup page")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            }
            .controlSize(.small)
            .imuxHandCursor()
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
    }
}
