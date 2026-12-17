import Foundation
import Testing
@testable import IMuxUI

@Suite("One-click tmux install: action choice and running")
@MainActor
struct TmuxInstallTests {
    private let brew = "/opt/homebrew/bin/brew"

    @Test("With Homebrew iMux runs brew itself; without it, hand over to the terminal; MacPorts and timeouts are not done on the user's behalf")
    func action() {
        #expect(TmuxInstallAction(TmuxProblem(.notFound, homebrew: brew))
                == .brew(path: brew, arguments: ["install", "tmux"]))
        #expect(TmuxInstallAction(TmuxProblem(.notFound, homebrew: nil)) == .homebrewInTerminal)
        #expect(TmuxInstallAction(TmuxProblem(.tooOld(version: "3.2", path: "/opt/homebrew/bin/tmux"), homebrew: brew))
                == .brew(path: brew, arguments: ["upgrade", "tmux"]))
        #expect(TmuxInstallAction(TmuxProblem(.tooOld(version: "2.8", path: "/usr/bin/tmux"), homebrew: brew))
                == .brew(path: brew, arguments: ["install", "tmux"]))
        #expect(TmuxInstallAction(TmuxProblem(.tooOld(version: "3.0", path: "/opt/local/bin/tmux"), homebrew: brew)) == nil)
        #expect(TmuxInstallAction(TmuxProblem(.unresponsive, homebrew: brew)) == nil)
        let prompt = RecoveryPrompt(status: .tmuxUnavailable(TmuxProblem(.notFound, homebrew: brew)))
        #expect(prompt?.installAction == .brew(path: brew, arguments: ["install", "tmux"]))
    }

    @Test("brew environment: PATH starts with the Homebrew prefix and includes system directories; the terminal script installs Homebrew first, then tmux")
    func environmentAndScript() {
        let env = TmuxInstallAction.environment(brew: "/usr/local/bin/brew", base: ["HOME": "/Users/x", "PATH": "/usr/bin"])
        #expect(env["PATH"]?.hasPrefix("/usr/local/bin:/usr/local/sbin:") == true)
        #expect(env["PATH"]?.contains("/usr/bin") == true && env["HOME"] == "/Users/x")
        let script = TmuxInstallAction.terminalScript(doneMessage: "ok")
        let install = script.range(of: "Homebrew/install/HEAD/install.sh")
        let tmux = script.range(of: "brew install tmux")
        #expect(install != nil && tmux != nil && install!.lowerBound < tmux!.lowerBound)
    }

    private func wait(_ runner: TmuxInstallRunner) async {
        for _ in 0..<200 where runner.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
    }

    @Test("Run: output is collected line by line (\\r also breaks a line), exit code 0 counts as success, and the completion callback gets the result")
    func runSucceeds() async {
        let runner = TmuxInstallRunner()
        var finished: TmuxInstallRunner.State?
        runner.run(executable: "/bin/sh", arguments: ["-c", "printf 'Downloading 10%%\\rDownloading 100%%\\nPouring tmux\\n'"],
                   environment: [:]) { finished = $0 }
        await wait(runner)
        for _ in 0..<40 where finished == nil { try? await Task.sleep(for: .milliseconds(25)) }
        #expect(runner.state == .succeeded && finished == .succeeded)
        #expect(runner.log.contains("Pouring tmux") && runner.log.contains("Downloading 100%"))
    }

    @Test("Run: a non-zero exit code is a failure; after cancellation the state is cancelled")
    func runFailsAndCancels() async {
        let failing = TmuxInstallRunner()
        failing.run(executable: "/bin/sh", arguments: ["-c", "echo 'Error: no bottle'; exit 3"], environment: [:])
        await wait(failing)
        #expect(failing.state == .failed(exitCode: 3))
        #expect(failing.log.contains("Error: no bottle"))

        let slow = TmuxInstallRunner()
        slow.run(executable: "/bin/sleep", arguments: ["30"], environment: [:])
        #expect(slow.isRunning)
        slow.cancel()
        await wait(slow)
        #expect(slow.state == .cancelled)
    }
}
