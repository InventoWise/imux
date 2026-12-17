import Foundation
import Testing
@testable import TmuxCore

extension IntegrationSuite {
    /// Whether non-ASCII window names / pane titles / working directories can be read back as is.
    ///
    /// Defect scene: the user renamed a tab to Chinese and the UI showed `______`. **Storing Chinese in tmux is
    /// fine** — the broken side is the reader. tmux's format expansion (`#{window_name}`,
    /// `#{pane_title}`, `#{pane_current_path}` all included) decides, according to whether the **client that issued the command**
    /// has declared UTF-8, between outputting as is and vis-encoding every non-ASCII byte to `_`.
    /// And when `PTYTransport` spawns `tmux -CC` it sets no environment at all, inheriting the environment of a macOS GUI
    /// app, which usually doesn't even have `LANG`.
    ///
    /// These two tests are deliberately a pair: the main test proves the fix works, and the control experiment proves that **this machine really
    /// reproduces the defect** — otherwise the main test might just happen to be green.
    @Suite("Non-ASCII names and locale")
    final class LocaleTests {
        let harness: TmuxHarness

        init() throws {
            harness = try TmuxHarness()
            try harness.makeSession(name: "t")
            // // The write side isn't affected by locale (measured: a C-locale client stores the Chinese bytes
            // // as is anyway), so writing with the harness's default environment is fine here.
            try harness.cli(["rename-window", "-t", "t:0", chineseName])
        }

        deinit { harness.kill() }

        let chineseName = "编辑器"

        /// Reproduces the environment of a GUI app launched from Finder / Dock: `LANG` / `LC_ALL` / `LC_CTYPE`
        /// are all absent.
        ///
        /// **Must be stripped**: when running `swift test` from a shell the test process usually has
        /// `LANG=…UTF-8`, and without stripping, this test would measure "whether the terminal running the tests
        /// set LANG", not our fix — it would stay green even with the fix deleted.
        private var guiLikeEnvironment: [String: String] {
            var env = ProcessInfo.processInfo.environment
            for key in ["LANG", "LC_ALL", "LC_CTYPE"] { env.removeValue(forKey: key) }
            return env
        }

        /// Reads the window name with a one-shot CLI client, the environment fully specified by the caller.
        /// It goes through the **same** format expansion as the control client, but through none of our code,
        /// so it can serve as independent corroboration.
        private func readWindowNameViaCLI(environment: [String: String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: harness.tmuxPath)
            process.arguments = ["-L", harness.socketName,
                                 "list-windows", "-t", "t", "-F", "#{window_name}"]
            process.environment = environment
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // // MARK: - Control experiment

        /// Removing the locale hardening must turn it red — this pins "turning red" itself into an assertion.
        ///
        /// Without it the main test has an easily overlooked false-green risk: if one day tmux changes its default behavior,
        /// or some layer of this machine's environment quietly adds UTF-8, the main test would **still pass
        /// after the hardening code is deleted**. This test directly asserts "in a bare environment it really is underscores", and once the defect itself
        /// can't be reproduced it goes red first, saying out loud that the main test has lost its discriminating power.
        @Test("Control experiment: for the same name, the locale decides whether it is Chinese or underscores")
        func localeIsWhatDecidesTheOutcome() throws {
            let bare = guiLikeEnvironment
            let withoutHardening = try readWindowNameViaCLI(environment: bare)
            #expect(withoutHardening != chineseName,
                    "Chinese was read back in a bare environment — defect B can't be reproduced on this machine, so the main test has lost its discriminating power")
            #expect(withoutHardening.allSatisfy { $0 == "_" },
                    "the result in a bare environment isn't all underscores, got [\(withoutHardening)] — the mechanism doesn't match the record")

            let hardened = try readWindowNameViaCLI(environment: TmuxLocale.utf8Hardened(bare))
            #expect(hardened == chineseName,
                    "the hardened environment still can't read back the Chinese, got [\(hardened)]")
        }

        // // MARK: - Main test

        /// One control connection reads back three free-text fields. The impact isn't just the tab name: all free-text fields that go through format expansion
        /// are hit — the sidebar shows `#{pane_current_path}`, and a Chinese project directory
        /// would likewise turn into underscores. (Originally window name and pane title were two tests, each opening a connection,
        /// and the test name mentioned the working directory without asserting it.)
        @Test("The control client reads back the Chinese window name, pane title and working directory in a GUI environment without LANG")
        func controlClientReadsNonASCIIFreeTextFields() async throws {
            let dirName = "中文目录-\(UUID().uuidString.prefix(8))"
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(dirName)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            // // Make the pane's shell restart in the Chinese-named directory; set the title after respawn so the shell doesn't overwrite it.
            try harness.cli(["respawn-pane", "-k", "-t", "%0", "-c", dir.path])
            try harness.cli(["select-pane", "-t", "%0", "-T", "中文标题"])

            var config = TmuxControlClient.Config(
                tmuxPath: harness.tmuxPath,
                socketName: harness.socketName,
                sessionName: "t")
            config.environment = guiLikeEnvironment

            let client = TmuxControlClient(config: config)
            try await client.connect()
            let windows = try await client.run("list-windows -t t -F \"#{window_name}\"")
            // // Title and path are fixed values containing no separator; the path goes in the last field.
            let panes = try await client.run(
                "list-panes -t t -F \"#{pane_title}|#{pane_current_path}\"")
            await client.disconnect()

            #expect(!windows.isError)
            #expect(windows.text == chineseName,
                    "the window name wasn't read back as is, got [\(windows.text)]")
            let fields = panes.text.split(separator: "|", maxSplits: 1).map(String.init)
            try #require(fields.count == 2, "got [\(panes.text)]")
            #expect(fields[0] == "中文标题", "the pane title wasn't read back as is, got [\(fields[0])]")
            #expect(fields[1].hasSuffix("/" + dirName),
                    "the working directory wasn't read back as is, got [\(fields[1])]")
        }
    }
}
