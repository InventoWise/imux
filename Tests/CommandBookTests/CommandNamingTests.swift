import Foundation
import Testing
@testable import CommandBook

@Suite("Display name in the runbook")
struct CommandNamingTests {
    /// Samples taken from the 2026-10-22 CommandBook.json (addresses and paths keep the original shape).
    @Test("Derive the name from the command", arguments: [
        ("ssh ec2-user@acme-portal", "ssh acme-portal"),
        ("ssh -i '~/Projects/acme/keys/acme-ec2.pem' ec2-user@203.0.113.94", "ssh 203.0.113.94"),
        ("ssh ec2-user@ccp-prod-na 'bash ~/s0/run-golden-v2.sh'", "ssh ccp-prod-na · run-golden-v2.sh"),
        ("ssh -t -i /Users/u/.ssh/id_ed25519 root@198.51.100.45 'tailscale up --hostname acme-cn-ecs'", "ssh 198.51.100.45 · tailscale up acme-cn-ecs"),
        ("ssh -t root@198.51.100.45 'bash /tmp/install-cdn-cert-sync.sh && rm -f /tmp/x'", "ssh 198.51.100.45 · install-cdn-cert-sync.sh"),
        ("ssh -i /Users/u/.ssh/k -N -L 40156:127.0.0.1:40156 root@198.51.100.45", "ssh 198.51.100.45 -L 40156"),
        ("ssh -p 2222 -o StrictHostKeyChecking=no box", "ssh box"),
        ("ngrok http --url=cheliform-rolland-indirect.ngrok-free.dev 13000", "ngrok http :13000"),
        ("bash ./acme/run-all.sh", "run-all.sh"),
        ("pnpm dev", "pnpm dev"),
        ("pnpm drizzle:migrate-production", "pnpm drizzle:migrate-production"),
        ("pnpm tsx --env-file=.config/.env.production scripts/backfill.ts", "pnpm tsx backfill.ts"),
        ("node --env-file=/Users/u/Projects/api/.env dist/server.js", "node server.js"),
        ("/Applications/Xcode.app/Contents/Developer/usr/bin/git fetch origin", "git fetch origin"),
        ("FOO=1 BAR=2 pnpm dev", "pnpm dev"),
        ("sudo nohup caddy run", "caddy run"),
        ("vite --port 5173", "vite :5173"),
        ("sleep 900", "sleep 900"),
        ("npm run dev", "npm run dev"),
        ("Claude", "Claude"),
    ])
    func names(command: String, expected: String) {
        #expect(CommandNaming.displayName(command: command) == expected)
    }

    @Test("The user-given name takes priority; blank doesn't count; too long is truncated")
    func titleAndLength() {
        var entry = CommandEntry(id: UUID(), command: "ssh ec2-user@ccp-prod-na", cwd: "/", observed: ObservedKey(command: "x", cwd: "/"),
                                 origin: .manual, needsCompletion: false, firstSeenAt: .now, lastSeenAt: .now, runCount: 1,
                                 lastRun: nil, title: "CCP Prod NA")
        #expect(CommandNaming.displayName(for: entry) == "CCP Prod NA")
        entry.title = "  "
        #expect(CommandNaming.displayName(for: entry) == "ssh ccp-prod-na")
        let long = CommandNaming.displayName(command: "tool " + String(repeating: "a", count: 80))
        #expect(long.count == CommandNaming.maxLength && long.hasSuffix("…"))
    }

    @Test("Word splitting: single quotes literal, backslash recognized inside double quotes, outside quotes a backslash escapes a space")
    func split() {
        #expect(CommandNaming.split(#"a 'b c' "d \"e\"" f\ g"#) == ["a", "b c", #"d "e""#, "f g"])
        #expect(CommandNaming.split("  ") == [])
    }

    @Test("Restart panel row name: the user-given name takes priority, otherwise a program with an absolute path keeps only the file name (the git diff in the 2026-10-24 screenshot)")
    func restartItemName() {
        let command = "/Applications/Xcode.app/Contents/Developer/usr/bin/git diff AGENTS.md"
        let item = RestartOffer.Item(entryID: UUID(), command: command, cwd: "/", session: nil, window: nil,
                                     needsCompletion: false)
        #expect(item.displayName == "git diff AGENTS.md")
        let named = RestartOffer.Item(entryID: UUID(), command: command, cwd: "/", session: nil, window: nil,
                                      needsCompletion: false, title: "看 AGENTS 改动")
        #expect(named.displayName == "看 AGENTS 改动")
    }
}
