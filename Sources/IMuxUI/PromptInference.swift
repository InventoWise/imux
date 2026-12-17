import Foundation
import SwiftTerm

// History restored after switching window has no OSC 133 marks (capture-pane does not carry them), so command bands cannot be drawn and the whole screen cannot tell
// input from output (user feedback, 2026-10-16). Recognize prompt lines in the history by the look of the live prompt: a heuristic; a misrecognition only adds an extra band
// or drops one, and never touches clicks or input.

/// The look of a prompt: a leading segment (`tester@mac`) + a terminator (`%`); the middle (directory) varies per line.
struct PromptPattern: Equatable {
    /// The part of the prompt before its first space. Empty when the prompt is only a terminator.
    let head: String
    /// The last non-whitespace word of the prompt, such as `%` / `$` / `#` / `❯`.
    let tail: String

    /// Learned from the text of a live prompt (assembled from cells with `semanticContent == .prompt`, e.g. `tester@mac ~ % `).
    /// Too short or too generic ones are not learned: the terminator must be a symbol of 1-2 characters and the leading segment at least 3 characters, so ordinary output is not taken for a prompt.
    init?(promptText: String) {
        let words = promptText.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 2, let last = words.last, (1...2).contains(last.count),
              last.allSatisfy({ !$0.isLetter && !$0.isNumber }),
              let first = words.first, first.count >= 3 else { return nil }
        head = String(first)
        tail = String(last)
    }

    /// Whether a line of text is a prompt line of this look: starts with the leading segment + a space, and the terminator is followed by a space (a command present) or ends the line (empty Return).
    func matches(_ line: String) -> Bool {
        guard line.hasPrefix(head + " ") else { return false }
        let rest = line.dropFirst(head.count)
        return rest.contains(" \(tail) ") || rest.hasSuffix(" \(tail)")
    }

    /// The prompt text of the line carrying input in the current active prompt group. nil when there is no active prompt or no `B`.
    static func liveText(in terminal: Terminal) -> String? {
        guard let origin = terminal.activeSemanticPromptOrigin else { return nil }
        // Multi-line prompt: take the last line that has prompt cells (the terminator is on that line). Look at 5 lines at most.
        var text: String?
        for row in origin.row..<(origin.row + 5) {
            guard let line = terminal.bufferLine(atRow: row) else { break }
            if row > origin.row, terminal.semanticRowKind(at: row) == nil, !line.isWrapped { break }
            let cols = (0..<terminal.cols).filter {
                if case .prompt? = terminal.semanticContent(at: Position(col: $0, row: row)) { return true }
                return false
            }
            guard let first = cols.first, let last = cols.last else { continue }
            text = line.translateToString(trimRight: false, startCol: first, endCol: last + 1)
        }
        return text
    }
}

extension PromptPattern {
    /// The most recently learned look, shared by all panes (one user's prompts are usually the same): the episode created on a window switch
    /// can use it right after restore, without waiting for that pane to produce a live prompt first.
    @MainActor static var shared: PromptPattern?

    /// Learn once when there is a live prompt.
    @MainActor static func learn(from terminal: Terminal) {
        guard let text = liveText(in: terminal), let pattern = PromptPattern(promptText: text),
              pattern != shared else { return }
        shared = pattern
    }

    /// Prompt kind of each visible line: SwiftTerm's marks take priority; lines without marks are recognized by look, the recognized one is the first line,
    /// and the soft-wrapped lines right after it are continuation lines.
    /// `kind` defaults to SwiftTerm's marks; the version passed by the command band drops old prompt lines erased by a screen clear.
    static func rowKinds(in terminal: Terminal, top: Int, rows: Int, pattern: PromptPattern?,
                         kind rowKind: ((Int) -> SemanticPromptKind?)? = nil) -> [SemanticPromptKind?] {
        var kinds: [SemanticPromptKind?] = []
        var inferred = false
        for index in 0..<rows {
            let absolute = top + index
            if let kind = rowKind.map({ $0(absolute) }) ?? terminal.semanticRowKind(at: absolute) {
                kinds.append(kind); inferred = false; continue
            }
            guard let pattern, let line = terminal.bufferLine(atRow: absolute) else {
                kinds.append(nil); inferred = false; continue
            }
            if inferred, line.isWrapped {
                kinds.append(.continuation)
            } else if pattern.matches(line.translateToString(trimRight: true)) {
                kinds.append(.initial); inferred = true
            } else {
                kinds.append(nil); inferred = false
            }
        }
        return kinds
    }
}
