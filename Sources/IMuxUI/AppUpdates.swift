import Foundation
import Observation

// iMux's own in-app update (spec 2026-10-16-imux-in-app-update).
//
// This file holds only the protocol, the policy and the state for the UI; the real download / verify / replace is done by Sparkle, wired in the `IMuxUpdater`
// target, which only `main.swift` injects. IMuxUI and its tests therefore do not link Sparkle.
//
// Wording always names the object "iMux": Settings also has "Update Hook" (the shell hook), and a bare "Update" would leave people unsure which one is meant.

/// How far checking / downloading / installing has got. The version row of Settings "About iMux" shows it as is, with no dialog:
/// a dialog would appear on another screen with multiple displays, and the user would think iMux was unresponsive (owner decision, 2026-10-18).
public enum AppUpdatePhase: Equatable, Sendable {
    case idle
    case checking
    /// Already the latest version (the time is in `AppUpdates.lastCheck`).
    case upToDate
    /// A new version exists; waiting for the user to choose "Install and Relaunch" or "Later".
    case available(version: String)
    /// `fraction` is nil: the server did not give a total size.
    case downloading(version: String, fraction: Double?)
    /// Unpacking and verifying the signature.
    case preparing(version: String)
    /// Downloaded; waiting for the user to click "Install and Relaunch".
    case readyToInstall(version: String)
    /// Replacing; iMux will quit right away and reopen.
    case installing(version: String)
    case failed(message: String)

    /// Checking, downloading or installing is in progress: "Check for Updates" cannot be clicked again meanwhile.
    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .preparing, .installing: true
        default: false
        }
    }
}

/// The user's choice on the version row.
public enum AppUpdateChoice: Sendable {
    /// Download (if needed) and install, then relaunch iMux when done.
    case install
    /// Do not install this time; the next check will prompt again.
    case later
    /// Stop prompting for this version.
    case skip
    /// Cancel the check or download in progress.
    case cancel
}

/// The minimal interface of the update engine (Sparkle's `SPUUpdater` plus a custom user driver implement it).
@MainActor
public protocol AppUpdateDriver: AnyObject {
    var automaticallyChecks: Bool { get set }
    var automaticallyDownloads: Bool { get set }
    var lastCheck: Date? { get }
    /// false while checking / downloading (Sparkle's `canCheckForUpdates`).
    var canCheck: Bool { get }
    /// The engine state changed (main thread).
    var onPhase: ((AppUpdatePhase) -> Void)? { get set }
    /// The engine asks to bring the update UI to the front (the user clicked check again while an update was in progress).
    var onFocusRequest: (() -> Void)? { get set }
    /// User-initiated check: a result is given whether or not there is a new version; the result goes through `onPhase`.
    func checkNow()
    func respond(_ choice: AppUpdateChoice)
}

/// Whether this copy of iMux should start update checks. A pure function; the criteria are all facts read on the spot.
public enum AppUpdatePolicy {
    /// - Returns: nil = start; otherwise the reason shown to the user (Settings "About iMux" shows it as is).
    public static func disabledReason(bundlePath: String, infoPlist: [String: Any],
                                      environment: [String: String]) -> String? {
        let feed = (infoPlist["SUFeedURL"] as? String) ?? ""
        let key = (infoPlist["SUPublicEDKey"] as? String) ?? ""
        // No update source or public key: this is what `make-app.sh` produces when it did not get the public-key file (development build).
        // Without these two, Sparkle shows an "updater failed to start" dialog at launch, so it must be stopped here first.
        if feed.isEmpty || key.isEmpty { return L10n.tr("This development build has no update feed, so updates are not checked.", comment: "About page") }
        // Running from the source directory (`scripts/run-app.sh` builds to `.build/iMux.app`): an update would replace the development build with a release.
        if bundlePath.contains("/.build/") { return L10n.tr("Running from the source directory, so updates are not checked.", comment: "About page") }
        // An instance on an isolated socket: Sparkle relaunches the app without the environment variables, so after the relaunch it would connect to the user's real default server.
        // The only exception is `scripts/update-e2e.sh`: it uses a copy with a modified bundle id and only goes through "install on quit"; the relaunch is done by the script
        // with the environment variables carried over, so it never lands on the default server.
        if environment["IMUX_UPDATE_E2E"] != "1", let socket = environment["MUX_SOCKET"], socket != "default" {
            return L10n.tr("Connected to an isolated socket (MUX_SOCKET=\(socket)), so updates are not checked.", comment: "About page")
        }
        return nil
    }
}

/// The state read by Settings "About iMux" and the app menu "Check for iMux Updates…".
///
/// Sparkle's properties are not observable, so a copy is stored here and written through on change; `lastCheck` is re-read by `refresh()` each time Settings opens.
@MainActor
@Observable
public final class AppUpdates {
    public let version: String
    public let build: String
    /// nil = an update check is running.
    public let disabledReason: String?
    @ObservationIgnored private let driver: AppUpdateDriver?

    public private(set) var lastCheck: Date?
    public private(set) var canCheck = false
    public private(set) var phase: AppUpdatePhase = .idle
    /// Called when the engine wants to bring the update UI to the front; the coordinator wires it to "open Settings 'About iMux'".
    @ObservationIgnored public var onFocusRequest: (() -> Void)?

    /// A new version is waiting for the user: shows a hint on the left column's "Settings" (when a background check found it and automatic download is off).
    public var needsAttention: Bool {
        switch phase {
        case .available, .readyToInstall: true
        default: false
        }
    }

    public var automaticallyChecks: Bool {
        didSet { if driver?.automaticallyChecks != automaticallyChecks { driver?.automaticallyChecks = automaticallyChecks } }
    }

    public var automaticallyDownloads: Bool {
        didSet {
            if driver?.automaticallyDownloads != automaticallyDownloads {
                driver?.automaticallyDownloads = automaticallyDownloads
            }
        }
    }

    public init(version: String, build: String, driver: AppUpdateDriver?, disabledReason: String?) {
        self.version = version
        self.build = build
        self.driver = disabledReason == nil ? driver : nil
        self.disabledReason = driver == nil ? (disabledReason ?? L10n.tr("Update checking has not started.", comment: "About page")) : disabledReason
        self.automaticallyChecks = self.driver?.automaticallyChecks ?? false
        self.automaticallyDownloads = self.driver?.automaticallyDownloads ?? false
        self.driver?.onPhase = { [weak self] phase in
            guard let self else { return }
            if self.phase != phase { self.phase = phase }
            self.refresh()
        }
        self.driver?.onFocusRequest = { [weak self] in self?.onFocusRequest?() }
        refresh()
    }

    /// One that does not check for updates (tests, hosts other than `main.swift`).
    public static func disabled(_ reason: String? = nil) -> AppUpdates {
        AppUpdates(version: bundleVersion.short, build: bundleVersion.build, driver: nil,
                   disabledReason: reason ?? L10n.tr("Development build, so updates are not checked.", comment: "About page"))
    }

    /// The version number in this process's `Info.plist`; a bare binary (`swift run`) cannot read it and says "Development build".
    public static var bundleVersion: (short: String, build: String) {
        let info = Bundle.main.infoDictionary ?? [:]
        return ((info["CFBundleShortVersionString"] as? String) ?? L10n.tr("Development", comment: "App version when Info.plist has none"),
                (info["CFBundleVersion"] as? String) ?? "—")
    }

    public var isEnabled: Bool { driver != nil }

    /// "0.2.0 (build 812)".
    public var versionText: String { build == "—" ? version : "\(version)（build \(build)）" }

    public func refresh() {
        let last = driver?.lastCheck
        if lastCheck != last { lastCheck = last }
        let can = driver?.canCheck ?? false
        if canCheck != can { canCheck = can }
    }

    /// Do not check again while one is in progress or a new version is pending (clicking the app menu again only brings the version row to the front).
    public func checkNow() {
        guard let driver, driver.canCheck, !phase.isBusy, !needsAttention else { return }
        driver.checkNow()
        refresh()
    }

    public func respond(_ choice: AppUpdateChoice) {
        driver?.respond(choice)
    }
}
