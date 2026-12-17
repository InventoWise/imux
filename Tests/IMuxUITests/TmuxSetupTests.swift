import Foundation
import Testing
@testable import IMuxUI

@Suite("tmux unavailable page: copyable commands by cause and Homebrew")
@MainActor
struct TmuxSetupTests {
    private let brewArm = "/opt/homebrew/bin/brew"

    @Test("Homebrew is recognized only under the two official prefixes")
    func detectsHomebrew() {
        #expect(TmuxProblem.detect(.notFound, isExecutable: { $0 == "/usr/local/bin/brew" }).homebrew
                == "/usr/local/bin/brew")
        #expect(TmuxProblem.detect(.notFound, isExecutable: { _ in false }).homebrew == nil)
    }

    @Test("tmux not installed: with Homebrew give brew install; without it, point to brew.sh first")
    func notFound() {
        let withBrew = TmuxSetupAdvice(TmuxProblem(.notFound, homebrew: brewArm))
        #expect(withBrew.command == "brew install tmux" && withBrew.link == nil)
        #expect(withBrew.detail.contains("3.3"))
        let noBrew = TmuxSetupAdvice(TmuxProblem(.notFound, homebrew: nil))
        #expect(noBrew.command == "brew install tmux" && noBrew.link == TmuxSetupAdvice.homebrewSite)
        #expect(noBrew.detail.contains("brew.sh"))
    }

    @Test("Version too old: Homebrew installs upgrade, MacPorts installs use port, the system-bundled one gets a separate install with a note on PATH")
    func tooOld() {
        let brewOld = TmuxSetupAdvice(TmuxProblem(.tooOld(version: "3.2a", path: "/opt/homebrew/bin/tmux"),
                                                  homebrew: brewArm))
        #expect(brewOld.command == "brew upgrade tmux")
        #expect(brewOld.detail.contains("3.2a") && brewOld.detail.contains("/opt/homebrew/bin/tmux"))
        #expect(brewOld.note != nil, "it must say that upgrading does not affect the running server")

        let intel = TmuxSetupAdvice(TmuxProblem(.tooOld(version: "3.1", path: "/usr/local/bin/tmux"),
                                                homebrew: "/usr/local/bin/brew"))
        #expect(intel.command == "brew upgrade tmux")

        let ports = TmuxSetupAdvice(TmuxProblem(.tooOld(version: "3.0", path: "/opt/local/bin/tmux"),
                                                homebrew: brewArm))
        #expect(ports.command == "sudo port selfupdate && sudo port upgrade tmux")

        let system = TmuxSetupAdvice(TmuxProblem(.tooOld(version: "2.8", path: "/usr/bin/tmux"), homebrew: brewArm))
        #expect(system.command == "brew install tmux")
        #expect(system.note?.contains("/usr/bin") == true)

        let systemNoBrew = TmuxSetupAdvice(TmuxProblem(.tooOld(version: "2.8", path: "/usr/bin/tmux"), homebrew: nil))
        #expect(systemNoBrew.link == TmuxSetupAdvice.homebrewSite)
    }

    @Test("tmux -V timeout: no command is given, and it suggests re-checking later")
    func unresponsive() {
        let advice = TmuxSetupAdvice(TmuxProblem(.unresponsive, homebrew: brewArm))
        #expect(advice.command == nil && advice.note != nil)
    }

    @Test("Recovery page: when tmux is unavailable the retry button is called \"Check Again\", other states are still \"Reconnect\"")
    func retryTitle() throws {
        let unavailable = try #require(RecoveryPrompt(status: .tmuxUnavailable(TmuxProblem(.notFound, homebrew: nil))))
        let failed = try #require(RecoveryPrompt(status: .failed("x")))
        #expect(unavailable.retryTitle != failed.retryTitle)
    }
}

@Suite("Left-column empty state follows the connection state")
@MainActor
struct SidebarEmptyStateTests {
    @Test("When tmux is unavailable / disconnected / connecting, don't tell the user to type tmux new in a terminal; only give the command when there really is no session")
    func followsStatus() {
        let unavailable = SidebarEmptyState(status: .tmuxUnavailable(TmuxProblem(.notFound, homebrew: nil)))
        #expect(!(unavailable.detail ?? "").contains("tmux new") && !unavailable.detailIsCommand)
        #expect(!(SidebarEmptyState(status: .failed("x")).detail ?? "").contains("tmux new"))
        #expect(SidebarEmptyState(status: .connecting).detail == nil)
        let empty = SidebarEmptyState(status: .noSessions)
        #expect(empty.detail?.contains("tmux new") == true && empty.detailIsCommand)
    }
}
