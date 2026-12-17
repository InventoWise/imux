import Foundation
import Testing
@testable import TmuxCore

@Suite("Control Mode message parsing")
struct ControlMessageParserTests {
    /// Single-line notifications outside a block → messages. Each line is an independent regression; the explanation is written next to the line.
    @Test("Single-line parsing", arguments: [
        // Field order: %begin <timestamp> <command-number> <flags>
        ("%begin 1786248699 276 0", ControlMessage.begin(command: 276, timestamp: 1786248699, flags: 0)),
        ("%end 1786248699 276 0", .end(command: 276, timestamp: 1786248699, flags: 0)),
        ("%error 1786248702 285 1", .error(command: 285, timestamp: 1786248702, flags: 1)),
        // The output payload is octal-escaped.
        (#"%output %12 hi\015\012"#, .output(pane: "%12", bytes: Array("hi\r\n".utf8))),
        // Spaces in the output payload are preserved (the payload is not split on spaces).
        ("%output %0 total 12 files here", .output(pane: "%0", bytes: Array("total 12 files here".utf8))),
        // %layout-change takes three arguments (layout / visible-layout / flags), not one.
        ("%layout-change @1 fd19,80x24,0,0{30x24,0,0,1,49x24,31,0,2} "
            + "fd19,80x24,0,0{30x24,0,0,1,49x24,31,0,2} *",
         .layoutChange(window: "@1",
                       layout: "fd19,80x24,0,0{30x24,0,0,1,49x24,31,0,2}",
                       visibleLayout: "fd19,80x24,0,0{30x24,0,0,1,49x24,31,0,2}",
                       flags: "*")),
        // Regression: both window-close variants must be recognized. Closing a window in the attached session sends
        // %window-close, in another session %unlinked-window-close (measured on tmux 3.8);
        // handling only the former makes a tab closed in the GUI not disappear.
        ("%window-close @4", .windowClose(window: "@4")),
        ("%unlinked-window-close @1", .unlinkedWindowClose(window: "@1")),
        // Session and window events.
        ("%session-changed $0 probe", .sessionChanged(session: "$0", name: "probe")),
        ("%session-window-changed $0 @1", .sessionWindowChanged(session: "$0", window: "@1")),
        ("%window-add @1", .windowAdd(window: "@1")),
        ("%window-pane-changed @1 %2", .windowPaneChanged(window: "@1", pane: "%2")),
        ("%sessions-changed", .sessionsChanged),
        ("%exit", .exit(reason: nil)),
        ("%exit server exited", .exit(reason: "server exited")),
        // A window name may contain spaces: the name runs to the end of the line.
        ("%window-renamed @1 my long name", .windowRenamed(window: "@1", name: "my long name")),
        // pause and continue (flow control).
        ("%pause %12", .pause(pane: "%12")),
        ("%continue %12", .continued(pane: "%12")),
    ])
    func parsesSingleLine(line: String, expected: ControlMessage) {
        #expect(ControlMessageParser.parse(line) == expected)
    }

    /// Regression test: a command output line may start with %, because pane ids look exactly like that.
    /// Parsing without block context would drop `%0|80x24` as an unknown notification,
    /// so the caller of list-panes got an empty result — measured in the integration tests as an out-of-bounds crash.
    @Test("An output line starting with % inside a block is data")
    func paneIDOutputInsideBlockIsData() {
        #expect(ControlMessageParser.parse("%0|80x24", openBlock: block) == .data("%0|80x24"))
        #expect(ControlMessageParser.parse("%12|$0|@3|vim", openBlock: block)
                == .data("%12|$0|@3|vim"))
        // Outside a block the same line is still parsed as a notification (and becomes unknown because it is not recognized) — this is the correct distinction.
        #expect(ControlMessageParser.parse("%0|80x24") == .unknown("%0|80x24"))
    }

    /// Inside a block only an %end / %error that matches %begin field by field is still treated as a protocol line; everything else is data.
    @Test("The terminator is still recognized inside a block")
    func blockTerminatorsStillRecognisedInsideBlock() {
        #expect(ControlMessageParser.parse("%end 100 5 1", openBlock: block)
                == .end(command: 5, timestamp: 100, flags: 1))
        #expect(ControlMessageParser.parse("%error 100 5 1", openBlock: block)
                == .error(command: 5, timestamp: 100, flags: 1))
        // If a notification really appears inside a block, it is treated as data too — tmux never does this, but we must not crash because of it.
        #expect(ControlMessageParser.parse("%window-add @1", openBlock: block)
                == .data("%window-add @1"))
    }

    /// Regression test: a line `%end 1 2 1` on the screen appears in the reply of capture-pane
    /// (see fixture `capture_end_lookalike` for the real stream). If any of the three fields does not match, it is data.
    @Test("A terminator inside a block whose fields do not match is data", arguments: [
        "%end 1 2 1", "%end 100 6 1", "%end 99 5 1", "%end 100 5 0",
        "%error 100 5 0", "%end 100 5 1 extra", "%end 100  5 1",
        "%end 0100 5 1", "%end 100 5 +1",
    ])
    func mismatchedTerminatorInsideBlockIsData(line: String) {
        #expect(ControlMessageParser.parse(line, openBlock: block) == .data(line))
    }

    private var block: ControlBlockGuard { ControlBlockGuard(timestamp: 100, command: 5, flags: 1) }

    @Test("A line not starting with % is block data")
    func nonPercentLineIsBlockData() {
        #expect(ControlMessageParser.parse("$0|@0|zsh|0|b25d,80x24,0,0,0")
                == .data("$0|@0|zsh|0|b25d,80x24,0,0,0"))
        #expect(ControlMessageParser.parse("parse error: unknown command: bogus")
                == .data("parse error: unknown command: bogus"))
    }

    @Test("Structural event classification")
    func structuralClassification() {
        #expect(ControlMessageParser.parse("%window-add @1").isStructural)
        #expect(ControlMessageParser.parse("%unlinked-window-close @1").isStructural)
        #expect(ControlMessageParser.parse("%layout-change @1 a b *").isStructural)
        #expect(!ControlMessageParser.parse("%output %0 hi").isStructural)
        #expect(!ControlMessageParser.parse("%begin 1 2 3").isStructural)
        // A change in the pane status subscription must trigger a re-list (`PaneStatusSubscription`).
        #expect(ControlMessageParser.parse("%subscription-changed imux-panes $0 - - - : %0=zsh ").isStructural)
    }

    /// The original text is taken from measurements on tmux 3.6a (spaces and colons in the value do no harm: only the name is taken).
    @Test("%subscription-changed takes the subscription name")
    func subscriptionChangedParsesName() {
        #expect(ControlMessageParser.parse("%subscription-changed imux-panes $0 - - - : %0=zsh %1=sleep ")
                == .subscriptionChanged(name: "imux-panes"))
        #expect(ControlMessageParser.parse("%subscription-changed") == .unknown("%subscription-changed"))
    }

    @Test("Every line of the real fixture can be parsed")
    func everyLineInRealFixtureParses() throws {
        let unknown = try Self.unknownLines(inFixture: "structural_events")
        #expect(unknown.isEmpty, "Unrecognized protocol lines: \(unknown)")
    }

    /// %extended-output is the only parsing branch in this plan that was written from the docs and measured afterwards.
    /// Measured shape: `%extended-output <pane> <age> : <data>`
    @Test("Parses the real extended-output fixture")
    func parsesRealExtendedOutputFixture() throws {
        let url = try #require(Bundle.module.url(
            forResource: "pause_resume", withExtension: "txt", subdirectory: "Fixtures"))
        var reader = ControlStreamReader()
        var extendedCount = 0
        var unknown: [String] = []
        for message in reader.push(try Data(contentsOf: url)) {
            switch message {
            case .extendedOutput(let pane, let age, _):
                extendedCount += 1
                #expect(pane == "%0")
                #expect(age >= 0)
            case .unknown(let raw): unknown.append(raw)
            default: break
            }
        }
        #expect(extendedCount > 10, "The fixture should contain %extended-output")
        #expect(unknown.isEmpty, "Unrecognized lines: \(unknown.prefix(3))")
    }

    /// Goes through the real consumption path (`ControlStreamReader` tracks block state) — without tracking,
    /// output lines starting with % inside a block would be misjudged.
    private static func unknownLines(inFixture name: String) throws -> [String] {
        let url = try #require(Bundle.module.url(
            forResource: name, withExtension: "txt", subdirectory: "Fixtures"))
        var reader = ControlStreamReader()
        return reader.push(try Data(contentsOf: url)).compactMap { message in
            if case .unknown(let raw) = message { return raw }
            return nil
        }
    }
}
