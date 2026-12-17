import Observation
import SwiftUI

/// State of the "Shell Integration" page in Settings (`SettingsView`). A new one is created each time Settings opens; state is read from disk on the spot, not cached.
@MainActor
@Observable
public final class ShellIntegrationModel: Identifiable {
    public let id = UUID()
    @ObservationIgnored let installer: ShellIntegrationInstaller
    /// The criterion for "is it in effect": any pane with a non-empty `@imux_exit` means at least one shell is already running the hook.
    @ObservationIgnored private let hookSeen: @MainActor () -> Bool
    /// The default is the login shell; when it cannot be detected (fish etc.) it stays at zsh, and the user can switch.
    public var shell: ShellIntegrationShell { didSet { refresh() } }
    public let detectedShell: ShellIntegrationShell?
    public private(set) var status: ShellIntegrationInstaller.Status = .notInstalled
    /// The files to which install appends two lines (path for display, such as `~/.zshrc`). For bash it is one or two depending on the login files.
    public private(set) var targets: [String] = []
    /// Files with a reference the user wrote themselves: nothing further is appended, and uninstall does not remove it.
    public private(set) var foreignReferences: [String] = []
    public private(set) var hasOurLines = false
    public private(set) var isActiveInSomePane = false
    /// A one-line message for just installed / just uninstalled, or the reason a file write failed.
    public private(set) var message: String?
    public private(set) var failed = false

    public init(installer: ShellIntegrationInstaller, detectedShell: ShellIntegrationShell?,
                hookSeen: @escaping @MainActor () -> Bool) {
        self.installer = installer
        self.detectedShell = detectedShell
        self.hookSeen = hookSeen
        self.shell = detectedShell ?? .zsh
        refresh()
    }

    public func refresh() {
        status = installer.status(shell)
        targets = installer.installTargets(shell).map(installer.displayPath)
        foreignReferences = installer.foreignReferences(shell).map(installer.displayPath)
        hasOurLines = !installer.ourLines(shell).isEmpty
        isActiveInSomePane = hookSeen()
    }

    // Wording (decided 2026-10-16): the object is always called the "hook", and the actions are "Connect / Update Hook / Repair Hook / Remove Hook".
    // Bare "Install / Update / Uninstall" are not used: the app will have its own upgrade later, and "updatable" or "reinstall" would leave people unsure
    // whether it means iMux itself or the shell configuration.

    public func install() {
        let rc = targets.first ?? ""
        let shellName = shell.rawValue
        let success = status == .notInstalled
            ? L10n.tr("Enabled for \(shellName). New panes pick it up automatically; open shells after running source \(rc).",
                      comment: "Shell integration result")
            : L10n.tr("Hook updated. New panes pick it up automatically; open shells after running source \(rc).",
                      comment: "Shell integration result")
        run(success: success) {
            try installer.install(shell)
        }
    }

    public func uninstall() {
        let files = Self.list(foreignReferences)
        let note = foreignReferences.isEmpty
            ? L10n.tr("Hook removed. Open shells stop reporting once their panes are reopened.",
                      comment: "Shell integration result")
            : L10n.tr("Hook removed. Custom references in \(files) were left unchanged.", comment: "Shell integration result")
        run(success: note) { try installer.uninstall(shell) }
    }

    private func run(success: String, _ body: () throws -> Void) {
        do {
            try body()
            message = success
            failed = false
        } catch {
            let reason = error.localizedDescription
            message = L10n.tr("Could not write: \(reason)", comment: "Shell integration error")
            failed = true
        }
        refresh()
    }

    public var statusText: String {
        switch status {
        case .notInstalled: return L10n.tr("Not enabled", comment: "Shell hook status")
        case .installed(outdated: false): return L10n.tr("Enabled", comment: "Shell hook status")
        case .installed(outdated: true): return L10n.tr("Update available", comment: "Shell hook status")
        case .partial: return L10n.tr("Incomplete", comment: "Shell hook status")
        }
    }

    /// The explanation on the left of the status row.
    public var statusDetail: String {
        let rc = targets.isEmpty ? "rc" : Self.list(targets)
        switch status {
        case .notInstalled:
            return L10n.tr("Neither the hook file nor a reference in \(rc) exists.", comment: "Shell hook status detail")
        case .installed(outdated: false):
            return L10n.tr("The hook file is in place and referenced from \(rc).", comment: "Shell hook status detail")
        case .installed(outdated: true):
            return L10n.tr("The hook file is from an older iMux. Updating replaces only that file.",
                           comment: "Shell hook status detail")
        case .partial:
            return L10n.tr("The hook file or its reference in \(rc) is incomplete.", comment: "Shell hook status detail")
        }
    }

    /// Main button: says clearly what this click does to the hook. When it is already the current version there is nothing to do; returns nil and no button is shown.
    public var primaryActionTitle: String? {
        switch status {
        case .notInstalled:
            let shellName = shell.rawValue
            return L10n.tr("Enable for \(shellName)", comment: "Shell integration button")
        case .installed(outdated: true): return L10n.tr("Update Hook", comment: "Shell integration button")
        case .partial: return L10n.tr("Repair Hook", comment: "Shell integration button")
        case .installed(outdated: false): return nil
        }
    }

    public var isInstalled: Bool {
        if case .installed = status { return true }
        return false
    }

    /// File name list: Chinese uses the enumeration comma, English uses a comma.
    static func list(_ items: [String]) -> String {
        items.joined(separator: L10n.tr(", ", comment: "Separator between file names in a list"))
    }

    /// Uninstall is available only when there is something to delete: our rc lines, or the hook file.
    public var canUninstall: Bool { hasOurLines || status != .notInstalled }
}

/// The "Shell Integration" page in Settings: explanation, status, the files to be changed, connect / update / remove hook.
struct ShellIntegrationPage: View {
    @Bindable var model: ShellIntegrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(L10n.tr("Reports the exit code of every command, for the command status bar and failure marks in the sidebar.", comment: "Shell integration page intro"))
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .foregroundStyle(IMuxColor.fg2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            statusSection
            filesSection
        }
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSection(L10n.tr("Status", comment: "Settings section")) {
                SettingsRow("Shell", detail: model.detectedShell.map { shell in
                                    let name = shell.rawValue
                                    return L10n.tr("Defaults to the login shell (\(name)).", comment: "Shell integration row")
                                } ?? L10n.tr("Login shell not recognized. Only zsh and bash are supported.",
                                             comment: "Shell integration row")) {
                    Picker("Shell", selection: $model.shell) {
                        ForEach(ShellIntegrationShell.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                    .imuxHandCursor()
                }
                SettingsRow(L10n.tr("Hook", comment: "Settings row"), detail: model.statusDetail) {
                    SettingsStatusBadge(text: model.statusText, tone: installTone)
                }
                SettingsRow(L10n.tr("Active", comment: "Settings row"), detail: model.isActiveInSomePane
                                ? L10n.tr("A pane is reporting exit codes.", comment: "Shell integration row")
                                : L10n.tr("Takes effect in new panes, or after running source rc in an open shell.",
                                          comment: "Shell integration row"),
                            showsSeparator: false) {
                    SettingsStatusBadge(text: model.isActiveInSomePane ? L10n.tr("Detected", comment: "Shell hook badge")
                                                                    : L10n.tr("Not detected", comment: "Shell hook badge"),
                                        tone: model.isActiveInSomePane ? .good : .neutral)
                }
            }
            // The receipt and button are outside the card: the card holds only "label - status" rows (the grouping convention of System Settings).
            notes
            HStack(spacing: 8) {
                Spacer()
                // System button rather than `imuxButton`: that set is the compact 11pt style used in the ports panel / banners, and in the settings page it is
                // too small (visual check by rendering, 2026-10-16). Remove is "the first step of a dangerous operation", only red text, no solid fill.
                Button(L10n.tr("Remove Hook", comment: "Shell integration button"), role: .destructive) { model.uninstall() }
                    .buttonStyle(.bordered)
                    .disabled(!model.canUninstall)
                    .imuxHandCursor(model.canUninstall)
                if let title = model.primaryActionTitle {
                    Button(title) { model.install() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .imuxHandCursor()
                }
            }
            .controlSize(.large)
        }
    }

    @ViewBuilder
    private var notes: some View {
        if let message = model.message {
            note(message, icon: model.failed ? IMuxIcon.warning : IMuxIcon.check,
                 tint: model.failed ? IMuxColor.danger : IMuxColor.running)
        }
        if !model.foreignReferences.isEmpty {
            let files = ShellIntegrationModel.list(model.foreignReferences)
            note(L10n.tr("Custom references already exist in \(files). iMux neither adds nor removes them.",
                         comment: "Shell integration warning"),
                 icon: IMuxIcon.warning, tint: IMuxColor.warn)
        }
    }

    private var filesSection: some View {
        SettingsSection(L10n.tr("Files", comment: "Settings section"),
                        footer: L10n.tr("Files change only when you click a button. Removing the hook deletes only these two lines and the hook file.",
                                        comment: "Shell integration files footer")) {
            SettingsRow("~/" + model.shell.hookRelativePath,
                        detail: L10n.tr("The hook itself. Overwritten on update, deleted on removal.",
                                        comment: "Shell integration file row"),
                        monospacedTitle: true)
            ForEach(model.targets, id: \.self) { target in
                SettingsRow(target, detail: L10n.tr("These two lines are appended at the end; the file is backed up as .imux-backup first.",
                                                   comment: "Shell integration file row"),
                            monospacedTitle: true, showsSeparator: false)
            }
            Text(ShellIntegrationShell.marker + "\n" + model.shell.sourceLine)
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg)
                .textSelection(.enabled)
                .lineSpacing(3)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.sel))
                .padding(.bottom, 12)
        }
    }

    private var installTone: SettingsStatusBadge.Tone {
        switch model.status {
        case .installed(outdated: false): .good
        case .installed(outdated: true), .partial: .warn
        case .notInstalled: .neutral
        }
    }

    private func note(_ text: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
            Text(text)
                .foregroundStyle(IMuxColor.fg)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(IMuxMetric.ui(IMuxMetric.fontBody))
        .padding(.vertical, 6)
    }
}

/// The settings entry at the bottom of the left column, after the Claude desktop app: one row button, which pops a native menu **upward** when opened.
/// SwiftUI `Menu` is not used: on macOS it always expands downward, and at the window's bottom edge it covers the button itself (screenshot, 2026-10-16);
/// nor is a popover: it has an arrow tip (the owner asked to remove it, 2026-10-16).
struct SidebarSettingsMenu: View {
    /// There is an iMux new version waiting for the user (found by the background check): the row end shows "New version", and clicking it opens "About iMux" directly.
    var updateAvailable = false
    let onOpen: (SettingsPage?) -> Void
    @State private var hovering = false
    @State private var frameInWindow: CGRect = .zero

    /// Opening gives a native menu popping upward (owner decision, 2026-10-16): it used to be a SwiftUI popover with an arrow tip at the bottom,
    /// and its first item "Settings…" opened the same page as "General" (the settings page defaults to "General"), so the duplicate was removed: only one item "Settings" remains (opens the "General" page), with ⌘, shown on it.
    var body: some View {
        Button { BlockMenuItem.popUp(items, above: frameInWindow) } label: {
            HStack(spacing: 8) {
                Image(systemName: IMuxIcon.gear).font(.system(size: 13))
                Text(L10n.tr("Settings", comment: "Sidebar settings button")).font(IMuxMetric.ui(IMuxMetric.fontRow))
                Spacer(minLength: 0)
            }
            .foregroundStyle(hovering ? IMuxColor.fg : IMuxColor.fg2)
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? IMuxColor.tabHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .imuxHandCursor()
        .background(GeometryReader { geometry in
            Color.clear.onChange(of: geometry.frame(in: .global), initial: true) { _, frame in
                frameInWindow = frame
            }
        })
        .overlay(alignment: .trailing) {
            if updateAvailable {
                Button { onOpen(.about) } label: {
                    Text(L10n.tr("New Version", comment: "Sidebar badge: an iMux update is waiting"))
                        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .frame(height: 20)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .imuxHandCursor()
                .padding(.trailing, 6)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .overlay(alignment: .top) { IMuxSeparator(.horizontal) }
        .accessibilityLabel(L10n.tr("Settings", comment: "Sidebar settings button"))
    }

    private var items: [BlockMenuItem] {
        SettingsPage.allCases.enumerated().map { index, page in
            // ⌘, opens the first page (the default page "General"); this menu item is called "Settings" (owner decision, 2026-10-16), with the shortcut shown on it.
            BlockMenuItem(title: index == 0 ? L10n.tr("Settings", comment: "Sidebar settings button") : page.title, key: index == 0 ? "," : "", modifiers: index == 0 ? .command : [],
                          icon: page.icon) { onOpen(page) }
        }
    }
}
