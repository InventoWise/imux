import Foundation

public enum TmuxEscaping {
    /// Decode the payload of an `%output` line.
    /// tmux writes non-printable bytes and the backslash itself as three-digit octal (`\033` `\015` `\012` `\134`).
    public static func decodeOutput(_ text: String) -> [UInt8] {
        decodeOutput(bytes: Array(text.utf8))
    }

    /// Byte version: the payload may be half a UTF-8 character, so it must not become a String first (see `ControlFrameDecoder.pushRaw`).
    public static func decodeOutput(bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x5C, i + 3 < bytes.count,
               let value = octalTriple(bytes[i + 1], bytes[i + 2], bytes[i + 3]) {
                out.append(value)
                i += 4
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    /// Encode a string into the hex byte sequence that `send-keys -H` needs.
    /// Hex rather than `-l` is used to sidestep the whole class of escaping problems with `;`, quotes and braces in tmux's command syntax.
    public static func hexBytes(_ s: String) -> [String] {
        Array(s.utf8).map { String(format: "%02x", $0) }
    }

    private static func octalTriple(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8? {
        func digit(_ x: UInt8) -> Int? { (0x30...0x37).contains(x) ? Int(x - 0x30) : nil }
        guard let a = digit(a), let b = digit(b), let c = digit(c) else { return nil }
        let value = a * 64 + b * 8 + c
        return value <= 0xFF ? UInt8(value) : nil
    }
}
