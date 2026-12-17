import Foundation

/// Something that can receive a terminal byte stream and change the grid size.
///
/// Two implementations: the headless `PaneTerminalSession` (for tests and golden comparison) and
/// the GUI-side adapter wrapping `TerminalView`. This abstraction was forced out by a second real use case,
/// not designed in advance — with only one implementation in Phase 0 it should not have existed.
@MainActor
public protocol TerminalSink: AnyObject {
    func feed(_ bytes: [UInt8])
    func resize(cols: Int, rows: Int)
}
