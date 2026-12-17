import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("create a session in a folder: panel starting point")
struct DirectoryPickerTests {
    private func session(_ id: String, path: String) -> TmuxSessionInfo {
        TmuxSessionInfo(sessionID: id, name: id, attachedClients: 0, activity: 0, path: path)
    }

    /// Consistent with ⌘T: without `-c` tmux uses the start directory of the session attached to, not the first one's, nor the pane's cwd.
    @Test("the starting point is the start directory of the attached session")
    func startsAtAttachedSessionPath() {
        let sessions = [session("$0", path: "/a"), session("$1", path: "/b")]
        #expect(DirectoryPicker.startDirectory(sessions: sessions, attachedSessionID: "$1", home: "/h") == "/b")
    }

    @Test("use the home directory when there is no attached session or its start directory is empty")
    func fallsBackToHome() {
        let sessions = [session("$0", path: "")]
        #expect(DirectoryPicker.startDirectory(sessions: sessions, attachedSessionID: "$0", home: "/h") == "/h")
        #expect(DirectoryPicker.startDirectory(sessions: sessions, attachedSessionID: nil, home: "/h") == "/h")
        #expect(DirectoryPicker.startDirectory(sessions: [], attachedSessionID: "$9", home: "/h") == "/h")
    }
}
