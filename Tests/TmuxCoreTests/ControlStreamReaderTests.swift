import Foundation
import Testing
@testable import TmuxCore

/// The bytes in a command reply block are carried out by tmux **verbatim** (the output of `capture-pane` is not escaped
/// to `\033` like `%output`), so anything can appear inside a block: the `ESC \` of an OSC 8 hyperlink,
/// a line on the screen that happens to start with `%end `. Both fixtures were captured with `scripts/capture-fixture.sh`
/// on an isolated socket (tmux 3.6a, 2026-10-15); the pane content is written by a `printf` inside `respawn-pane`,
/// followed by `capture-pane`, then a `display-message -p after-capture`
/// — whether the reply of this last one is still intact and still matches up is the criterion for "was the stream broken".
@Suite("Stream reader: raw bytes inside a block are not protocol")
struct ControlStreamReaderTests {
    private static let osc8Line =
        "\u{1B}]8;;https://example.com\u{1B}\\LINK\u{1B}]8;;\u{1B}\\ after"

    private func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(
            forResource: name, withExtension: "txt", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    /// Run both ways, fed all at once and fed byte by byte: PTY chunk boundaries are arbitrary.
    private func readAll(_ data: Data, byteByByte: Bool) -> (messages: [ControlMessage], finished: Bool) {
        var reader = ControlStreamReader()
        var messages: [ControlMessage] = []
        if byteByByte {
            for byte in data { messages += reader.push(Data([byte])) }
        } else {
            messages = reader.push(data)
        }
        return (messages, reader.finished)
    }

    /// Split the messages into reply blocks by `%begin` … `%end`/`%error` — this is the structure the command queue pairs against.
    private func blocks(_ messages: [ControlMessage]) -> [(command: Int, lines: [String])] {
        var result: [(command: Int, lines: [String])] = []
        var open: (command: Int, lines: [String])?
        for message in messages {
            switch message {
            case .begin(let command, _, _): open = (command, [])
            case .data(let line): open?.lines.append(line)
            case .end(let command, _, _), .error(let command, _, _):
                if let block = open { result.append((command == block.command ? command : -command, block.lines)) }
                open = nil
            default: break
            }
        }
        return result
    }

    @Test("An OSC 8 terminator inside a capture reply does not end the stream", arguments: [false, true])
    func osc8TerminatorInsideReplyDoesNotEndStream(byteByByte: Bool) throws {
        let (messages, finished) = readAll(try fixture("capture_osc8_hyperlink"), byteByByte: byteByByte)
        let replies = blocks(messages)

        let capture = try #require(replies.firstIndex { $0.lines.first == "plain line" },
                                   "The capture reply block was not read completely")
        #expect(replies[capture].lines.contains(Self.osc8Line))
        #expect(replies.indices.contains(capture + 1))
        #expect(replies[safe: capture + 1]?.lines == ["after-capture"],
                "The reply after capture was lost: the stream was judged ended early by an ESC \\ inside a block")
        #expect(messages.last == .exit(reason: nil))
        #expect(finished)
    }

    @Test("A line inside a capture reply that looks like %end is data", arguments: [false, true])
    func endLookalikeInsideReplyIsData(byteByByte: Bool) throws {
        let (messages, _) = readAll(try fixture("capture_end_lookalike"), byteByByte: byteByByte)
        let replies = blocks(messages)

        let capture = try #require(replies.firstIndex { $0.lines.first == "before" })
        #expect(replies[capture].command > 0, "The block was closed early by a line of screen content; the numbers do not match")
        #expect(Array(replies[capture].lines.prefix(4))
                == ["before", "%end 1 2 1", "%output %0 injected", "after"])
        #expect(replies[safe: capture + 1]?.lines == ["after-capture"])
        #expect(!messages.contains(.output(pane: "%0", bytes: Array("injected".utf8))),
                "A line of text on the screen was treated as a real %output event")
    }

    @Test("An ST after %exit ends the stream, and later bytes produce no more messages")
    func terminatorAfterExitFinishesStream() {
        var reader = ControlStreamReader()
        #expect(reader.push(Data("\u{1B}P1000p%exit\r\n".utf8)) == [.exit(reason: nil)])
        #expect(reader.push(Data("\u{1B}\\%window-add @1\r\n".utf8)).isEmpty)
        #expect(reader.finished)
    }

    /// Regression: when the end line was split by the PTY into `…1\r` + `\r\n`, the terminator was not recognized, the block never closed,
    /// and the following reply (the next `%begin`) was swallowed as block data (2026-10-16, "a command timed out with no reply" on every launch).
    @Test("End line with an extra CR across chunks: the block closes as usual, the next reply starts as usual")
    func doubledCarriageReturnStillClosesBlock() {
        var reader = ControlStreamReader()
        var messages = reader.push(Data("\u{1B}P1000p%begin 1792183481 69095 1\r\n%6 node\r\n%end 1792183481 69095 1\r".utf8))
        messages += reader.push(Data("\r\n%begin 1792183481 69096 1\r\n%end 1792183481 69096 1\r\n".utf8))
        #expect(messages == [
            .begin(command: 69095, timestamp: 1792183481, flags: 1), .data("%6 node"),
            .end(command: 69095, timestamp: 1792183481, flags: 1),
            .begin(command: 69096, timestamp: 1792183481, flags: 1),
            .end(command: 69096, timestamp: 1792183481, flags: 1),
        ])
    }

    /// Regression: a pane writes `─█` in two writes and tmux pushes two `%output`s, the first ending in half a UTF-8 character
    /// (fixture `output_split_utf8`, captured live on an isolated tmux 3.8 socket, 2026-11-11). Decoding line by line into a String
    /// turned each half into U+FFFD, and Claude Code's box-drawing characters became runs of `��`. The reassembled bytes must equal what the pane wrote.
    @Test("A multibyte character spanning two %output messages: bytes are handed out verbatim", arguments: [false, true])
    func multibyteCharacterSplitAcrossOutputLines(byteByByte: Bool) throws {
        let (messages, _) = readAll(try fixture("output_split_utf8"), byteByByte: byteByByte)
        let bytes = messages.flatMap { message -> [UInt8] in
            if case .output(_, let bytes) = message { return bytes }
            return []
        }
        let expected = Array("split: ─█ end".utf8)
        #expect(bytes.firstRange(of: expected) != nil)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("\u{FFFD}"))
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }

}
