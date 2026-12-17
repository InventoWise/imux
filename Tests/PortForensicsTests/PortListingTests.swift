import Foundation
import Testing
@testable import PortForensics

@Suite("Full listening list")
struct PortListingTests {
    private func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test("The port number is taken after the last colon; ones that can't be extracted, are 0, or are out of range give nil", arguments: [
        ("*:3000", 3000), ("127.0.0.1:5432", 5432), ("[::1]:7679", 7679),
        ("*:*", nil), ("nonsense", nil), ("*:0", nil), ("*:70000", nil),
    ] as [(String, Int?)])
    func portOfAddress(address: String, port: Int?) {
        #expect(PortListing.port(of: address) == port)
    }

    @Test("Real-machine full sample: the 45999 the script started itself is in the list, attributed to node")
    func realFixtureContainsKnownListener() throws {
        let rows = PortListing.entries(from: LsofOutput.parse(try fixture("lsof-all.txt")))
        let row = try #require(rows.first { $0.port == 45999 })
        #expect(row.listener.commandName == "node")
        #expect(row.addresses == ["*:45999"])
    }

    @Test("Real-machine full sample: dual-stack on the same port merges into one row (rapportd's two *:49152), in ascending port order")
    func realFixtureMergesDualStackAndSorts() throws {
        let rows = PortListing.entries(from: LsofOutput.parse(try fixture("lsof-all.txt")))
        let dual = rows.filter { $0.port == 49152 }
        #expect(dual.count == 1)
        #expect(dual.first?.addresses == ["*:49152"])
        #expect(rows.map(\.port) == rows.map(\.port).sorted())
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test("A process listening on several ports is split into several rows")
    func splitsPortsOfOneProcess() {
        let listener = Listener(pid: 9, ppid: 1, user: "me", commandName: "node",
                                addresses: ["*:3000", "*:3001", "[::1]:3000"])
        let rows = PortListing.entries(from: [listener])
        #expect(rows.map(\.port) == [3000, 3001])
        #expect(rows.first?.addresses == ["*:3000", "[::1]:3000"])
    }

    @Test("Real-machine cwd sample: extracts the working directory")
    func parsesCwd() throws {
        #expect(LsofOutput.cwd(try fixture("lsof-cwd.txt")) == "/private/tmp")
        #expect(LsofOutput.cwd("p1\nfcwd\n") == nil)
    }
}
