import Foundation
import Testing
@testable import TmuxCore
@testable import TmuxRender

/// Claude Code acceptance. Not run by default — needs claude installed locally, and starts a real session.
/// Trigger explicitly with `MUX_ACCEPT=1 swift test --filter ClaudeCodeAcceptance`.
///
/// Deliberately **does not press Enter to submit**: all assertions are made at the input-box level,
/// so the input pipeline can be verified without sending any request to the API.
extension IntegrationSuite {
    @Suite("Claude Code acceptance",
           .enabled(if: ProcessInfo.processInfo.environment["MUX_ACCEPT"] != nil))
    @MainActor
    struct ClaudeCodeAcceptance {

        /// Starts an isolated session running claude, attaches and rebuilds the screen.
        private func launch(extendedKeys: Bool) async throws
            -> (TmuxHarness, TmuxControlClient, PaneTerminalSession, Task<Void, Never>) {
            let harness = try TmuxHarness()
            try harness.cli(["new-session", "-d", "-s", "claude", "-x", "120", "-y", "40",
                             "/opt/homebrew/bin/claude"])
            if extendedKeys {
                try harness.cli(["set-option", "-g", "extended-keys", "on"])
            }

            let client = TmuxControlClient(config: .init(
                tmuxPath: harness.tmuxPath, socketName: harness.socketName,
                sessionName: "claude", rows: 40, cols: 120))
            try await client.connect()

            let session = PaneTerminalSession(paneID: "%0", cols: 120, rows: 40)
            // // The incremental stream must be masked during the rebuild. The same principle as the pause resync in §18:
            // // feeding increments while capturing for the rebuild means the starting point is not in place, and the screen would be offset as a whole.
            let gate = FeedGate()
            let pump = Task {
                for await message in client.events {
                    switch message {
                    case .output(let p, let bytes) where p == "%0",
                         .extendedOutput(let p, _, let bytes) where p == "%0":
                        if await gate.isOpen { session.feed(bytes) }
                    default: break
                    }
                }
            }

            // // Wait for Claude Code to draw its UI. Poll with the cheap capture,
            // // **never** call restore repeatedly — it is a one-shot rebuild, and feeding it again would mess up the screen.
            var ready = false
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(500))
                let probe = try await client.run("capture-pane -p -t %0")
                if probe.text.contains("Claude Code") { ready = true; break }
            }
            #expect(ready, "Claude Code's UI did not appear within 30 seconds")

            // // After the UI is ready, rebuild once, and only then open the gate to the incremental stream.
            let snapshot = try await TmuxSnapshot.fetch(using: client)
            if let info = snapshot.pane("%0") {
                try await PaneStateRestorer.restore(pane: info, into: session, using: client)
            }
            await gate.open()
            return (harness, client, session, pump)
        }

        /// Gate that shuts off incremental feeding during the rebuild.
        private actor FeedGate {
            private(set) var isOpen = false
            func open() { isOpen = true }
        }

        private func settle(_ session: PaneTerminalSession,
                            contains needle: String,
                            within seconds: Int = 6) async throws -> Bool {
            for _ in 0..<(seconds * 10) {
                try await Task.sleep(for: .milliseconds(100))
                if session.snapshot.plainText.contains(needle) { return true }
            }
            return false
        }

        @Test("UI rebuild · text echo · CJK · paste · Ctrl+C")
        func inputPipelineAgainstClaudeCode() async throws {
            let (harness, client, session, pump) = try await launch(extendedKeys: false)
            defer { pump.cancel(); harness.kill() }
            defer { Task { await client.disconnect() } }

            let initial = session.snapshot.plainText
            print("=== 1. attach initial screen (non-empty lines \(initial.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count)) ===")
            print(initial.split(separator: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .prefix(4).joined(separator: "\n"))
            #expect(initial.contains("Claude Code"), "attach rebuild did not get the Claude Code UI")

            // // 2. ASCII text echo
            let ascii = "acceptance-ascii-\(Int.random(in: 1000...9999))"
            _ = try await client.run(TmuxInput.textCommand(ascii, pane: "%0"))
            let asciiOK = try await settle(session, contains: ascii)
            #expect(asciiOK, "ASCII text did not appear in the input box")

            // 3. CJK
            _ = try await client.run(TmuxInput.textCommand("中文测试", pane: "%0"))
            let cjkOK = try await settle(session, contains: "中文测试")
            #expect(cjkOK, "CJK not rendered correctly (the wide-character continuation cell should be skipped by plainText)")

            // // 4. Paste (buffer channel, with punctuation and quotes — exactly the characters that break send-keys string assembly)
            let pasted = "paste;with\"quotes\"and{braces}"
            for command in TmuxInput.pasteCommands(pasted, pane: "%0") {
                _ = try await client.run(command)
            }
            let pasteOK = try await settle(session, contains: "paste;with")
            #expect(pasteOK, "pasted content did not appear or was broken by tmux command syntax")
            print("=== 4. screen excerpt after paste ===")
            print(session.snapshot.plainText.split(separator: "\n")
                    .filter { $0.contains("paste") || $0.contains(ascii) }
                    .joined(separator: "\n"))

            // // 5. Ctrl+C clears the input box
            _ = try await client.run(TmuxInput.keyCommand(.control("c"), pane: "%0"))
            try await Task.sleep(for: .seconds(2))
            let cleared = !session.snapshot.plainText.contains(ascii)
            print("=== 5. input box cleared after Ctrl+C: \(cleared) ===")
            #expect(cleared, "Ctrl+C did not clear the input box")
        }

        /// Shift+Enter is a key dependency of Claude Code, and is directly affected by the server-side extended-keys.
        /// Test with it off and on separately, to measure the difference rather than assume it.
        @Test("Relationship between Shift+Enter and extended-keys", arguments: [false, true])
        func shiftEnterBehaviour(extendedKeys: Bool) async throws {
            let (harness, client, session, pump) = try await launch(extendedKeys: extendedKeys)
            defer { pump.cancel(); harness.kill() }
            defer { Task { await client.disconnect() } }

            let head = "AAA\(Int.random(in: 1000...9999))"
            let tail = "BBB\(Int.random(in: 1000...9999))"

            _ = try await client.run(TmuxInput.textCommand(head, pane: "%0"))
            _ = try await settle(session, contains: head)
            _ = try await client.run(TmuxInput.keyCommand(.shiftEnter, pane: "%0"))
            try await Task.sleep(for: .milliseconds(800))
            _ = try await client.run(TmuxInput.textCommand(tail, pane: "%0"))
            _ = try await settle(session, contains: tail)

            let rendered = session.snapshot.plainText.split(separator: "\n").map(String.init)
            let headRow = rendered.firstIndex { $0.contains(head) }
            let tailRow = rendered.firstIndex { $0.contains(tail) }
            let mode = extendedKeys ? "on" : "off"
            print("""
            === Shift+Enter (extended-keys=\(mode)) ===
              head line number: \(headRow.map(String.init) ?? "missing")
              tail line number: \(tailRow.map(String.init) ?? "missing")
            """)

            // // Not submitted: both pieces of text are still in the input box.
            #expect(headRow != nil, "Shift+Enter submitted the content (extended-keys=\(mode))")
            #expect(tailRow != nil, "input after the line break did not reach the input box (extended-keys=\(mode))")
            // // A line break really was inserted: the two pieces fall on different lines.
            if let h = headRow, let t = tailRow {
                #expect(t > h, "Shift+Enter inserted no line break, the two pieces of text are still on the same line (extended-keys=\(mode))")
            }
        }
    }
}
