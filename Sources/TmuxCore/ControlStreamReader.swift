import Foundation

/// Byte stream → protocol messages. Line splitting (`ControlFrameDecoder`) and block context live in one place, because
/// "is this line protocol?" can only be judged by knowing "are we inside a reply block right now?": the bytes inside a block are
/// command output carried out by tmux verbatim, and can be anything (see the two `capture_*` fixtures).
public struct ControlStreamReader: Sendable {
    private var decoder = ControlFrameDecoder()
    /// The currently open reply block. Inside a block, only an `%end`/`%error` that matches it field by field closes it.
    private var openBlock: ControlBlockGuard?

    /// `%exit` was read outside a block. Later bytes (tmux appends one more `ESC \` to close the DCS) produce no more messages.
    public private(set) var finished = false

    public init() {}

    public mutating func push(_ chunk: Data) -> [ControlMessage] {
        guard !finished else { return [] }
        var messages: [ControlMessage] = []
        for line in decoder.pushRaw(chunk) {
            let message = ControlMessageParser.parse(rawLine: line, openBlock: openBlock)
            switch message {
            case .begin(let command, let timestamp, let flags):
                openBlock = ControlBlockGuard(timestamp: timestamp, command: command, flags: flags)
            case .end, .error: openBlock = nil
            case .exit: finished = true
            default: break
            }
            messages.append(message)
            if finished { break }
        }
        return messages
    }
}
