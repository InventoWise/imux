import Foundation
import Testing
@testable import TmuxCore

@Suite("Octal decoding")
struct TmuxEscapingTests {
    /// `%output` payload → bytes. The regression note for each case is written beside the argument.
    @Test("Decodes the %output payload", arguments: [
        // Octal escapes. Measured sample: "%output %0 \033[1m\033[7m%\033[27m"
        (#"\033[1m\033[7m%\033[27m"#, "\u{1B}[1m\u{1B}[7m%\u{1B}[27m"),
        // Control characters.
        (#"hi\015\012"#, "hi\r\n"),
        (#"e\010echo"#, "e\u{08}echo"),
        // Plain text passes through unchanged.
        ("tester@mac ~ %", "tester@mac ~ %"),
        // Invalid escapes are kept as is: \999 is not valid octal and must be kept rather than swallowed.
        (#"\999"#, #"\999"#),
        // Preserve UTF-8 multibyte.
        ("你好 🎉", "你好 🎉"),
    ])
    func decodesOutputPayload(payload: String, expected: String) {
        #expect(TmuxEscaping.decodeOutput(payload) == Array(expected.utf8))
    }

    /// Verified with really captured %output lines, not only hand-written samples —
    /// hand-written samples can only prove the decoder matches my understanding of the protocol, not that it matches tmux.
    @Test("Decodes really captured %output lines")
    func decodesRealCapturedOutputLines() throws {
        let url = try #require(Bundle.module.url(
            forResource: "basic_session", withExtension: "txt", subdirectory: "Fixtures"))
        var decoder = ControlFrameDecoder()
        let payloads = decoder.push(try Data(contentsOf: url))
            .filter { $0.hasPrefix("%output ") }
            .map { String($0.dropFirst("%output %0 ".count)) }

        #expect(!payloads.isEmpty, "the fixture should contain %output lines")

        for payload in payloads {
            let decoded = TmuxEscaping.decodeOutput(payload)
            #expect(String(bytes: decoded, encoding: .utf8) != nil,
                    "the decoded result is not valid UTF-8: \(payload.prefix(60))")
            #expect(!decoded.isEmpty)
            if payload.contains(#"\033"#) {
                #expect(decoded.contains(0x1B), "the octal \\033 was not decoded to ESC")
                #expect(!String(decoding: decoded, as: UTF8.self).contains(#"\033"#),
                        "a literal \\033 is still left undecoded")
            }
        }
    }
}
