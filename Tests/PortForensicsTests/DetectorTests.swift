import Foundation
import Testing
@testable import PortForensics

@MainActor
struct DetectorTests {
    private func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)",
                                                 withExtension: nil))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test("The port number can be extracted from a real node error")
    func extractsPortFromRealNodeError() throws {
        let text = try fixture("err-node.txt")
        let line = try #require(text.split(separator: "\n").first { $0.contains("EADDRINUSE") })
        #expect(PortConflictDetector.extractPort(from: String(line)) == 45999)
    }

    @Test("Wording in various languages; ones that can't be extracted or are out of range are nil", arguments: [
        ("Error: listen EADDRINUSE: address already in use 0.0.0.0:13000", 13000),
        ("listen tcp :8080: bind: address already in use", 8080),
        ("Bind for 0.0.0.0:13000 failed: port is already allocated", 13000),
        ("bind() to 0.0.0.0:80 failed (48: Address already in use)", 80),
        ("bind on address ('0.0.0.0', 8000): address already in use", 8000),
        ("Address already in use - bind(2) for \"127.0.0.1\" port 3000", 3000),
        // // A bare OSError yields no port — it must be nil, no guessing.
        ("OSError: [Errno 48] Address already in use", nil),
        // // An out-of-range port number counts as not extracted.
        ("listen EADDRINUSE 0.0.0.0:99999", nil),
    ] as [(String, Int?)])
    func extractsPortAcrossDialects(line: String, expected: Int?) {
        #expect(PortConflictDetector.extractPort(from: line) == expected)
    }

    @Test("Recognized even when split across chunks")
    func joinsAcrossChunks() {
        let d = PortConflictDetector()
        #expect(d.observe(pane: "%0", bytes: Array("Error: listen EADDRIN".utf8)) == nil)
        let s = d.observe(pane: "%0", bytes: Array("USE: address already in use 0.0.0.0:13000\n".utf8))
        #expect(s?.port == 13000)
    }

    @Test("The port must not be extracted before the line is complete — truncation would give a valid but wrong port number")
    func neverExtractsFromTruncatedLine() {
        let d = PortConflictDetector()
        // // The discriminator word has arrived but the newline hasn't, and the buffer holds only "...0.0.0.0:130"
        let s = d.observe(pane: "%0",
                          bytes: Array("listen EADDRINUSE: address already in use 0.0.0.0:130".utf8))
        #expect(s == nil)   // the point: not 130
        let done = d.observe(pane: "%0", bytes: Array("00\n".utf8))
        #expect(done?.port == 13000)
    }

    @Test("Even without a newline a conflict is still reported, just with the port unknown")
    func degradesToUnknownPortWhenLineNeverEnds() {
        let d = PortConflictDetector()
        _ = d.observe(pane: "%0", bytes: Array("address already in use ".utf8))
        var last: PortConflictSignal?
        for _ in 0..<10 {
            if let s = d.observe(pane: "%0", bytes: Array(repeating: UInt8(ascii: "x"), count: 512)) {
                last = s
            }
        }
        #expect(last != nil)
        #expect(last?.port == nil)
    }

    @Test("ANSI coloring doesn't affect extraction")
    func stripsANSI() {
        let d = PortConflictDetector()
        let s = d.observe(pane: "%0",
            bytes: Array("\u{1B}[31mlisten EADDRINUSE: address already in use 0.0.0.0:13000\u{1B}[39m\n".utf8))
        #expect(s?.port == 13000)
        #expect(s?.line.contains("\u{1B}") == false)
    }

    @Test("The same port in the same pane is reported only once within the cooldown window")
    func cooldownSuppressesRepeats() {
        var fake = ContinuousClock.now
        let d = PortConflictDetector(cooldown: .seconds(30), now: { fake })
        let chunk = Array("listen EADDRINUSE: address already in use 0.0.0.0:13000\n".utf8)
        #expect(d.observe(pane: "%0", bytes: chunk) != nil)
        #expect(d.observe(pane: "%0", bytes: chunk) == nil)
        fake = fake.advanced(by: .seconds(31))
        #expect(d.observe(pane: "%0", bytes: chunk) != nil)
    }

    @Test("Ordinary output without a discriminator word always passes")
    func ignoresOrdinaryOutput() {
        let d = PortConflictDetector()
        #expect(d.observe(pane: "%0", bytes: Array("$ ls -la\ntotal 32\n".utf8)) == nil)
    }
}
