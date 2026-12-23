import SwiftUI
import Testing
@testable import IMuxUI

/// Two pure rules for the sidebar session row: foreground process -> category (icon), and the subtitle text.
/// spec 2026-10-16 §3 / §4.
struct SessionRowStyleTests {

    // MARK: - Categories

    /// At least one process name per category in the table; symbol names and accessibility labels (category names) match spec §3.
    @Test(arguments: [
        ("zsh", ProcessCategory.idleShell, "terminal", "Idle shell", IMuxColor.fg2),
        ("ssh", .remote, "server.rack", "Remote", .blue),
        ("ngrok", .tunnel, "arrow.left.arrow.right", "Tunnel", .teal),
        ("claude", .aiAssistant, "sparkles", "AI assistant", .purple),
        ("node", .devServer, "play", "Dev server", .green),
        ("nvim", .editor, "pencil", "Editor", .orange),
        ("htop", .monitor, "waveform.path.ecg", "Monitoring and logs", .pink),
        ("docker", .container, "shippingbox", "Container", .indigo),
        ("psql", .database, "cylinder", "Database", .yellow),
        ("ffmpeg", .other, "ellipsis.circle", "Other program", IMuxColor.fg2),
    ])
    func classifiesEachCategory(command: String, category: ProcessCategory,
                                symbol: String, label: String, tint: Color) {
        #expect(ProcessCategory.classify(command: command) == category)
        #expect(category.symbol == symbol)
        #expect(category.label == label)
        #expect(category.tint == tint)
    }

    /// The 8 colored categories are pairwise distinct and all differ from the quiet color. The idle shell and other programs share the quiet color,
    /// which is pinned by the table in `classifiesEachCategory` (the tint of both rows is `IMuxColor.fg2`).
    @Test func tintsAreDistinctExceptQuietPair() {
        let colored = ProcessCategory.allCases.filter { $0 != .idleShell && $0 != .other }
        #expect(colored.count == 8)
        for (i, a) in colored.enumerated() {
            for b in colored[(i + 1)...] { #expect(a.tint != b.tint, "\(a) and \(b) have the same color") }
            #expect(a.tint != ProcessCategory.idleShell.tint)
        }
    }

    /// Process name normalization: the `-` prefix of a login shell is stripped, case-insensitive, exact match
    /// (a shared prefix does not count), and empty and nil count as an idle shell.
    @Test(arguments: [
        ("-zsh", ProcessCategory.idleShell),    // the - prefix of a login shell
        ("-bash", .idleShell),
        ("SSH", .remote),                       // case-insensitive
        ("Claude", .aiAssistant),
        ("my-custom-tool", .other),             // an unknown program
        ("sshd", .other),                       // exact match: a shared prefix does not count
        ("", .idleShell),                       // empty command
        (nil, .idleShell),
    ] as [(String?, ProcessCategory)])
    func classifyNormalizesCommand(command: String?, expected: ProcessCategory) {
        #expect(ProcessCategory.classify(command: command) == expected)
    }

    // MARK: - Subtitle

    private static let base = "/Users/a/p/app-api"

    /// The home directory is always `/Users/a`.
    @Test(arguments: [
        // Right in the group directory: write only the command; an idle shell writes the shell name, with the login prefix stripped
        ("-zsh", base, base, "zsh"),
        ("ssh", base + "/", base, "ssh"),
        ("ngrok", base, base, "ngrok"),
        // Below the group directory: write ./relative-path
        ("node", base + "/src/api", base, "node · ./src/api"),
        // Same prefix but not a subdirectory: does not count as "below"
        ("node", base + "-web", base, "node · ~/p/app-api-web"),
        // Away from the group directory: write the full path, with the home directory shortened to ~
        ("zsh", "/Users/a", base, "zsh · ~"),
        ("vim", "/etc", base, "vim · /etc"),
        // An empty session_path is treated as the home directory (consistent with the grouping rule)
        ("zsh", "/Users/a", "", "zsh"),
        // Take the process name as is, do not lowercase it
        ("Claude", base, base, "Claude"),
        // Root directory and empty path
        ("zsh", "/", base, "zsh · /"),
        ("ssh", "", base, "ssh"),
        ("", "", base, ""),
    ])
    func subtitle(command: String, path: String, base: String, expected: String) {
        #expect(SessionRowText.subtitle(command: command, path: path, base: base, home: "/Users/a")
                == expected)
    }

    // MARK: - Context menu

    @Test(arguments: [
        ("ccpprodsp", "$8", "tmux ccpprodsp ($8)"),   // renamed
        ("8", "$8", "tmux $8"),                       // tmux's default purely numeric name
        ("0", "$0", "tmux $0"),                       // the name is "0"
        ("", "$3", "tmux $3"),                        // an empty name counts as not renamed
        ("my proj", "$5", "tmux my proj ($5)"),       // contains a space
        ("项目甲", "$6", "tmux 项目甲 ($6)"),          // Chinese
        ("web2", "$7", "tmux web2 ($7)"),             // digits mixed with letters do not count as a default name
    ])
    func copyTarget(name: String, id: String, expected: String) {
        #expect(SessionRowText.copyTarget(name: name, sessionID: id) == expected)
    }

    /// The copied text starts with the target shown in the menu, stays on one line (a line break would submit it in some
    /// agents' input boxes), and carries the rule about unsent input in both languages.
    @Test func agentHandoffCarriesTheRuleAboutUnsentInput() {
        let text = SessionRowText.agentHandoff(name: "api", sessionID: "$8")
        #expect(text.hasPrefix("tmux api ($8)"))
        #expect(!text.contains("\n"))
        #expect(text.contains("don't press Enter"))

        let chinese = L10n.tr(key: SessionRowText.agentHandoffKey, language: "zh-Hans", "tmux api ($8)")
        #expect(chinese.hasPrefix("tmux api ($8)"))
        #expect(!chinese.contains("\n"))
        #expect(chinese.contains("不要按回车"))
    }

    @Test(arguments: [
        ("", true), ("0", true), ("12", true), ("007", true),
        ("ccpprodsp", false), ("web2", false), ("my proj", false), ("项目甲", false),
        ("１２", false),  // full-width digits are not ASCII, counted as renamed
    ])
    func isDefaultName(name: String, expected: Bool) {
        #expect(SessionRowText.isDefaultName(name) == expected)
    }

    /// iMux's control connection hangs only on the selected session: when selected, subtract our own one.
    @Test(arguments: [
        (true, 0, 0), (true, 1, 0), (true, 2, 1),
        (false, 0, 0), (false, 1, 1), (false, 2, 2),
    ])
    func otherClients(selected: Bool, attached: Int, expected: Int) {
        #expect(SessionMenuRule.otherClients(attached: attached, isSelected: selected) == expected)
    }
}

/// The no-op rule of inline rename.
struct SessionRenameTests {
    @Test func emptyOrWhitespaceIsNoOp() {
        #expect(SessionRename.normalized(draft: "", current: "a") == nil)
        #expect(SessionRename.normalized(draft: "  \n", current: "a") == nil)
    }

    @Test func unchangedIsNoOpEvenWithPadding() {
        #expect(SessionRename.normalized(draft: "a", current: "a") == nil)
        #expect(SessionRename.normalized(draft: " a ", current: "a") == nil)
    }

    @Test func changedNameIsTrimmed() {
        #expect(SessionRename.normalized(draft: "  b ", current: "a") == "b")
    }
}

/// begin/end balance of inline rename: every exit path releases the guard exactly once.
struct InlineRenameTests {
    /// Simulates the caller: +1 on begin, -1 on end; the guard count must finally return to 0, never go negative midway, and never exceed 1.
    private func drive(_ steps: (inout InlineRename, inout Int) -> Void) -> Int {
        var state = InlineRename(), guards = 0
        steps(&state, &guards)
        return guards
    }
    private func begin(_ s: inout InlineRename, _ g: inout Int, _ id: String) { if s.begin(id) { g += 1 } }
    private func end(_ s: inout InlineRename, _ g: inout Int) { if s.end() { g -= 1 } }

    /// After a commit the TextField disappears, and onDisappear and loss of focus each fire once more: those must be no-ops.
    @Test func repeatedEndIsIdempotent() {
        #expect(drive { s, g in begin(&s, &g, "$1"); end(&s, &g); end(&s, &g); end(&s, &g) } == 0)
    }

    @Test func switchingRowsKeepsSingleGuard() {
        var held = 0
        let held1 = drive { s, g in begin(&s, &g, "$1"); begin(&s, &g, "$2"); held = g }
        #expect(held == 1 && held1 == 1)
        #expect(drive { s, g in begin(&s, &g, "$1"); begin(&s, &g, "$2"); end(&s, &g) } == 0)
    }

    @Test func vanishedSessionEndsEditing() {
        let g = drive { s, g in
            begin(&s, &g, "$2")
            if s.sessionsChanged(existing: ["$1", "$3"]) { g -= 1 }
            // It does no harm if onDisappear fires once more afterwards.
            end(&s, &g)
        }
        #expect(g == 0)
    }

    @Test func existingSessionKeepsEditing() {
        var s = InlineRename()
        _ = s.begin("$2")
        #expect(s.sessionsChanged(existing: ["$1", "$2"]) == false)
        #expect(s.editingID == "$2")
    }

    /// Double-clicking B while editing A: A's input field disappearing (onDisappear) must not end B's edit, and the guard is still held only once.
    @Test func outgoingRowDisappearingDoesNotEndNewTarget() {
        var s = InlineRename(), guards = 0
        if s.begin("$A") { guards += 1 }
        if s.begin("$B") { guards += 1 }
        if s.end(for: "$A") { guards -= 1 }
        #expect(s.editingID == "$B")
        #expect(guards == 1)
        if s.end(for: "$B") { guards -= 1 }
        #expect(s.editingID == nil && guards == 0)
    }

    @Test func endWithoutBeginDoesNothing() {
        var s = InlineRename()
        #expect(s.end() == false)
    }
}
