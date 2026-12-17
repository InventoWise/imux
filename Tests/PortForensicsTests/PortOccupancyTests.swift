import Foundation
import Testing
@testable import PortForensics

/// `KillGuard.stillMatches` is the last check before killing, and directly decides whether "the process killed on pressing the button is
/// the one you saw" — pids get reused, so pid equality alone isn't reliable. It is tested here directly against the signature,
/// without going through any caller (Task 5 is when the call gets actually wired up), making sure the check logic itself stands first.
struct KillGuardTests {
    private static let listener = Listener(pid: 57117, ppid: 1, user: "tester",
                                           commandName: "node", addresses: ["*:13000"])

    private static func facts(pid: Int32 = 57117, user: String = "tester",
                              command: String = "node server.js") -> ProcessFacts {
        ProcessFacts(pid: pid, ppid: 1, user: user, command: command)
    }

    @Test("Same start time → the same process, let through")
    func matchesWhenStartedAtEqual() {
        #expect(KillGuard.stillMatches(Self.listener, current: Self.facts(),
                                       capturedStartedAt: "Thu Aug 14 10:00:00 2026",
                                       currentStartedAt: "Thu Aug 14 10:00:00 2026"))
    }

    @Test("Different start time → pid was reused, must refuse — this is the entire reason for this change")
    func rejectsWhenStartedAtDiffers() {
        // // Typical scenario: restart a dev server, pid reuse, same user, command line still contains "node",
        // // but it is a newly started process — only the start time can see through this.
        #expect(!KillGuard.stillMatches(Self.listener, current: Self.facts(),
                                        capturedStartedAt: "Thu Aug 14 10:00:00 2026",
                                        currentStartedAt: "Thu Aug 14 10:05:32 2026"))
    }

    @Test("Start time was never captured on either side → fall back to command-name matching rather than refusing outright", arguments: [
        (nil, "Thu Aug 14 10:00:00 2026"),
        (nil, nil),
    ] as [(String?, String?)])
    func fallsBackToCommandMatchWhenStartedAtMissing(captured: String?, current: String?) {
        // // These two groups never captured capturedStartedAt — "the best we can do",
        // // which is a different thing from "captured and then lost"; see rejectsWhenStartedAtWasCapturedButNowMissing below.
        #expect(KillGuard.stillMatches(Self.listener, current: Self.facts(),
                                       capturedStartedAt: captured, currentStartedAt: current))
    }

    @Test("Start time was captured before and can't be now → refuse, don't fall back to command-name matching")
    func rejectsWhenStartedAtWasCapturedButNowMissing() {
        // // `currentStartedAt == nil` comes from the startedAt(pid:) probe timing out
        // // (`guard !r.timedOut else { return nil }` in PortForensicsModel.startedAt),
        // // with the meaning "couldn't find out this time", not "this signal never existed".
        // // Getting a start time when the panel rendered and suddenly not when the button is pressed is a sign that the probe is broken or the process
        // // state changed — exactly the asymmetric combination to block; falling back to command-name matching would be fail-open,
        // // which isn't acceptable at the place that decides whether to send SIGTERM.
        #expect(!KillGuard.stillMatches(Self.listener, current: Self.facts(),
                                        capturedStartedAt: "Thu Aug 14 10:00:00 2026",
                                        currentStartedAt: nil))
    }

    @Test("Any mismatch of pid / user / command name → refuse, regardless of start time", arguments: [
        ProcessFacts(pid: 99999, ppid: 1, user: "tester", command: "node server.js"),
        ProcessFacts(pid: 57117, ppid: 1, user: "someoneelse", command: "node server.js"),
        ProcessFacts(pid: 57117, ppid: 1, user: "tester", command: "python server.py"),
    ])
    func rejectsWhenBasicFactsMismatch(current: ProcessFacts) {
        // // Give the same start time — proves the refusal was made by the basic three-item check, not by the start time comparison.
        #expect(!KillGuard.stillMatches(Self.listener, current: current,
                                        capturedStartedAt: "same", currentStartedAt: "same"))
    }

    @Test("current is nil (the process is gone) → refuse")
    func rejectsWhenCurrentIsNil() {
        #expect(!KillGuard.stillMatches(Self.listener, current: nil,
                                        capturedStartedAt: "same", currentStartedAt: "same"))
    }
}
