import Foundation

/// Splits the raw byte stream of `tmux -CC` into protocol lines.
///
/// Measured stream shape (tmux 3.6a):
///   ESC P 1 0 0 0 p  %begin …\r\n … %exit\r\n  ESC \
/// i.e. the whole stream is wrapped in a DCS, and each line ends with CRLF.
///
/// **It only splits lines; it does not decide when the stream ends.** The trailing `ESC \` cannot be recognized by searching the bytes for it: the bytes in a command reply block
/// are carried out by tmux verbatim (the output of `capture-pane -e` is not escaped to
/// `\033` the way `%output` is), and a single OSC 8 hyperlink on screen carries two `ESC \`. This code used to
/// declare the end on finding `ESC \` anywhere in the buffer, so as soon as a pane held a hyperlink, every rebuild capture would treat the connection
/// as exited and drop it, then capture again after reconnecting and drop again (fixture `capture_osc8_hyperlink`).
/// The end is decided by `ControlStreamReader` when it reads `%exit` outside a block; the `ESC \` after `%exit`
/// is not followed by a newline, so it stays in `pending` and never becomes a line.
public struct ControlFrameDecoder: Sendable {
    private static let dcsStart = Data([0x1B, 0x50, 0x31, 0x30, 0x30, 0x30, 0x70]) // ESC P 1000 p

    private var pending = Data()
    private var wrapperResolved = false

    public init() {}

    public mutating func push(_ chunk: Data) -> [String] {
        pushRaw(chunk).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Same as `push`, but hands out the raw bytes of each line. `%output` must take this path: tmux pushes pane output in the chunks it read,
    /// so one multibyte character can be split across two `%output` messages, and decoding line by line into a String would turn each half into U+FFFD
    /// (Claude Code's box-drawing `─` became runs of `��`, measured on tmux 3.8, 2026-11-11).
    public mutating func pushRaw(_ chunk: Data) -> [Data] {
        pending.append(chunk)

        if !wrapperResolved {
            guard let first = pending.first else { return [] }
            if first != 0x1B {
                wrapperResolved = true
            } else if let range = pending.range(of: Self.dcsStart) {
                pending.removeSubrange(pending.startIndex..<range.upperBound)
                wrapperResolved = true
            } else if pending.count >= Self.dcsStart.count {
                wrapperResolved = true      // it is ESC but not our DCS; leave it to line splitting
            } else {
                return []                   // not enough bytes to decide yet; wait for the next chunk
            }
        }

        var lines: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var slice = pending[pending.startIndex..<newline]
            // Strip **all** CRs at the end of the line, not just one. The macOS PTY delivers 1024 bytes at a time, and when ONLCR turns `\n` into
            // `\r\n` exactly across a chunk boundary, an extra CR appears: measured reads of `…%end 1792183481 69095 1\r`
            // as one chunk followed by `\r\n` as another (tmux 3.6a, macOS 26, 2026-10-16). Stripping only one leaves the end line as
            // `1\r`, the flags fail to parse, the terminator is not recognized, and the block never closes; every later reply is swallowed as in-block data,
            // and after 10 seconds the connection is declared faulty — the user sees "Disconnected (a command timed out with no reply)" on every launch.
            while slice.last == 0x0D { slice = slice.dropLast() }
            lines.append(Data(slice))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }
}
