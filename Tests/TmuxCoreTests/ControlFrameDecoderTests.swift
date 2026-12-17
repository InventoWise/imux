import Foundation
import Testing
@testable import TmuxCore

/// Only the two most basic shapes remain at the line-splitting layer. Arbitrary chunk boundaries, an `ESC \` inside a line (OSC 8),
/// extra CRs at the end of a line, and real fixtures are covered one layer up by `ControlStreamReaderTests` (feed-all-at-once / byte-by-byte splits)
/// and `ControlFramingPropertyTests` (fixture skeleton + mutated block bodies).
@Suite("DCS deframing and line splitting")
struct ControlFrameDecoderTests {
    @Test("Strips the DCS header and splits lines on CRLF")
    func stripsDCSWrapperAndSplitsCRLF() {
        var decoder = ControlFrameDecoder()
        let raw = "\u{1B}P1000p%begin 1786248699 276 0\r\n%end 1786248699 276 0\r\n"
        let lines = decoder.push(Data(raw.utf8))
        #expect(lines == ["%begin 1786248699 276 0", "%end 1786248699 276 0"])
    }

    @Test("Tolerates a stream without the DCS wrapper")
    func toleratesStreamWithoutDCSWrapper() {
        var decoder = ControlFrameDecoder()
        let lines = decoder.push(Data("%window-add @1\r\n".utf8))
        #expect(lines == ["%window-add @1"])
    }
}
