import Foundation
import Testing
@testable import CommandBook

/// Liveness check on the test process itself: the result matches getpid / getppid / cwd / PATH one by one,
/// and doesn't depend on whatever else is running on the machine.
@Suite("libproc probe")
struct LibprocProbeTests {
    let probe = LibprocProcessProbe()

    @Test("The full table contains the test process itself, and the parent-child relationship agrees with getppid")
    func summariesContainSelf() throws {
        let me = try #require(try probe.summaries().first { $0.pid == getpid() })
        #expect(me.ppid == getppid())
        #expect(me.uid == getuid())
        #expect(me.startedAt > 0)
    }

    @Test("Details are only argv, PATH, cwd, and agree with this process")
    func detailsOfSelf() throws {
        let details = try #require(probe.details(pid: getpid()))
        #expect(!details.argv.isEmpty)
        let expected = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .resolvingSymlinksInPath().path
        #expect(details.cwd.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == expected)
        #expect(details.path == ProcessInfo.processInfo.environment["PATH"])
    }

    @Test("Returns nil when the process doesn't exist, doesn't throw")
    func detailsOfMissingProcess() {
        #expect(probe.details(pid: Int32.max) == nil)
    }

    @Test("The boot time can be read, and is earlier than now")
    func bootTimeIsReadable() throws {
        let boot = try #require(BootTime.current())
        #expect(boot < Date())
    }
}
