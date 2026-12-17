import Testing
@testable import IMuxUI

@Suite("picking the bootstrap session")
struct BootstrapSessionTests {
    @Test("takes the one with the largest session_last_attached")
    func picksMostRecent() {
        #expect(BootstrapSession.pick(from: "1792095514 a\n b\n1792095515 c\n") == "c")
    }

    @Test("never-attached ones (empty timestamp) go last; when none was ever attached take the first row")
    func neverAttachedSortLast() {
        #expect(BootstrapSession.pick(from: " b\n1792095514 a\n") == "a")
        #expect(BootstrapSession.pick(from: " b\n a\n") == "b")
    }

    @Test("spaces in the name are kept as is; empty output is nil")
    func namesAndEmpty() {
        #expect(BootstrapSession.pick(from: "5 my session\n") == "my session")
        #expect(BootstrapSession.pick(from: "") == nil)
    }
}
