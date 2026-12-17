import AppKit

/// App appearance: follow system / light / dark. Chosen in Settings "General → Appearance" (it used to be a temporary debug button
/// at the top of the left column; moved into Settings at the owner's request, 2026-10-16). Stored in UserDefaults `AppAppearance`, persisted only when `main.swift` injects it.
/// It sets `NSApp.appearance`: SwiftUI's `colorScheme`, the dynamic `NSColor` tokens, and
/// the terminal palette (re-fed by `IMuxTerminalView.updateNSView`) all follow.
public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .system: L10n.tr("System", comment: "Appearance option: follow the system")
        case .light: L10n.tr("Light", comment: "Appearance option")
        case .dark: L10n.tr("Dark", comment: "Appearance option")
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    func apply() { NSApp?.appearance = nsAppearance }  // NSApp may not exist yet in a test process
}
