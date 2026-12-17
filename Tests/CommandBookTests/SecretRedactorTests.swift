import Testing
@testable import CommandBook

/// At file level: expressions in `@Test(arguments:)` are evaluated outside the suite, so referencing the suite's static members isn't safe.
private let p = SecretRedactor.placeholder

@Suite("Redaction before writing to disk")
struct SecretRedactorTests {
    @Test("To redact", arguments: [
        (["ngrok", "http", "--authtoken", "abc"], ["ngrok", "http", "--authtoken", p]),
        (["app", "--api-key=xyz"], ["app", "--api-key=\(p)"]),
        (["app", "--password", "pw", "--port", "3000"], ["app", "--password", p, "--port", "3000"]),
        (["app", "--client_secret=s"], ["app", "--client_secret=\(p)"]),
        (["mysql", "-uroot", "-psecret"], ["mysql", "-uroot", "-p\(p)"]),
        (["sshpass", "-p", "pw", "ssh", "h"], ["sshpass", "-p", p, "ssh", "h"]),
        (["psql", "postgres://u:pw@db:5432/x"], ["psql", "postgres://u:\(p)@db:5432/x"]),
    ])
    func redacts(input: [String], expected: [String]) {
        let result = SecretRedactor.redact(input)
        #expect(result.argv == expected)
        #expect(result.redacted)
    }

    @Test("Not to be hit by mistake", arguments: [
        ["app", "--auth-mode=basic"],
        ["mysql", "-p"],
        ["ngrok", "http", "--url=cheliform-rolland-indirect.ngrok-free.dev", "13000"],
        ["ssh", "ec2-user@ccp-prod-na"],
        ["pnpm", "dev"],
        ["curl", "https://example.com/a@b"],
    ])
    func leavesAlone(input: [String]) {
        let result = SecretRedactor.redact(input)
        #expect(result.argv == input)
        #expect(!result.redacted)
    }
}
