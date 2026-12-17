import Foundation
import Observation
import SwiftTerm
import SwiftUI

// Terminal command status strip (spec 2026-10-16-imux-command-gutter-design.md).
//
// SwiftTerm parses OSC 133 itself (prompt rows, cell roles), but does not keep the exit code of `D`, and its
// 133 handler is internal, so registering our own handler would displace it. So the bytes are split at `C` / `D`
// **before** they enter SwiftTerm: the bytes before the split point are fed in first, at which moment `activeSemanticPromptOrigin`
// is this command's prompt row; record the row object, then feed the rest.

/// A splitter for OSC 133 `A` (prompt start) / `C` (command start) / `D` (command end) in the byte stream. A pure value type.
struct CommandMarkScanner {
    enum Segment: Equatable {
        case bytes([UInt8])
        /// `OSC 133;A`: split **after** the sequence (wait until SwiftTerm has recorded the new prompt row before looking it up).
        case promptStart
        /// `OSC 133;C`: split **before** the sequence.
        case commandStart
        /// `OSC 133;D[;exit code]`: split **before** the sequence.
        case commandEnd(exitCode: Int?)
        /// Erase screen `CSI [0-2] J`: split **after** the sequence (wait until SwiftTerm has finished erasing, then see which rows are empty).
        case eraseDisplay
    }

    /// The end of the previous batch may be a partial sequence: held over to be judged with the next batch. At most one sequence's length is held.
    private var carry: [UInt8] = []
    static let maxSequence = 48

    private static let prefix: [UInt8] = Array("\u{1B}]133;".utf8)
    private static let csi: [UInt8] = [0x1B, UInt8(ascii: "[")]

    mutating func split(_ input: [UInt8]) -> [Segment] {
        let bytes = carry + input
        carry = []
        var out: [Segment] = []
        var plain: [UInt8] = []
        var i = 0
        while i < bytes.count {
            guard bytes[i] == 0x1B else { plain.append(bytes[i]); i += 1; continue }
            switch Self.match(bytes, at: i) {
            case .incomplete:
                // If it still looks like a 133 sequence all the way to the end: hold it. Too long and it no longer looks like one; let it pass as is.
                if bytes.count - i <= Self.maxSequence {
                    carry = Array(bytes[i...])
                    i = bytes.count
                } else {
                    plain.append(bytes[i]); i += 1
                }
            case .other:
                plain.append(bytes[i]); i += 1
            case .found(let segment, let length):
                if !plain.isEmpty { out.append(.bytes(plain)); plain = [] }
                // The sequence itself is still fed to SwiftTerm: it relies on `A`/`C`/`D` to maintain prompt and output roles.
                let sequence = Segment.bytes(Array(bytes[i..<(i + length)]))
                if segment == .promptStart || segment == .eraseDisplay {
                    out.append(sequence); out.append(segment)
                } else {
                    out.append(segment); out.append(sequence)
                }
                i += length
            }
        }
        if !plain.isEmpty { out.append(.bytes(plain)) }
        return out
    }

    private enum Match {
        case found(Segment, length: Int)
        case incomplete
        case other
    }

    private static func match(_ b: [UInt8], at start: Int) -> Match {
        if start + 1 < b.count, b[start + 1] == UInt8(ascii: "[") { return matchErase(b, at: start) }
        // Prefix ESC ] 1 3 3 ;
        for (offset, expected) in prefix.enumerated() {
            let j = start + offset
            guard j < b.count else { return .incomplete }
            guard b[j] == expected else { return .other }
        }
        let actionIndex = start + prefix.count
        guard actionIndex < b.count else { return .incomplete }
        let action = b[actionIndex]
        guard action == UInt8(ascii: "A") || action == UInt8(ascii: "C") || action == UInt8(ascii: "D")
        else { return .other }
        // Find the end: BEL or ESC \.
        var j = actionIndex + 1
        while j < b.count {
            if b[j] == 0x07 {
                return .found(segment(action, params: b[(actionIndex + 1)..<j]), length: j + 1 - start)
            }
            if b[j] == 0x1B {
                guard j + 1 < b.count else { return .incomplete }
                guard b[j + 1] == UInt8(ascii: "\\") else { return .other }
                return .found(segment(action, params: b[(actionIndex + 1)..<j]), length: j + 2 - start)
            }
            j += 1
        }
        return .incomplete
    }

    /// `ESC [ J`, `ESC [ 0 J`, `ESC [ 1 J`, `ESC [ 2 J`. `3J` (clear scrollback) does not erase on-screen rows, so it does not count.
    private static func matchErase(_ b: [UInt8], at start: Int) -> Match {
        var j = start + csi.count
        guard j < b.count else { return .incomplete }
        if (UInt8(ascii: "0")...UInt8(ascii: "2")).contains(b[j]) {
            j += 1
            guard j < b.count else { return .incomplete }
        }
        return b[j] == UInt8(ascii: "J") ? .found(.eraseDisplay, length: j + 1 - start) : .other
    }

    /// `params` is the part after the action letter and before the terminator, shaped like `;0` or `;1;aid=…` or empty.
    private static func segment(_ action: UInt8, params: ArraySlice<UInt8>) -> Segment {
        if action == UInt8(ascii: "A") { return .promptStart }
        guard action == UInt8(ascii: "D") else { return .commandStart }
        let fields = String(decoding: params, as: UTF8.self).split(separator: ";")
        return .commandEnd(exitCode: fields.first.flatMap { Int($0) })
    }
}

/// Rows erased by an erase-screen. A strong reference: prevents an address from being reused after the object is freed and mistaking another row for this one.
struct ErasedLine {
    let line: BufferLine
    let marks: [String]
}

/// A command's record, keyed by the row its prompt is on.
///
/// Row objects get reused (when the scrollback buffer is full, `CircularList.recycle` repurposes the trimmed object as a new row), and the
/// `recycleGeneration` that would recognize reuse is not public. Use this instead: on reuse SwiftTerm clears the prompt mark on the row, and for it to become a
/// prompt row again it must first receive `A` — when `A` lands, the old record for this row is deleted (`CommandMarks.feed`).
struct CommandRecord {
    /// A strong reference: prevents an address from being reused after the object is freed and mistaking another row for this one.
    let line: BufferLine
    var startedAt: Date?
    var endedAt: Date?
    var exitCode: Int?
}

/// One mark in the left margin. The row number is a row **within the visible area** (0 = the first visible row).
struct GutterMark: Equatable, Identifiable {
    enum Kind: Equatable { case success, failure, running }
    let kind: Kind
    let row: Int
    /// How many rows it spans: a failure bar runs from the prompt row through to the end of the output; a dot is always 1.
    let span: Int
    let tooltip: String
    var id: Int { row }
}

/// A pane's command marks. Born and dying with `PaneController` — switching episode clears them (spec §2: capture-pane
/// carries no OSC 133, so earlier commands cannot be recovered).
@MainActor
@Observable
public final class CommandMarks {
    private(set) var visible: [GutterMark] = []
    /// Command bands, the pinned top row (spec 2026-10-16-imux-command-bands-design.md).
    private(set) var bands: [CommandBand] = []
    private(set) var sticky: StickyCommand?

    @ObservationIgnored private var records: [ObjectIdentifier: CommandRecord] = [:]
    @ObservationIgnored private var order: [ObjectIdentifier] = []
    @ObservationIgnored private var scanner = CommandMarkScanner()
    @ObservationIgnored private var recomputeScheduled = false
    /// Rows erased by an erase-screen yet still carrying an old prompt mark (key = row object). The value is the mark on the row at erase time: if the mark changed, it means
    /// the row has been written with a new prompt since, and no longer counts as erased.
    ///
    /// Why we keep our own: SwiftTerm's row marks are cleared only when the row object is recycled (the `BufferLine.destroySemanticState`
    /// comment: "never by cell mutations"), and `clear` (`ESC[H ESC[J ESC[3J` under tmux-256color)
    /// erases the text while the mark stays, so the old prompt's position still draws a command band and a dot (owner feedback, 2026-11-11).
    @ObservationIgnored private var erased: [ObjectIdentifier: ErasedLine] = [:]
    static let maxErased = 1000
    /// OSC 133 was seen in this episode: command bands do not depend on `C`/`D` records, but a pane with no hook connected must cost nothing (spec §3.1).
    @ObservationIgnored private var seenSemantic = false
    static let maxRecords = 1000
    /// The cap on searching upward for the owning prompt row (spec §3.2).
    static let ownerSearchLimit = 2000
    /// An interrupt the user pressed themselves: not counted as a failure (consistent with the sidebar "failed" rule).
    static let userInterruptCodes: Set<Int> = [130, 148]

    public init() {}

    /// Feed a batch of bytes: split at `C` / `D`, and at the split point record this command's prompt row.
    func feed(_ bytes: [UInt8], into terminal: Terminal, feed: ([UInt8]) -> Void, now: Date = Date()) {
        for segment in scanner.split(bytes) {
            switch segment {
            case .bytes(let chunk):
                feed(chunk)
            case .promptStart:
                seenSemantic = true
                // New prompt: this row (possibly an old object reused) must not carry the old command's state.
                if let origin = terminal.activeSemanticPromptOrigin,
                   let line = terminal.bufferLine(atRow: origin.row) {
                    let key = ObjectIdentifier(line)
                    if records.removeValue(forKey: key) != nil { order.removeAll { $0 == key } }
                    erased[key] = nil
                }
            case .eraseDisplay:
                if seenSemantic { noteErased(in: terminal) }
            case .commandStart:
                update(terminal) { $0.startedAt = now; $0.endedAt = nil; $0.exitCode = nil }
            case .commandEnd(let code):
                update(terminal) { $0.endedAt = now; $0.exitCode = code }
            }
        }
    }

    /// After an erase-screen: rows that became empty on screen but are still counted as prompt rows get recorded. Except the prompt row that has not been entered yet:
    /// for a prompt theme with a blank line in front, the first row is empty to begin with. After Enter (`clear` itself) it still counts as erased.
    private func noteErased(in terminal: Terminal) {
        guard !terminal.isCurrentBufferAlternate else { return }
        let top = terminal.getTopVisibleRow()
        let active = terminal.activeSemanticPromptOrigin.flatMap { origin in
            record(for: terminal.bufferLine(atRow: origin.row))?.startedAt == nil ? origin.row : nil
        }
        for row in top..<(top + terminal.rows) where row != active {
            guard terminal.semanticRowKind(at: row) != nil, let line = terminal.bufferLine(atRow: row),
                  line.translateToString(trimRight: true).isEmpty else { continue }
            erased[ObjectIdentifier(line)] = ErasedLine(line: line, marks: Self.markSignature(terminal, row: row))
        }
        if erased.count > Self.maxErased { erased.removeAll() }
    }

    private static func markSignature(_ terminal: Terminal, row: Int) -> [String] {
        terminal.semanticPromptMarks(at: row).map { "\($0.position.col):\($0.kind)" }
    }

    /// `semanticRowKind`, but old prompt rows that were erased do not count.
    func rowKind(_ terminal: Terminal, at row: Int) -> SemanticPromptKind? {
        guard let kind = terminal.semanticRowKind(at: row) else { return nil }
        guard let line = terminal.bufferLine(atRow: row),
              let entry = erased[ObjectIdentifier(line)] else { return kind }
        if entry.marks == Self.markSignature(terminal, row: row) { return nil }
        erased[ObjectIdentifier(line)] = nil
        return kind
    }

    private func update(_ terminal: Terminal, _ change: (inout CommandRecord) -> Void) {
        guard let origin = terminal.activeSemanticPromptOrigin,
              let line = terminal.bufferLine(atRow: origin.row) else { return }
        let key = ObjectIdentifier(line)
        var record = records[key]
        if record == nil {
            record = CommandRecord(line: line)
            order.removeAll { $0 == key }
            order.append(key)
            if order.count > Self.maxRecords { records[order.removeFirst()] = nil }
        }
        change(&record!)
        records[key] = record
    }

    /// Coalesce into the next runloop turn before computing: one batch of `%output` may hold dozens of chunks.
    func scheduleRecompute(_ terminal: @escaping @MainActor () -> Terminal?) {
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recomputeScheduled = false
                if let terminal = terminal() { self.recompute(terminal) }
            }
        }
    }

    func recompute(_ terminal: Terminal) {
        if seenSemantic { PromptPattern.learn(from: terminal) }
        // 133 was never seen but the prompt's look was learned: restored history can also recognize commands (`PromptInference.swift`).
        let active = (seenSemantic || PromptPattern.shared != nil) && !terminal.isCurrentBufferAlternate
        let next = active ? layout(in: terminal) : Layout()
        // @Observable notifies even when assigned an equal value: if unchanged, do not make the view redraw.
        if next.marks != visible { visible = next.marks }
        if next.bands != bands { bands = next.bands }
        if next.sticky != sticky { sticky = next.sticky }
    }

    private func record(for line: BufferLine?) -> CommandRecord? {
        guard let line else { return nil }
        return records[ObjectIdentifier(line)]
    }

    struct Layout: Equatable {
        var marks: [GutterMark] = []
        var bands: [CommandBand] = []
        var sticky: StickyCommand?
    }

    /// Status strip, command bands, pinned row: one scan of the visible area.
    private func layout(in terminal: Terminal) -> Layout {
        let top = terminal.getTopVisibleRow()
        let rows = terminal.rows
        // Which command the first visible row belongs to: search upward for the nearest prompt row.
        var owner: CommandRecord?
        var ownerRow: Int?
        var row = top - 1
        var steps = 0
        while row >= 0, steps < Self.ownerSearchLimit {
            if rowKind(terminal, at: row) == .initial {
                owner = record(for: terminal.bufferLine(atRow: row))
                ownerRow = row
                break
            }
            row -= 1; steps += 1
        }
        var layout = Layout()
        layout.marks = marks(in: terminal, top: top, rows: rows, owner: owner)
        // Command bands: the prompt row (including wrapped rows and the following rows of a multi-line prompt) join into one band.
        // A prompt being edited (Enter not yet pressed) gets no band: it is where input happens, and a background color with a top edge line would make it look like a history entry
        // (owner feedback, 2026-10-16). It counts as a command only after Enter (`C`).
        let editingRow = terminal.activeSemanticPromptOrigin
            .flatMap { record(for: terminal.bufferLine(atRow: $0.row))?.startedAt == nil ? $0.row : nil }
        var bandOwner = owner
        var bandStart: Int?
        var bandEditing = false
        func closeBand(at end: Int) {
            guard let start = bandStart else { return }
            let failed = bandOwner.map { Self.kind(of: $0) == .failure } ?? false
            if !bandEditing { layout.bands.append(CommandBand(row: start, span: end - start, failed: failed)) }
            bandStart = nil
        }
        let kinds = PromptPattern.rowKinds(in: terminal, top: top, rows: rows, pattern: PromptPattern.shared,
                                           kind: { self.rowKind(terminal, at: $0) })
        for index in 0..<rows {
            let absolute = top + index
            guard let kind = kinds[index] else { closeBand(at: index); continue }
            if kind == .initial {
                closeBand(at: index)
                bandOwner = record(for: terminal.bufferLine(atRow: absolute))
                bandEditing = absolute == editingRow
            }
            if bandStart == nil { bandStart = index }
        }
        closeBand(at: rows)
        // Pinned row: the first row is output and its prompt row is above, out of sight (spec §4.1).
        if let ownerRow, rowKind(terminal, at: top) == nil {
            layout.sticky = Self.sticky(in: terminal, promptRow: ownerRow, record: owner)
        }
        return layout
    }

    /// The pinned row's content: the command assembled from the `input` cells; with no `B` (no `input` cells) fall back to the whole prompt row.
    static func sticky(in terminal: Terminal, promptRow: Int, record: CommandRecord?) -> StickyCommand? {
        var text = ""
        var sawInput = false
        var absolute = promptRow
        // Prompt group: the first row plus the following continuation rows, looking at 20 rows at most.
        while absolute < promptRow + 20, let line = terminal.bufferLine(atRow: absolute) {
            if absolute > promptRow, terminal.semanticRowKind(at: absolute) != .continuation { break }
            if let start = (0..<terminal.cols).first(where: {
                terminal.semanticContent(at: Position(col: $0, row: absolute)) == .input
            }) {
                // Soft-wrapped rows are joined directly; a space is inserted between hard line breaks (multi-line command).
                if sawInput, !line.isWrapped { text += " " }
                text += line.translateToString(trimRight: true, startCol: start)
                sawInput = true
            }
            absolute += 1
        }
        if !sawInput {
            text = terminal.bufferLine(atRow: promptRow)?.translateToString(trimRight: true) ?? ""
        }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return StickyCommand(text: text, kind: record.flatMap(kind(of:)),
                             detail: record.map(tooltip) ?? "")
    }

    private func marks(in terminal: Terminal, top: Int, rows: Int, owner: CommandRecord?) -> [GutterMark] {
        var owner = owner
        var result: [GutterMark] = []
        var barStart: Int?
        var barRecord: CommandRecord?
        func closeBar(at end: Int) {
            guard let start = barStart, let record = barRecord else { return }
            result.append(GutterMark(kind: .failure, row: start, span: end - start, tooltip: Self.tooltip(record)))
            barStart = nil; barRecord = nil
        }
        for index in 0..<rows {
            let absolute = top + index
            if rowKind(terminal, at: absolute) == .initial {
                closeBar(at: index)
                owner = record(for: terminal.bufferLine(atRow: absolute))
                if let owner {
                    switch Self.kind(of: owner) {
                    case .failure: barStart = index; barRecord = owner
                    case let kind?: result.append(GutterMark(kind: kind, row: index, span: 1,
                                                             tooltip: Self.tooltip(owner)))
                    case nil: break
                    }
                }
            } else if index == 0, let owner, Self.kind(of: owner) == .failure {
                // A failed command's output continues from above.
                barStart = 0; barRecord = owner
            }
        }
        closeBar(at: rows)
        return result
    }

    static func kind(of record: CommandRecord) -> GutterMark.Kind? {
        if let code = record.exitCode, record.endedAt != nil {
            return code == 0 || userInterruptCodes.contains(code) ? .success : .failure
        }
        if record.endedAt != nil { return .success }      // `D` carried no exit code
        if record.startedAt != nil { return .running }
        return nil
    }

    static func tooltip(_ record: CommandRecord) -> String {
        var parts: [String] = []
        switch kind(of: record) {
        case .running: parts.append(L10n.tr("Running", comment: "Command status"))
        case .failure, .success:
            if let code = record.exitCode {
                parts.append(userInterruptCodes.contains(code) ? L10n.tr("Interrupted (exit code \(code))", comment: "Command status")
                                                               : L10n.tr("Exit code \(code)", comment: "Command status"))
            } else {
                parts.append(L10n.tr("Finished", comment: "Command status"))
            }
        case nil: break
        }
        if let start = record.startedAt, let end = record.endedAt {
            parts.append(L10n.tr("Took \(duration(end.timeIntervalSince(start)))", comment: "Command duration"))
        }
        return parts.joined(separator: " · ")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
        if seconds < 60 { return String(format: "%.1f s", seconds) }
        let total = Int(seconds.rounded())
        return total < 3600 ? L10n.tr("\(total / 60) min \(total % 60) s", comment: "Duration")
            : L10n.tr("\(total / 3600) h \(total % 3600 / 60) min", comment: "Duration")
    }
}
