import AppKit
import IMuxUI
import os
import Sparkle

// Sparkle integration (spec 2026-10-16-imux-in-app-update §5, §6). Only `main.swift` calls `makeAppUpdates()`.
//
// Sparkle's standard UI (`SPUStandardUpdaterController`) is not used: its "up to date", "new version found" and "install and relaunch"
// are all separate windows, which on multiple displays appear on another screen, so the user thinks iMux is stuck (owner decision, 2026-10-18). Here we implement
// `SPUUserDriver` ourselves; every step becomes an `AppUpdatePhase`, shown in the version row of the Settings "About iMux" page, with no window opened.
//
// "Install and relaunch" goes through `NSApp.terminate`, so the cleanup in `applicationWillTerminate` runs as usual (restoring
// detach-on-destroy, writing the command book to disk); the tmux server does not exit with iMux, and after relaunch it attaches back to the original sessions.

private let log = Logger(subsystem: "com.inventowise.imux", category: "update")

@MainActor
final class SparkleUpdateDriver: NSObject, AppUpdateDriver, SPUUserDriver {
    private var updater: SPUUpdater!

    var onPhase: ((AppUpdatePhase) -> Void)?
    var onFocusRequest: (() -> Void)?

    /// The step where Sparkle waits for the user's answer (new version found / downloaded and ready to install).
    private var pendingReply: ((SPUUserUpdateChoice) -> Void)?
    /// Cancellation of the check or download in progress.
    private var cancellation: (() -> Void)?
    /// The user has already clicked "Install and Relaunch": after the download no second prompt, install directly.
    private var installRequested = false
    private var version = ""
    private var expectedLength: UInt64 = 0
    private var receivedLength: UInt64 = 0
    private var lastPercent = -1
    private var phase: AppUpdatePhase = .idle {
        didSet { if phase != oldValue { onPhase?(phase) } }
    }

    /// Throws when Sparkle cannot start (misconfigured Info.plist, incomplete bundle); `makeAppUpdates` shows the reason in "About iMux".
    init(bundle: Bundle) throws {
        super.init()
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: nil)
        try updater.start()
    }

    var automaticallyChecks: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloads: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    var lastCheck: Date? { updater.lastUpdateCheckDate }
    var canCheck: Bool { updater.canCheckForUpdates }

    func checkNow() { updater.checkForUpdates() }

    func respond(_ choice: AppUpdateChoice) {
        switch choice {
        case .install:
            installRequested = true
            reply(.install)
        case .later:
            reply(.dismiss)
            phase = .idle
        case .skip:
            reply(.skip)
            phase = .idle
        case .cancel:
            let cancel = cancellation
            cancellation = nil
            installRequested = false
            phase = .idle
            cancel?()
        }
    }

    private func reply(_ choice: SPUUserUpdateChoice) {
        let reply = pendingReply
        pendingReply = nil
        reply?(choice)
    }

    // MARK: - SPUUserDriver

    /// On the second launch Sparkle asks "check for updates automatically?". We do not ask: default on, with a switch in Settings.
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        phase = .checking
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancellation = nil
        version = appcastItem.displayVersionString
        // An entry with only a release-notes page and no installer: we cannot install it for the user, so just open the notes page.
        if appcastItem.isInformationOnlyUpdate {
            if let url = appcastItem.infoURL { NSWorkspace.shared.open(url) }
            reply(.dismiss)
            return
        }
        pendingReply = reply
        switch state.stage {
        case .notDownloaded:
            phase = .available(version: version)
        case .downloaded, .installing:
            // Already downloaded in the background ("automatic download" is on): clicking "Install and Relaunch" installs directly.
            phase = .readyToInstall(version: version)
        @unknown default:
            phase = .available(version: version)
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        cancellation = nil
        phase = .upToDate
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        log.error("update failed: \(error.localizedDescription, privacy: .public)")
        cancellation = nil
        installRequested = false
        phase = .failed(message: error.localizedDescription)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        expectedLength = 0
        receivedLength = 0
        lastPercent = -1
        phase = .downloading(version: version, fraction: nil)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedLength = expectedContentLength
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedLength += length
        guard expectedLength > 0 else { return }
        // Every data chunk triggers a callback; only emit when the percentage changed, so the UI does not redraw hundreds of times per second.
        let fraction = min(1, Double(receivedLength) / Double(expectedLength))
        let percent = Int(fraction * 100)
        guard percent != lastPercent else { return }
        lastPercent = percent
        phase = .downloading(version: version, fraction: fraction)
    }

    func showDownloadDidStartExtractingUpdate() {
        cancellation = nil
        phase = .preparing(version: version)
    }

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if installRequested {
            reply(.install)
            return
        }
        pendingReply = reply
        phase = .readyToInstall(version: version)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        phase = .installing(version: version)
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {
        onFocusRequest?()
    }

    /// One update round ended (including after the user chose "Later", no new version, or an error). Result-type states are kept for the user to see.
    func dismissUpdateInstallation() {
        pendingReply = nil
        cancellation = nil
        installRequested = false
        switch phase {
        case .upToDate, .failed, .installing: break
        default: phase = .idle
        }
    }
}

/// Decide per `AppUpdatePolicy` whether to start Sparkle. Development builds (source directory, isolated socket, no update feed configured) do not.
@MainActor
public func makeAppUpdates() -> AppUpdates {
    let bundle = Bundle.main
    var reason = AppUpdatePolicy.disabledReason(
        bundlePath: bundle.bundlePath, infoPlist: bundle.infoDictionary ?? [:],
        environment: ProcessInfo.processInfo.environment)
    var driver: SparkleUpdateDriver?
    if reason == nil {
        do {
            driver = try SparkleUpdateDriver(bundle: bundle)
        } catch {
            log.error("updater failed to start: \(error.localizedDescription, privacy: .public)")
            reason = error.localizedDescription
        }
    }
    let version = AppUpdates.bundleVersion
    return AppUpdates(version: version.short, build: version.build, driver: driver, disabledReason: reason)
}
