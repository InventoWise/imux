import Foundation
import Testing
@testable import CommandBook

@Suite("Launch plan")
struct LaunchPlannerTests {
    @Test("window name: program name plus the first non-option argument, at most 24 characters", arguments: [
        ("pnpm dev", "pnpm dev"),
        ("ngrok http --url=cheliform-rolland-indirect.ngrok-free.dev 13000", "ngrok http"),
        ("bash ./acme/run-all.sh", "bash run-all.sh"),
        ("ssh ec2-user@ccp-prod-na", "ssh ec2-user@ccp-prod-na"),
        ("/opt/homebrew/bin/redis-server", "redis-server"),
        ("python3 manage.py runserver-with-a-very-long-name", "python3 manage.py"),
        ("node averyveryveryverylongscriptname.js", "node averyveryveryveryl…"),
    ])
    func windowName(command: String, expected: String) {
        #expect(LaunchPlanner.windowName(for: command) == expected)
    }

    @Test("Only ticked ones that need no completion; those with a target session first; window names follow the command, the original window name only used to recognize reusable ones; starting directory passed through")
    func items() {
        // // sessionPath: when restoring from the auto backup, creating a session needs the original session_path, which the plan must not drop.
        let a = RestartOffer.Item(entryID: UUID(), command: "pnpm dev", cwd: "/a", session: nil,
                                  window: nil, needsCompletion: false, sessionPath: "/home/api")
        let b = RestartOffer.Item(entryID: UUID(), command: "ssh h", cwd: "/", session: "ccpprodna",
                                  window: "prod", needsCompletion: false)
        let c = RestartOffer.Item(entryID: UUID(), command: "x --token ‹需补全›", cwd: "/", session: nil,
                                  window: nil, needsCompletion: true)
        let d = RestartOffer.Item(entryID: UUID(), command: "ngrok http", cwd: "/", session: nil,
                                  window: nil, needsCompletion: false)
        let offer = RestartOffer(items: [a, b, c, d], headline: "", staleNote: nil, newestLossAt: Date())
        let result = LaunchPlanner.items(from: offer, selected: [a.entryID, b.entryID, c.entryID])
        #expect(result.map(\.entryID) == [b.entryID, a.entryID])
        #expect(result.first?.windowName == "ssh h")
        #expect(result.first?.reuseWindowName == "prod")
        #expect(result.allSatisfy { !$0.restoresLayout })
        #expect(result.last?.session == nil)
        #expect(result.map(\.sessionPath) == [nil, "/home/api"])
    }

    @Test("Restored from the auto backup: keep the original window name, rebuild as it was; the user-given name takes priority over deriving from the command")
    func backupAndTitle() {
        let backup = RestartOffer.Item(entryID: UUID(), command: "pnpm dev", cwd: "/a", session: "api",
                                       window: "srv", needsCompletion: false, restoresLayout: true)
        let titled = RestartOffer.Item(entryID: UUID(), command: "ngrok http 13000", cwd: "/", session: nil,
                                       window: nil, needsCompletion: false, title: "隧道")
        let offer = RestartOffer(items: [backup, titled], headline: "", staleNote: nil, newestLossAt: Date())
        let result = LaunchPlanner.items(from: offer, selected: [backup.entryID, titled.entryID])
        #expect(result.map(\.windowName) == ["srv", "隧道"])
        #expect(result.map(\.restoresLayout) == [true, false])
    }

    @Test("Name of a newly opened session: tmux turns . and : into _, so do it first; a duplicate name gets -2, -3")
    func sessionNames() {
        #expect(LaunchPlanner.sessionName(for: "pnpm drizzle:migrate-pr…") == "pnpm drizzle_migrate-pr…")
        #expect(LaunchPlanner.sessionName(for: "node server.js") == "node server_js")
        #expect(LaunchPlanner.uniqueSessionName("ngrok http", existing: []) == "ngrok http")
        #expect(LaunchPlanner.uniqueSessionName("ngrok http", existing: ["ngrok http", "ngrok http-2"]) == "ngrok http-3")
    }
}
