import Foundation
import Testing
@testable import IMuxUI

@Suite("iMux in-app update: policy and state")
@MainActor
struct AppUpdatesTests {
    private let configured: [String: Any] = [
        "SUFeedURL": "https://imux-release.inventowise.com/appcast.xml",
        "SUPublicEDKey": "XdLeIoS/DF9U+Ub5+5IFab8iyLMCvqnfJPKNbM6cae0=",
    ]

    @Test("release build (/Applications, update feed configured, default socket) starts")
    func enabledOnlyForReleaseBuilds() {
        #expect(AppUpdatePolicy.disabledReason(bundlePath: "/Applications/iMux.app", infoPlist: configured,
                                               environment: [:]) == nil)
        #expect(AppUpdatePolicy.disabledReason(bundlePath: "/Applications/iMux.app", infoPlist: configured,
                                               environment: ["MUX_SOCKET": "default"]) == nil)
    }

    @Test("does not start: no update feed or public key, run from .build, isolated socket")
    func disabledForDevBuilds() {
        let noKey = AppUpdatePolicy.disabledReason(bundlePath: "/Applications/iMux.app",
                                                   infoPlist: ["SUFeedURL": "https://x"], environment: [:])
        #expect(noKey?.contains("no update feed") == true)
        let fromBuild = AppUpdatePolicy.disabledReason(
            bundlePath: "/Users/me/mux/.build/iMux.app", infoPlist: configured, environment: [:])
        #expect(fromBuild?.contains("source directory") == true)
        let isolated = AppUpdatePolicy.disabledReason(bundlePath: "/Applications/iMux.app", infoPlist: configured,
                                                      environment: ["MUX_SOCKET": "imux-dev"])
        #expect(isolated?.contains("imux-dev") == true)
        // Exception for the end-to-end update test (scripts/update-e2e.sh): only the isolated-socket condition is waived.
        #expect(AppUpdatePolicy.disabledReason(bundlePath: "/tmp/e2e/iMux.app", infoPlist: configured,
                                               environment: ["MUX_SOCKET": "imux-e2e", "IMUX_UPDATE_E2E": "1"]) == nil)
        #expect(AppUpdatePolicy.disabledReason(bundlePath: "/x/.build/iMux.app", infoPlist: configured,
                                               environment: ["IMUX_UPDATE_E2E": "1"]) != nil)
    }

    final class FakeDriver: AppUpdateDriver {
        var automaticallyChecks = true
        var automaticallyDownloads = false
        var lastCheck: Date? = Date(timeIntervalSince1970: 1_000)
        var canCheck = true
        var checks = 0
        var choices: [AppUpdateChoice] = []
        var onPhase: ((AppUpdatePhase) -> Void)?
        var onFocusRequest: (() -> Void)?
        func checkNow() { checks += 1 }
        func respond(_ choice: AppUpdateChoice) { choices.append(choice) }
    }

    /// "Check goes through the engine" is covered by phaseFlow (when idle, checkNow reaches the engine).
    @Test("switch writes through to the engine; the version text carries the build number")
    func writesThrough() {
        let driver = FakeDriver()
        let updates = AppUpdates(version: "0.2.0", build: "812", driver: driver, disabledReason: nil)
        #expect(updates.isEnabled && updates.automaticallyChecks && !updates.automaticallyDownloads)
        #expect(updates.lastCheck == Date(timeIntervalSince1970: 1_000))
        updates.automaticallyDownloads = true
        #expect(driver.automaticallyDownloads)
        #expect(updates.versionText == "0.2.0（build 812）")
    }

    @Test("does not touch the engine when there is a reason not to start; menu item is unavailable")
    func disabledIgnoresDriver() {
        let driver = FakeDriver()
        let updates = AppUpdates(version: "0.2.0", build: "812", driver: driver, disabledReason: "development build")
        #expect(!updates.isEnabled)
        updates.checkNow()
        #expect(driver.checks == 0)
        #expect(AppUpdates.disabled().disabledReason != nil)
    }

    @Test("engine progress is written to phase; no repeated check while in progress or with a pending new version; the choice is passed to the engine")
    func phaseFlow() {
        let driver = FakeDriver()
        let updates = AppUpdates(version: "0.2.1", build: "522", driver: driver, disabledReason: nil)
        #expect(updates.phase == .idle && !updates.needsAttention)
        driver.onPhase?(.checking)
        #expect(updates.phase == .checking)
        updates.checkNow()
        #expect(driver.checks == 0)
        driver.onPhase?(.available(version: "0.2.2"))
        #expect(updates.needsAttention)
        updates.checkNow()
        #expect(driver.checks == 0)
        updates.respond(.install)
        #expect(driver.choices == [.install])
        driver.onPhase?(.upToDate)
        updates.checkNow()
        #expect(driver.checks == 1)
        var focused = 0
        updates.onFocusRequest = { focused += 1 }
        driver.onFocusRequest?()
        #expect(focused == 1)
    }

    @Test("version row description: every step has text, download carries a percentage, the result stays")
    func rowText() {
        let last = Date(timeIntervalSince1970: 1_000)
        #expect(AppUpdateRowText.detail(.idle, lastCheck: nil) == AppUpdateRowText.lastCheckText(nil))
        #expect(AppUpdateRowText.detail(.upToDate, lastCheck: last).hasSuffix(AppUpdateRowText.lastCheckText(last)))
        #expect(AppUpdateRowText.detail(.downloading(version: "0.2.2", fraction: 0.456), lastCheck: nil).contains("45%"))
        #expect(AppUpdateRowText.detail(.available(version: "0.2.2"), lastCheck: nil).contains("0.2.2"))
        #expect(AppUpdateRowText.detail(.failed(message: "offline"), lastCheck: nil).contains("offline"))
        #expect(AppUpdatePhase.installing(version: "0.2.2").isBusy && !AppUpdatePhase.failed(message: "x").isBusy)
    }
}
