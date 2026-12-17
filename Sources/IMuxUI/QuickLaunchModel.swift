import AppKit
import CommandBook
import Foundation
import Observation

/// State of the ⇧⌘K overlay (spec §8.2), testable without opening a window: query, selection, footer.
/// The list is recomputed from the document each time, so new state the collector sees while the overlay is open (e.g. something just started) shows up directly.
@MainActor
@Observable
public final class QuickLaunchModel {
    /// Changing the query resets the selection to zero; writing the same value does nothing (@Observable notifies on an equal assignment, so compare before writing).
    public var query: String {
        get { storedQuery }
        set {
            guard newValue != storedQuery else { return }
            storedQuery = newValue
            selection = 0
        }
    }
    public private(set) var selection = 0
    private var storedQuery = ""
    @ObservationIgnored private let document: @MainActor () -> CommandBookDocument
    @ObservationIgnored private let home: String

    public init(document: @escaping @MainActor () -> CommandBookDocument, home: String = NSHomeDirectory()) {
        self.document = document
        self.home = home
    }

    public var sections: [CommandCatalog.Section] { CommandCatalog.sections(document(), query: query, home: home) }
    public var rows: [CommandCatalog.Row] { sections.flatMap(\.rows) }

    public var selectedRow: CommandCatalog.Row? {
        let rows = self.rows
        return rows.indices.contains(selection) ? rows[selection] : nil
    }

    public var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    /// The notebook is still empty. A different empty state from "no match", with a different next step (spec §8.2).
    public var isBookEmpty: Bool { document().entries.isEmpty }

    /// The footer states live what Return will do (spec §8.2).
    public var footer: String {
        "↩ \(selectedRow?.action.footerLabel ?? "—") · "
            + L10n.tr("⌘P Pin · Right-click for More", comment: "Quick launch footer hints")
    }

    /// Modular loop; wraps around at the end.
    public func move(_ delta: Int) {
        let count = rows.count
        guard count > 0 else { return }
        selection = ((selection + delta) % count + count) % count
    }

    public func select(_ id: UUID) {
        if let index = rows.firstIndex(where: { $0.id == id }), index != selection { selection = index }
    }

    /// ⌘P. With focus in the search field, ⌘ combos may not reach SwiftUI's `onKeyPress`, so while the overlay is open a local monitor
    /// intercepts it (same technique as `PaneShortcut`). The check looks only at these four modifier keys, for the reason see `PaneShortcut.meaningfulModifiers`
    /// (with Caps Lock on, `flags == .command` would miss).
    nonisolated static func isPinToggle(modifiers: NSEvent.ModifierFlags, characters: String?) -> Bool {
        modifiers.intersection([.command, .option, .control, .shift]) == .command
            && characters?.lowercased() == "p"
    }
}
