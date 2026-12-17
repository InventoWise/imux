import Foundation
import Testing
@testable import TmuxCore

/// A generative test of the framing invariant: **any byte appearing in the body of a command reply block does not change the framing result.**
///
/// The only exception is a line `%end`/`%error` identical word for word to `%begin`: that is an ambiguity of the protocol itself, which tmux
/// itself cannot tell apart, and the generator does not produce it. Otherwise the block body is command output carried out by tmux verbatim (`capture-pane -e`
/// does not escape), and whatever can be on the screen can be in a block. Point fixtures covered only the two cases already hit
/// (`ESC \` taken as end of stream, a line `%end 1 2 1` closing a block early); here we cover the whole "class":
///
/// - The skeleton is a really captured fixture (the repo convention is never to hand-write fixtures); the guard lines and the lines outside blocks stay byte for byte as they were,
///   and only the block bodies are mutated: inserting `ESC \`, OSC 8, CR, invalid UTF-8, overlong lines, and lines starting with `%end `/`%error `/
///   `%exit`/`%output `/`%begin ` (including ones that differ from the guard by a single field, or have the same value written differently).
/// - Expected values do not come from the code under test: this file cuts the skeleton into segments by "guard lines identical word for word", and the expected message sequence is written straight from the segments.
/// - Bytes are fed in chunks of random size: PTY chunk boundaries are arbitrary and can split CRLF, `ESC \` and multibyte characters.
///
/// The seed is fixed, and the failure message carries the seed of that round so it can be reproduced alone. This property and the mutation categories are also the cross-language spec
/// for the future Rust core (spike/tauri-xterm): the same fixtures, the same mutation categories, the same assertions.
/// Reproducing the same inputs bit for bit would also require copying the value algorithm of the Swift standard library's `random(in:using:)`; not required.
@Suite("Framing invariant: no byte in a block body changes the framing")
struct ControlFramingPropertyTests {
    static let fixtures = ["capture_osc8_hyperlink", "capture_end_lookalike",
                           "basic_session", "structural_events", "pause_resume"]

    @Test("Message sequence matches the skeleton: exactly one block per %begin, block bodies line-for-line identical, stream does not end early",
          arguments: fixtures)
    func framingIsUnchangedByBodyBytes(fixture: String) throws {
        let skeleton = try Skeleton(fixture: fixture)
        let base = fnv1a(fixture)
        for iteration in 0..<100 {
            let seed = base &+ UInt64(iteration)
            var rng = SplitMix64(seed: seed)
            let chunk = ChunkSize.random(&rng)
            let mutated = skeleton.mutated(allowLong: chunk != .tiny, &rng)
            let (messages, finished) = feed(mutated.bytes, chunk, &rng)

            if let divergence = firstDivergence(mutated.expected, messages) {
                Issue.record("\(fixture) seed \(seed): \(divergence)")
                return
            }
            #expect(finished, "\(fixture) seed \(seed): the stream should end after reading %exit")
        }
    }

    /// Run the command queue on top of the reader as well: cutting blocks correctly is not enough, FIFO pairing relies on "one send, one reply block".
    @Test("FIFO pairing does not shift: the i-th written command gets the i-th reply block", arguments: fixtures)
    func queuePairingIsUnchangedByBodyBytes(fixture: String) async throws {
        let skeleton = try Skeleton(fixture: fixture)
        let base = fnv1a(fixture) ^ 0xF1F0
        for iteration in 0..<20 {
            let seed = base &+ UInt64(iteration)
            var rng = SplitMix64(seed: seed)
            let chunk = ChunkSize.random(&rng)
            let mutated = skeleton.mutated(allowLong: chunk != .tiny, &rng)
            let (messages, _) = feed(mutated.bytes, chunk, &rng)
            let replies = mutated.replyBlocks
            let order = WriteOrder()
            let queue = TmuxCommandQueue { order.record($0) }

            let responses = await withTaskGroup(
                of: (String, CommandResponse?).self
            ) { group -> [String: CommandResponse?] in
                for index in replies.indices {
                    group.addTask { ("cmd-\(index)\n", try? await queue.send("cmd-\(index)")) }
                }
                #expect(await order.waitFor(replies.count))
                for message in messages { await queue.ingest(message) }
                // When the stream is truncated some commands never get a reply block: at cleanup let them return with an error, recorded as a failure rather than hanging.
                await queue.failAll(TmuxCommandQueue.QueueError.disconnected)
                var collected: [String: CommandResponse?] = [:]
                for await (command, response) in group { collected[command] = response }
                return collected
            }

            for (position, command) in order.all().enumerated() {
                let want = replies[position]
                guard let got = responses[command] ?? nil else {
                    Issue.record("\(fixture) seed \(seed): command #\(position) did not get a reply block (should be #\(want.command))")
                    return
                }
                guard got.command == want.command, got.lines == want.lines,
                      got.isError == want.isError else {
                    Issue.record("\(fixture) seed \(seed): command #\(position) got block #\(got.command) (\(got.lines.count) lines), should be #\(want.command) (\(want.lines.count) lines)")
                    return
                }
            }
        }
    }
}

// MARK: - Skeleton and mutation

/// The fixture is cut into segments by guard lines. How guard lines are recognized is the spec itself: a line `%begin T C F` outside a block opens a block,
/// and inside a block a `%end T C F` / `%error T C F` identical to it word for word closes the block.
private struct Skeleton {
    struct Block {
        let beginRaw: [UInt8], endRaw: [UInt8]
        let timestamp: Int, command: Int, flags: Int
        let isError: Bool
        /// The lines of the block body, without LF, keeping the CR at the end of the line (consistent with the captured bytes).
        var body: [[UInt8]]

        var guardFields: String { "\(timestamp) \(command) \(flags)" }
        func isTerminator(_ text: String) -> Bool {
            text == "%end \(guardFields)" || text == "%error \(guardFields)"
        }
    }

    enum Segment {
        /// Lines outside blocks; `raw` includes the trailing CRLF.
        case line(raw: [UInt8], text: String)
        case block(Block)
    }

    struct Mutated {
        let bytes: [UInt8]
        let expected: [ControlMessage]
        let replyBlocks: [CommandResponse]
    }

    private static let dcsStart: [UInt8] = Array("\u{1B}P1000p".utf8)

    var prefix: [UInt8] = []
    var segments: [Segment] = []
    /// The bytes after the last LF (the `ESC \` that closes the DCS after `%exit`).
    var trailer: [UInt8] = []

    init(fixture name: String) throws {
        let url = try #require(Bundle.module.url(
            forResource: name, withExtension: "txt", subdirectory: "Fixtures"))
        var bytes = [UInt8](try Data(contentsOf: url))
        if bytes.starts(with: Self.dcsStart) {
            prefix = Self.dcsStart
            bytes.removeFirst(Self.dcsStart.count)
        }
        var rawLines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map(Array.init)
        trailer = rawLines.removeLast()

        var open: Block?
        for content in rawLines {
            let text = lineText(content)
            if var block = open {
                if block.isTerminator(text) {
                    segments.append(.block(Block(
                        beginRaw: block.beginRaw, endRaw: content + [0x0A],
                        timestamp: block.timestamp, command: block.command, flags: block.flags,
                        isError: text.hasPrefix("%error"), body: block.body)))
                    open = nil
                } else {
                    block.body.append(content)
                    open = block
                }
                continue
            }
            let fields = text.split(separator: " ", omittingEmptySubsequences: false)
            if fields.count == 4, fields[0] == "%begin",
               let t = Int(fields[1]), let c = Int(fields[2]), let f = Int(fields[3]),
               text == "%begin \(t) \(c) \(f)" {
                open = Block(beginRaw: content + [0x0A], endRaw: [], timestamp: t, command: c,
                             flags: f, isError: false, body: [])
            } else {
                segments.append(.line(raw: content + [0x0A], text: text))
            }
        }
        #expect(open == nil, "\(name): a block was not closed, the fixture is incomplete")
        #expect(segments.contains { if case .block = $0 { true } else { false } })
    }

    /// - Parameter allowLong: no overlong lines when feeding in small chunks: for every chunk pushed the decoder rescans the unfinished buffer from the start for LF,
    ///   so a line of tens of KB fed a few bytes per chunk is quadratic, and the unit test would drag to seconds.
    func mutated(allowLong: Bool, _ rng: inout SplitMix64) -> Mutated {
        var bytes = prefix
        var expected: [ControlMessage] = []
        var replies: [CommandResponse] = []
        for segment in segments {
            switch segment {
            case .line(let raw, let text):
                bytes += raw
                expected.append(ControlMessageParser.parse(text))
            case .block(var block):
                mutateBody(&block, allowLong: allowLong, &rng)
                bytes += block.beginRaw
                expected.append(.begin(command: block.command, timestamp: block.timestamp,
                                       flags: block.flags))
                let lines = block.body.map(lineText)
                for (content, text) in zip(block.body, lines) {
                    bytes += content + [0x0A]
                    expected.append(.data(text))
                }
                bytes += block.endRaw
                expected.append(block.isError
                    ? .error(command: block.command, timestamp: block.timestamp, flags: block.flags)
                    : .end(command: block.command, timestamp: block.timestamp, flags: block.flags))
                if block.flags != 0 {
                    replies.append(CommandResponse(command: block.command, lines: lines,
                                                   isError: block.isError))
                }
            }
        }
        bytes += trailer
        return Mutated(bytes: bytes, expected: expected, replyBlocks: replies)
    }

    private func mutateBody(_ block: inout Block, allowLong: Bool, _ rng: inout SplitMix64) {
        for _ in 0..<Int.random(in: 0...5, using: &rng) {
            if !block.body.isEmpty, Bool.random(using: &rng) {
                let row = Int.random(in: block.body.indices, using: &rng)
                let at = Int.random(in: 0...block.body[row].count, using: &rng)
                block.body[row].insert(contentsOf: Hostile.fragment(&rng), at: at)
            } else {
                let at = Int.random(in: 0...block.body.count, using: &rng)
                block.body.insert(Hostile.line(block, allowLong: allowLong, &rng), at: at)
            }
        }
        // If a mutation happens to assemble a terminator identical word for word (e.g. a CR appended at the end of a near-line gets stripped), break it:
        // that line should close the block per the protocol, and is outside the scope of this property.
        for row in block.body.indices where block.isTerminator(lineText(block.body[row])) {
            block.body[row].insert(0x78, at: 0)
        }
    }
}

/// "Protocol-looking" bytes that may appear in a block body.
private enum Hostile {
    static let fragments: [[UInt8]] = [
        [0x1B, 0x5C],                                                              // ST
        Array("\u{1B}]8;;https://example.com/?a=1\u{1B}\\LINK\u{1B}]8;;\u{1B}\\".utf8), // OSC 8, ST-terminated
        Array("\u{1B}]8;;https://example.com\u{07}BEL\u{1B}]8;;\u{07}".utf8),         // OSC 8, BEL-terminated
        [0x0D], [0x0D, 0x0D],
        [0xFF], [0xC3], [0xED, 0xA0, 0x80], [0xF0, 0x9F], [0x80, 0x80],             // invalid UTF-8
        Array("\u{1B}P1000p".utf8),                                                // DCS start
        Array("\u{1B}\\%exit".utf8),
        Array("%end ".utf8), [0x00],
        Array("中文".utf8),                                                         // would be split by later insertions
    ]

    static func fragment(_ rng: inout SplitMix64) -> [UInt8] {
        fragments[Int.random(in: fragments.indices, using: &rng)]
    }

    static func line(_ block: Skeleton.Block, allowLong: Bool, _ rng: inout SplitMix64) -> [UInt8] {
        let fields = block.guardFields
        var line: [UInt8]
        switch Int.random(in: 0..<16, using: &rng) {
        case 0: line = Array("%end \(nearMiss(block, &rng))".utf8)
        case 1: line = Array("%error \(nearMiss(block, &rng))".utf8)
        case 2: line = Array(["%end 1 2 1", "%error 1 2 1"].randomElement(using: &rng)!.utf8)
        case 3: line = Array(["%exit", "%exit server exited"].randomElement(using: &rng)!.utf8)
        case 4: line = Array("%output %0 injected".utf8)
        case 5: line = Array("%begin \(fields)".utf8)
        case 6: line = Array("%begin \(nearMiss(block, &rng))".utf8)
        case 7: line = Array(["%end \(fields) ", " %end \(fields)", "%end  \(fields)",
                              "%END \(fields)", "%end \(fields)\t"].randomElement(using: &rng)!.utf8)
        case 8: line = Array(["%sessions-changed", "%window-add @9", "%0|80x24"]
                                .randomElement(using: &rng)!.utf8)
        case 9: line = []
        case 10 where allowLong:
            line = (0..<Int.random(in: 2_000...20_000, using: &rng))
                .map { _ in UInt8.random(in: 0x20...0x7E, using: &rng) }
        case 11:
            line = (0..<Int.random(in: 0...200, using: &rng)).map { _ in
                let byte = UInt8.random(in: 0...0xFF, using: &rng)
                return byte == 0x0A ? 0x0B : byte
            }
        default:
            line = Array("%end \(nearMiss(block, &rng))".utf8)
        }
        if Int.random(in: 0..<3, using: &rng) == 0 {
            line.insert(contentsOf: fragment(&rng), at: Int.random(in: 0...line.count, using: &rng))
        }
        switch Int.random(in: 0..<10, using: &rng) {
        case 0: break                                  // no CR
        case 1: line += [0x0D, 0x0D]                   // extra CR at the PTY chunk boundary
        default: line += [0x0D]
        }
        return line
    }

    /// Differs from the guard by a single field: a different value, or the same value written differently (tmux writes unsigned decimal without leading zeros).
    static func nearMiss(_ block: Skeleton.Block, _ rng: inout SplitMix64) -> String {
        var fields = [block.timestamp, block.command, block.flags].map(String.init)
        let index = Int.random(in: 0..<3, using: &rng)
        let value = [block.timestamp, block.command, block.flags][index]
        switch Int.random(in: 0..<7, using: &rng) {
        case 0: fields[index] = String(value + 1)
        case 1: fields[index] = String(value - 1)
        case 2: fields[index] = "0" + fields[index]
        case 3: fields[index] = "+" + fields[index]
        case 4: fields[index] += "x"
        case 5: fields.remove(at: index)
        default: fields.append("0")
        }
        return fields.joined(separator: " ")
    }
}

// MARK: - Feeding and comparing

/// The expected line text: strip all trailing CRs, then decode as UTF-8 (invalid bytes become U+FFFD) — the line-splitting spec of the decoder.
private func lineText(_ content: [UInt8]) -> String {
    var end = content.endIndex
    while end > content.startIndex, content[end - 1] == 0x0D { end -= 1 }
    return String(decoding: content[..<end], as: UTF8.self)
}

/// Upper bound on the size of each fed chunk: all at once, 1–8 bytes (splits CRLF and `ESC \`), 1–1500 bytes.
private enum ChunkSize: CaseIterable {
    case whole, tiny, medium

    static func random(_ rng: inout SplitMix64) -> ChunkSize { allCases.randomElement(using: &rng)! }
}

private func feed(_ bytes: [UInt8], _ size: ChunkSize,
                  _ rng: inout SplitMix64) -> ([ControlMessage], Bool) {
    var reader = ControlStreamReader()
    var messages: [ControlMessage] = []
    let maxChunk = switch size {
    case .whole: bytes.count
    case .tiny: 8
    case .medium: 1_500
    }
    var start = 0
    while start < bytes.count {
        let end = min(bytes.count, start + Int.random(in: 1...max(1, maxChunk), using: &rng))
        messages += reader.push(Data(bytes[start..<end]))
        start = end
    }
    return (messages, reader.finished)
}

private func firstDivergence(_ expected: [ControlMessage], _ actual: [ControlMessage]) -> String? {
    guard expected != actual else { return nil }
    let index = expected.indices.first { $0 >= actual.count || expected[$0] != actual[$0] }
        ?? expected.count
    func describe(_ messages: [ControlMessage]) -> String {
        messages.indices.contains(index) ? String(String(describing: messages[index]).prefix(160)) : "(none)"
    }
    return "Messages first differ at #\(index): expected \(describe(expected)), got \(describe(actual)); "
        + "expected \(expected.count) in total, got \(actual.count)"
}

/// Records the order in which commands were written. Recorded synchronously under a lock, same reasoning as `TmuxCommandQueueTests.Recorder`:
/// the write closure must complete synchronously inside the critical section of `send`, so that what is recorded is the real write order.
private final class WriteOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var written: [String] = []

    func record(_ command: String) { lock.withLock { written.append(command) } }
    func all() -> [String] { lock.withLock { written } }

    func waitFor(_ count: Int) async -> Bool {
        for _ in 0..<1000 {
            if all().count >= count { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }
}

/// SplitMix64: the state is one UInt64 and the algorithm is a few lines, which makes it easy to reproduce the same inputs bit for bit in another language.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The seed is derived from the fixture name (`String.hashValue` differs per process and cannot be used).
private func fnv1a(_ text: String) -> UInt64 {
    text.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
}
