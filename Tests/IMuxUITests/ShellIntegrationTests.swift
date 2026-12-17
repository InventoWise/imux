import Foundation
import Testing
@testable import IMuxUI

/// All of it runs in a temporary HOME: never touches the developer's dotfiles.
@Suite("shell integration: rc editing and installation")
struct ShellIntegrationTests {
    private let userRC = "export PATH=/opt/bin:$PATH\nalias ll='ls -l'\n"

    // MARK: Pure functions

    @Test("Install: appends only two lines at the end, original content kept verbatim; installing again changes nothing")
    func installAppendsAndIsIdempotent() {
        for shell in ShellIntegrationShell.allCases {
            let once = ShellRCEdit.installing(userRC, shell: shell)
            #expect(once == userRC + ShellIntegrationShell.marker + "\n" + shell.sourceLine + "\n")
            #expect(ShellRCEdit.installing(once, shell: shell) == once)
            #expect(ShellRCEdit.scan(once, shell: shell).hasOurLine)
        }
    }

    @Test("Install: empty rc, last line without a newline")
    func installEdgeCases() {
        let shell = ShellIntegrationShell.zsh
        #expect(ShellRCEdit.installing("", shell: shell) == ShellIntegrationShell.marker + "\n" + shell.sourceLine + "\n")
        let noNewline = ShellRCEdit.installing("alias g=git", shell: shell)
        #expect(noNewline.hasPrefix("alias g=git\n" + ShellIntegrationShell.marker + "\n"))
    }

    @Test("Uninstall: install then uninstall restores the rc verbatim; returned as is when not installed")
    func uninstallRoundTrips() {
        for shell in ShellIntegrationShell.allCases {
            let installed = ShellRCEdit.installing(userRC, shell: shell)
            #expect(ShellRCEdit.uninstalling(installed, shell: shell) == userRC)
            #expect(ShellRCEdit.uninstalling(userRC, shell: shell) == userRC)
        }
    }

    @Test("Uninstall: when our two lines sit in the middle only those two are deleted; the same comment elsewhere and the user's other lines are left alone")
    func uninstallLeavesOtherLines() {
        let shell = ShellIntegrationShell.zsh
        let rc = ShellIntegrationShell.marker + "\n"            // a lone comment: not right next to the source line, not deleted
            + "echo top\n"
            + ShellIntegrationShell.marker + "\n" + shell.sourceLine + "\n"
            + "eval \"$(starship init zsh)\"\n"
        let expected = ShellIntegrationShell.marker + "\n" + "echo top\n" + "eval \"$(starship init zsh)\"\n"
        #expect(ShellRCEdit.uninstalling(rc, shell: shell) == expected)
    }

    @Test("A hand-written reference: counts as installed, nothing is appended, and uninstall does not delete it")
    func foreignReference() {
        let shell = ShellIntegrationShell.zsh
        let rc = userRC + "source ~/.config/imux/shell-integration.zsh\n"
        let scan = ShellRCEdit.scan(rc, shell: shell)
        #expect(scan.hasForeignReference && !scan.hasOurLine)
        #expect(ShellRCEdit.installing(rc, shell: shell) == rc)
        #expect(ShellRCEdit.uninstalling(rc, shell: shell) == rc)
        // A commented-out reference does not count
        #expect(!ShellRCEdit.scan("# source ~/.config/imux/shell-integration.zsh\n", shell: shell).references)
    }

    @Test("bash login file: take the first that exists; if it sources .bashrc write only .bashrc, otherwise write it too; if none exists create .bash_profile")
    func bashLoginTarget() {
        #expect(ShellRCEdit.bashLoginTarget(bashProfile: nil, bashLogin: nil, profile: nil) == .file(".bash_profile"))
        #expect(ShellRCEdit.bashLoginTarget(bashProfile: "[ -f ~/.bashrc ] && . ~/.bashrc\n",
                                            bashLogin: nil, profile: nil) == .viaBashrc)
        // If .bash_profile exists .profile is not consulted: a source in the latter does not count
        #expect(ShellRCEdit.bashLoginTarget(bashProfile: "export A=1\n", bashLogin: nil,
                                            profile: ". ~/.bashrc\n") == .file(".bash_profile"))
        #expect(ShellRCEdit.bashLoginTarget(bashProfile: nil, bashLogin: nil, profile: ". ~/.bashrc\n") == .viaBashrc)
        #expect(ShellRCEdit.bashLoginTarget(bashProfile: nil, bashLogin: nil, profile: "export B=2\n") == .file(".profile"))
        // A commented-out source does not count
        #expect(ShellRCEdit.bashLoginTarget(bashProfile: "# . ~/.bashrc\n", bashLogin: nil, profile: nil)
            == .file(".bash_profile"))
    }

    @Test("An rc with CRLF: our lines are recognized, not appended again, and uninstall deletes the whole line")
    func crlf() {
        let shell = ShellIntegrationShell.zsh
        let rc = "alias a=b\r\n" + ShellIntegrationShell.marker + "\r\n" + shell.sourceLine + "\r\n"
        #expect(ShellRCEdit.scan(rc, shell: shell).hasOurLine)
        #expect(ShellRCEdit.installing(rc, shell: shell) == rc)
        #expect(ShellRCEdit.uninstalling(rc, shell: shell) == "alias a=b\r\n")
    }

    @Test("Login shell path detection")
    func detectShell() {
        #expect(ShellIntegrationShell(loginShellPath: "/bin/zsh") == .zsh)
        #expect(ShellIntegrationShell(loginShellPath: "/opt/homebrew/bin/bash") == .bash)
        #expect(ShellIntegrationShell(loginShellPath: "/opt/homebrew/bin/fish") == nil)
        #expect(ShellIntegrationInstaller.detectLoginShell(environment: ["SHELL": "/bin/bash"]) == .bash)
    }

    @Test("The hook body is verbatim the same as the code block in docs/shell-integration.md")
    func hookMatchesDocs() throws {
        let docs = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/shell-integration.md")
        let text = try String(contentsOf: docs, encoding: .utf8)
        for shell in ShellIntegrationShell.allCases {
            let section = try #require(text.range(of: "\n## \(shell.rawValue)\n"))
            let fence = "```\(shell.rawValue)\n"
            let open = try #require(text.range(of: fence, range: section.upperBound..<text.endIndex))
            let close = try #require(text.range(of: "```", range: open.upperBound..<text.endIndex))
            #expect(String(text[open.upperBound..<close.lowerBound]) == shell.hookBody)
        }
    }

    // MARK: File reading and writing (temporary HOME)

    private func withHome(_ body: (URL, ShellIntegrationInstaller) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("imux-shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home, ShellIntegrationInstaller(home: home))
    }

    private func read(_ url: URL) -> String? {
        FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("Install -> install again -> uninstall: state, backup, permissions, rc restored")
    func installUninstallOnDisk() throws {
        try withHome { home, installer in
            let rc = home.appendingPathComponent(".zshrc")
            try Data(userRC.utf8).write(to: rc)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rc.path)
            #expect(installer.status(.zsh) == .notInstalled)

            try installer.install(.zsh)
            #expect(installer.status(.zsh) == .installed(outdated: false))
            #expect(read(installer.hookURL(.zsh)) == ShellIntegrationShell.zsh.hookFileContents)
            #expect(read(installer.backupURL(for: rc)) == userRC)
            let perms = try FileManager.default.attributesOfItem(atPath: rc.path)[.posixPermissions] as? Int
            #expect(perms == 0o600)

            // Install again: the rc is not changed again, and the backup is not overwritten with the installed version
            let afterFirst = read(rc)
            try installer.install(.zsh)
            #expect(read(rc) == afterFirst)
            #expect(read(installer.backupURL(for: rc)) == userRC)

            try installer.uninstall(.zsh)
            #expect(read(rc) == userRC)
            #expect(!FileManager.default.fileExists(atPath: installer.hookURL(.zsh).path))
            #expect(installer.status(.zsh) == .notInstalled)
        }
    }

    @Test("bash with no files at all: create .bashrc and .bash_profile, write no backup; delete both after uninstall")
    func installWithoutRC() throws {
        try withHome { home, installer in
            try installer.install(.bash)
            let ours = ShellIntegrationShell.marker + "\n" + ShellIntegrationShell.bash.sourceLine + "\n"
            let bashrc = home.appendingPathComponent(".bashrc")
            let profile = home.appendingPathComponent(".bash_profile")
            #expect(read(bashrc) == ours)
            #expect(read(profile) == ours)
            #expect(!FileManager.default.fileExists(atPath: installer.backupURL(for: bashrc).path))
            #expect(installer.status(.bash) == .installed(outdated: false))
            // Uninstall: both were newly created at install time, so delete them once empty, back to the pre-install state
            try installer.uninstall(.bash)
            #expect(!FileManager.default.fileExists(atPath: bashrc.path))
            #expect(!FileManager.default.fileExists(atPath: profile.path))
        }
    }

    @Test("The rc is a symlink: write to the file the link points to, and keep the link")
    func symlinkedRC() throws {
        try withHome { home, installer in
            let real = home.appendingPathComponent("dotfiles/zshrc")
            try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(userRC.utf8).write(to: real)
            let link = home.appendingPathComponent(".zshrc")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

            try installer.install(.zsh)
            let type = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
            #expect(type == .typeSymbolicLink)
            #expect(read(real)?.contains(ShellIntegrationShell.zsh.sourceLine) == true)
        }
    }

    @Test("Status: an old hook file revision = outdated; only half installed = partial")
    func statusVariants() throws {
        try withHome { _, installer in
            try installer.install(.zsh)
            try Data("# old\n".utf8).write(to: installer.hookURL(.zsh))
            #expect(installer.status(.zsh) == .installed(outdated: true))
            try FileManager.default.removeItem(at: installer.hookURL(.zsh))
            #expect(installer.status(.zsh) == .partial)
            try installer.install(.zsh)
            #expect(installer.status(.zsh) == .installed(outdated: false))
        }
    }

    @Test("bash: when .profile does not source .bashrc, also write into .profile; .bash_profile is not created")
    func bashWritesIntoProfile() throws {
        try withHome { home, installer in
            let profile = home.appendingPathComponent(".profile")
            try Data("export LANG=en_US.UTF-8\n".utf8).write(to: profile)
            #expect(installer.installTargets(.bash).map(\.lastPathComponent) == [".bashrc", ".profile"])
            try installer.install(.bash)
            #expect(read(profile)?.hasSuffix(ShellIntegrationShell.bash.sourceLine + "\n") == true)
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".bash_profile").path))
            try installer.uninstall(.bash)
            #expect(read(profile) == "export LANG=en_US.UTF-8\n")
        }
    }

    @Test("bash: when .bash_profile already sources .bashrc write only .bashrc; an old install that wrote only .bashrc counts as half")
    func bashViaBashrc() throws {
        try withHome { home, installer in
            let profile = home.appendingPathComponent(".bash_profile")
            try Data("[ -f ~/.bashrc ] && . ~/.bashrc\n".utf8).write(to: profile)
            try installer.install(.bash)
            #expect(read(profile) == "[ -f ~/.bashrc ] && . ~/.bashrc\n")
            #expect(installer.status(.bash) == .installed(outdated: false))
            // The user later removed the source from .bash_profile: login bash cannot read the hook -> half
            try Data("export A=1\n".utf8).write(to: profile)
            #expect(installer.status(.bash) == .partial)
            try installer.install(.bash)
            #expect(installer.status(.bash) == .installed(outdated: false))
        }
    }

    @Test("zsh: write into .zshrc under ZDOTDIR; uninstall also clears leftover lines in ~/.zshrc")
    func zshUsesZdotdir() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("imux-shell-\(UUID().uuidString)")
        let zdot = home.appendingPathComponent(".config/zsh")
        try FileManager.default.createDirectory(at: zdot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ShellIntegrationInstaller(home: home, zshConfigDir: zdot)
        try installer.install(.zsh)
        #expect(read(zdot.appendingPathComponent(".zshrc"))?.contains(ShellIntegrationShell.zsh.sourceLine) == true)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".zshrc").path))
        #expect(installer.displayPath(installer.installTargets(.zsh)[0]) == "~/.config/zsh/.zshrc")
        // Leftover lines at the old location (for example ZDOTDIR was set only after installing)
        let stale = home.appendingPathComponent(".zshrc")
        try Data(ShellRCEdit.installing("alias x=y\n", shell: .zsh).utf8).write(to: stale)
        try installer.uninstall(.zsh)
        #expect(read(stale) == "alias x=y\n")
    }

    @Test("Probing ZDOTDIR: ask zsh itself, so a value set in .zshenv is read; if unset it is HOME")
    func probeZdotdir() throws {
        try withHome { home, _ in
            #expect(ShellIntegrationInstaller.probeZshConfigDir(home: home).standardizedFileURL.path
                == home.standardizedFileURL.path)
            try Data("export ZDOTDIR=$HOME/.config/zsh\n".utf8).write(to: home.appendingPathComponent(".zshenv"))
            #expect(ShellIntegrationInstaller.probeZshConfigDir(home: home).standardizedFileURL.path
                == home.appendingPathComponent(".config/zsh").standardizedFileURL.path)
        }
    }
}
