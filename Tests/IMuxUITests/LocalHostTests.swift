import Foundation
import Testing
@testable import IMuxUI

/// Recognition of the local hostname.
///
/// This test originates from a measured defect: the terminal block header labeled an ssh block connected to `ip-172-31-10-235`
/// as `mac.lan` — the local machine's name. The cause was that the criterion only compared
/// `ProcessInfo.processInfo.hostName` (on this machine it gives `tester-mac-mini.local`),
/// while what tmux puts into `pane_title` is what the `hostname` command sees (`mac.lan`),
/// the two are not equal, so the local name slipped through the criterion and was displayed as a remote hostname.
struct LocalHostTests {
    @Test("must include the spelling of POSIX gethostname(), not only ProcessInfo's")
    func includesPosixHostName() {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else {
            Issue.record("gethostname failed, this test's premise does not hold")
            return
        }
        let posix = String(cString: buffer)
        #expect(LocalHost.names.contains(posix),
                "the \(posix) given by gethostname() is not in the set — a remote block would be labeled with the local name")
        #expect(LocalHost.primary == posix)
    }

    @Test("short names are included too — the two sources are inconsistent about carrying the domain")
    func includesShortForms() {
        let short = String(LocalHost.primary.prefix { $0 != "." })
        #expect(LocalHost.names.contains(short))
        #expect(LocalHost.names.contains(
            String(ProcessInfo.processInfo.hostName.prefix { $0 != "." })))
    }

    @Test("empty strings are not included — an empty pane_title has its own criterion, do not let it collide into the local-name set")
    func noEmptyEntries() {
        #expect(!LocalHost.names.contains(""))
    }
}
