import Foundation

/// The guard-line fields of an already-open reply block. tmux uses the **same** (timestamp, command number, flags)
/// for `%begin` and its paired `%end`/`%error` (visible line by line in the two `capture_*` fixtures and
/// `basic_session`); these three fields are the only basis for recognizing the real terminator.
public struct ControlBlockGuard: Equatable, Sendable {
    public let timestamp: Int
    public let command: Int
    public let flags: Int
    /// The part of the terminator after the verb, matching how tmux writes guard lines (`%ld %u %d`: no leading zeros, no `+`).
    let terminatorFields: String

    public init(timestamp: Int, command: Int, flags: Int) {
        self.timestamp = timestamp
        self.command = command
        self.flags = flags
        terminatorFields = "\(timestamp) \(command) \(flags)"
    }
}

public enum ControlMessageParser {
    /// Parse one line of the control stream.
    ///
    /// `openBlock` is not an optional optimization, it is required for correctness: command output lines **may** start with `%`,
    /// because pane ids look exactly like that (`list-panes -F '#{pane_id}|…'` prints `%0|80x24`).
    /// Parsing without context would treat it as an unknown notification and drop it, and the caller would get an empty result.
    /// tmux never inserts notifications inside a `%begin`/`%end` block, so everything in a block other than the terminator is data.
    ///
    /// **A terminator inside a block must match `%begin` field by field.** The block holds command output carried out by tmux verbatim,
    /// and a screen grabbed by `capture-pane` can perfectly well contain a line `%end 1 2 1` (it shows up when you cat this repo's fixtures or
    /// read the control-mode log). Earlier, only the prefix was checked and such a line would close the block early: the remaining lines of the real reply
    /// fell outside the block and were parsed as notifications (`%output …` text became real events), and the real `%end` then matched
    /// no block, so the command queue was off by one and every later reply went to the wrong caller (fixture `capture_end_lookalike`).
    /// The comparison is on the **raw text**, not the numeric value: comparing fields via `Int(_:)` would let `%end 0100 5 1` and `%end 100 5 +1`
    /// close the block as well, which tmux never writes (found by the generated inputs of `ControlFramingPropertyTests`).
    public static func parse(_ line: String, openBlock: ControlBlockGuard? = nil) -> ControlMessage {
        if let openBlock {
            if line.hasPrefix("%end "), line.dropFirst(5) == openBlock.terminatorFields {
                return .end(command: openBlock.command, timestamp: openBlock.timestamp,
                            flags: openBlock.flags)
            }
            if line.hasPrefix("%error "), line.dropFirst(7) == openBlock.terminatorFields {
                return .error(command: openBlock.command, timestamp: openBlock.timestamp,
                              flags: openBlock.flags)
            }
            return .data(line)
        }
        guard line.hasPrefix("%") else { return .data(line) }
        let fields = line.split(separator: " ").map(String.init)
        guard let verb = fields.first else { return .unknown(line) }

        switch verb {
        case "%begin", "%end", "%error":
            guard fields.count >= 4,
                  let timestamp = Int(fields[1]),
                  let command = Int(fields[2]),
                  let flags = Int(fields[3]) else { return .unknown(line) }
            switch verb {
            case "%begin": return .begin(command: command, timestamp: timestamp, flags: flags)
            case "%end":   return .end(command: command, timestamp: timestamp, flags: flags)
            default:       return .error(command: command, timestamp: timestamp, flags: flags)
            }

        case "%output":
            guard fields.count >= 2 else { return .unknown(line) }
            return .output(pane: fields[1],
                           bytes: TmuxEscaping.decodeOutput(remainder(of: line, afterFields: 2)))

        case "%extended-output":
            // Form: %extended-output %12 <age> : <data>
            guard fields.count >= 4, let age = Int(fields[2]) else { return .unknown(line) }
            let tail = remainder(of: line, afterFields: 3)
            let payload = tail.hasPrefix(": ") ? String(tail.dropFirst(2)) : tail
            return .extendedOutput(pane: fields[1], age: age,
                                   bytes: TmuxEscaping.decodeOutput(payload))

        case "%pause":
            guard fields.count >= 2 else { return .unknown(line) }
            return .pause(pane: fields[1])

        case "%continue":
            guard fields.count >= 2 else { return .unknown(line) }
            return .continued(pane: fields[1])

        case "%session-changed":
            guard fields.count >= 2 else { return .unknown(line) }
            return .sessionChanged(session: fields[1], name: remainder(of: line, afterFields: 2))

        case "%session-renamed":
            guard fields.count >= 2 else { return .unknown(line) }
            return .sessionRenamed(session: fields[1], name: remainder(of: line, afterFields: 2))

        case "%sessions-changed":
            return .sessionsChanged

        case "%session-window-changed":
            guard fields.count >= 3 else { return .unknown(line) }
            return .sessionWindowChanged(session: fields[1], window: fields[2])

        case "%window-add":
            guard fields.count >= 2 else { return .unknown(line) }
            return .windowAdd(window: fields[1])

        case "%window-close":
            guard fields.count >= 2 else { return .unknown(line) }
            return .windowClose(window: fields[1])

        case "%unlinked-window-close":
            guard fields.count >= 2 else { return .unknown(line) }
            return .unlinkedWindowClose(window: fields[1])

        case "%unlinked-window-add":
            guard fields.count >= 2 else { return .unknown(line) }
            return .windowAdd(window: fields[1])

        case "%unlinked-window-renamed", "%window-renamed":
            guard fields.count >= 2 else { return .unknown(line) }
            return .windowRenamed(window: fields[1], name: remainder(of: line, afterFields: 2))

        case "%window-pane-changed":
            guard fields.count >= 3 else { return .unknown(line) }
            return .windowPaneChanged(window: fields[1], pane: fields[2])

        case "%layout-change":
            guard fields.count >= 3 else { return .unknown(line) }
            return .layoutChange(window: fields[1],
                                 layout: fields[2],
                                 visibleLayout: fields.count > 3 ? fields[3] : fields[2],
                                 flags: fields.count > 4 ? fields[4] : "")

        case "%subscription-changed":
            // `%subscription-changed name session-id window-id window-index pane-id ... : value`
            guard fields.count >= 2 else { return .unknown(line) }
            return .subscriptionChanged(name: fields[1])

        case "%exit":
            let reason = remainder(of: line, afterFields: 1)
            return .exit(reason: reason.isEmpty ? nil : reason)

        // Known notifications this spike does not consume; swallowed explicitly so they do not pollute the unknown count.
        case "%client-detached", "%client-session-changed",
             "%message", "%paste-buffer-changed", "%paste-buffer-deleted", "%config-error":
            return .data(line)

        default:
            return .unknown(line)
        }
    }

    /// Parse one line of raw bytes. Outside a block, the payload of `%output` / `%extended-output` is taken straight from the bytes, not through String:
    /// the payload may begin or end with half a UTF-8 character (`ControlFrameDecoder.pushRaw`). Other lines are handled as before.
    public static func parse(rawLine: Data, openBlock: ControlBlockGuard? = nil) -> ControlMessage {
        if openBlock == nil, rawLine.first == UInt8(ascii: "%") {
            let bytes = [UInt8](rawLine)
            if bytes.starts(with: outputPrefix) {
                let fields = splitFields(bytes, count: 2)
                if fields.count == 2 {
                    return .output(pane: String(decoding: fields[1], as: UTF8.self),
                                   bytes: TmuxEscaping.decodeOutput(bytes: remainderBytes(bytes, afterFields: 2)))
                }
            } else if bytes.starts(with: extendedOutputPrefix) {
                let fields = splitFields(bytes, count: 3)
                if fields.count == 3, let age = Int(String(decoding: fields[2], as: UTF8.self)) {
                    var payload = remainderBytes(bytes, afterFields: 3)
                    if payload.starts(with: [UInt8(ascii: ":"), UInt8(ascii: " ")]) { payload.removeFirst(2) }
                    return .extendedOutput(pane: String(decoding: fields[1], as: UTF8.self), age: age,
                                           bytes: TmuxEscaping.decodeOutput(bytes: payload))
                }
            }
        }
        return parse(String(decoding: rawLine, as: UTF8.self), openBlock: openBlock)
    }

    private static let outputPrefix = Array("%output ".utf8)
    private static let extendedOutputPrefix = Array("%extended-output ".utf8)

    /// The first `count` space-separated fields (fewer if there are not enough).
    private static func splitFields(_ bytes: [UInt8], count: Int) -> [ArraySlice<UInt8>] {
        var fields: [ArraySlice<UInt8>] = []
        var start = 0
        while fields.count < count, start <= bytes.count {
            let end = bytes[start...].firstIndex(of: 0x20) ?? bytes.count
            fields.append(bytes[start..<end])
            start = end + 1
        }
        return fields
    }

    /// Byte version of `remainder(of:afterFields:)`.
    private static func remainderBytes(_ bytes: [UInt8], afterFields n: Int) -> [UInt8] {
        var index = 0
        for _ in 0..<n {
            guard let space = bytes[index...].firstIndex(of: 0x20) else { return [] }
            index = space + 1
        }
        return Array(bytes[index...])
    }

    /// Returns the raw remaining text after skipping the first n space-separated fields (internal spaces preserved).
    static func remainder(of line: String, afterFields n: Int) -> String {
        var index = line.startIndex
        var skipped = 0
        while skipped < n {
            guard let space = line[index...].firstIndex(of: " ") else { return "" }
            index = line.index(after: space)
            skipped += 1
        }
        return String(line[index...])
    }
}
