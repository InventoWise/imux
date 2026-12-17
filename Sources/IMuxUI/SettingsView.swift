import Observation
import SwiftUI

// The settings page (entry: the "Settings" popup menu at the bottom of the left column, the application menu's "Settings… ⌘,").
//
// Layout after the settings of the Claude desktop app: the left column is grouped navigation (a search field on top), the right column is the current page; closing is the × at the top
// right. Built as an in-window overlay rather than a `.sheet`: the corner radius of a macOS 26 sheet is decided by the system (measured about 20pt), which is not the same set as iMux's
// other floating layers (10-12pt); the overlay's corner radius, close button and scrim are all decided by us.

/// Groups and pages of settings. A future setting adds a case here, not a new window.
public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    case general
    case shellIntegration
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: L10n.tr("General", comment: "Settings page")
        case .shellIntegration: L10n.tr("Shell Integration", comment: "Settings page")
        case .about: L10n.tr("About iMux", comment: "Settings page")
        }
    }

    var icon: String {
        switch self {
        case .general: IMuxIcon.general
        case .shellIntegration: IMuxIcon.shellIntegration
        case .about: IMuxIcon.about
        }
    }

    /// Group title of the left column.
    var group: String {
        switch self {
        case .shellIntegration: L10n.tr("Terminal", comment: "Settings sidebar group")
        case .general, .about: "iMux"
        }
    }

    /// Words recognized in search besides the title: the translation in the current language plus the English original, so both languages are searchable.
    var keywords: [String] {
        let comment: StaticString = "Settings search keywords, comma separated; keep the commas"
        let (translated, source): (String, String) = switch self {
        case .general:
            (L10n.tr("appearance, theme, dark, light, system, language, input method, keyboard, english, terminal, error, highlight", comment: comment),
             "appearance, theme, dark, light, system, language, input method, keyboard, english, terminal, error, highlight")
        case .shellIntegration:
            (L10n.tr("shell, zsh, bash, hook, osc 133, exit code, status bar, failed, zshrc, bashrc", comment: comment),
             "shell, zsh, bash, hook, osc 133, exit code, status bar, failed, zshrc, bashrc")
        case .about:
            (L10n.tr("version, tmux, socket, update, upgrade, new version", comment: comment),
             "version, tmux, socket, update, upgrade, new version")
        }
        return Set([translated, source].flatMap { $0.split(separator: ",") })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }
}

/// Facts shown on the "About" page, taken once when Settings opens.
public struct SettingsAboutInfo: Equatable, Sendable {
    public var appVersion: String
    public var tmuxPath: String?
    public var tmuxVersion: String?
    public var socketName: String
}

@MainActor
@Observable
public final class SettingsModel: Identifiable {
    public let id = UUID()
    public var page: SettingsPage
    public var query = ""
    public let shellIntegration: ShellIntegrationModel
    public let updates: AppUpdates
    public let about: SettingsAboutInfo
    /// New tmux version and upgrade; nil = not offered (tests).
    let tmuxUpgrade: TmuxUpgrade?
    /// "General -> Appearance". Changes go through `onAppearanceChange` to the coordinator (which makes them take effect and persists them).
    public var appearance: AppAppearance {
        didSet { if appearance != oldValue { onAppearanceChange(appearance) } }
    }
    @ObservationIgnored private let onAppearanceChange: (AppAppearance) -> Void
    /// "General -> Language". Changes go through `onLanguageChange` to the coordinator to persist; they take effect after a restart.
    public var language: AppLanguage {
        didSet { if language != oldValue { onLanguageChange(language) } }
    }
    let launchLanguage: AppLanguage
    let systemLanguage: AppLanguage
    /// "General -> Input Method": switch to English when keyboard focus enters the terminal. Changes go through a callback to the coordinator (take effect and persist).
    public var switchesToEnglishInput: Bool {
        didSet { if switchesToEnglishInput != oldValue { onSwitchesToEnglishInputChange(switchesToEnglishInput) } }
    }
    @ObservationIgnored private let onSwitchesToEnglishInputChange: (Bool) -> Void
    /// "General -> Terminal": add a light-red background to error lines. Changes go through a callback to the coordinator (take effect and persist).
    public var highlightsErrorLines: Bool {
        didSet { if highlightsErrorLines != oldValue { onHighlightsErrorLinesChange(highlightsErrorLines) } }
    }
    @ObservationIgnored private let onHighlightsErrorLinesChange: (Bool) -> Void
    @ObservationIgnored private let onLanguageChange: (AppLanguage) -> Void
    /// nil = "Restart Now" is not offered (tests, isolated socket).
    let onRelaunch: (() -> Void)?

    /// The chosen language resolves to something different from what is actually in use this run: a restart is needed to take effect.
    var languageNeedsRestart: Bool { language.resolved(system: systemLanguage) != launchLanguage }

    public init(page: SettingsPage, shellIntegration: ShellIntegrationModel, updates: AppUpdates = .disabled(),
                appearance: AppAppearance = .system, onAppearanceChange: @escaping (AppAppearance) -> Void = { _ in },
                language: AppLanguage = .system, launchLanguage: AppLanguage = .english,
                systemLanguage: AppLanguage = .english,
                onLanguageChange: @escaping (AppLanguage) -> Void = { _ in },
                switchesToEnglishInput: Bool = true, onSwitchesToEnglishInputChange: @escaping (Bool) -> Void = { _ in },
                highlightsErrorLines: Bool = false, onHighlightsErrorLinesChange: @escaping (Bool) -> Void = { _ in },
                onRelaunch: (() -> Void)? = nil,
                about: SettingsAboutInfo, tmuxUpgrade: TmuxUpgrade? = nil) {
        self.tmuxUpgrade = tmuxUpgrade
        self.appearance = appearance
        self.onAppearanceChange = onAppearanceChange
        self.language = language
        self.launchLanguage = launchLanguage
        self.systemLanguage = systemLanguage
        self.onLanguageChange = onLanguageChange
        self.switchesToEnglishInput = switchesToEnglishInput
        self.onSwitchesToEnglishInputChange = onSwitchesToEnglishInputChange
        self.highlightsErrorLines = highlightsErrorLines
        self.onHighlightsErrorLinesChange = onHighlightsErrorLinesChange
        self.onRelaunch = onRelaunch
        self.page = page
        self.shellIntegration = shellIntegration
        self.updates = updates
        self.about = about
    }

    /// Left column: pages arranged by group and filtered by the search term. Group order = the order of first appearance in `SettingsPage.allCases`.
    var groups: [(title: String, pages: [SettingsPage])] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let pages = SettingsPage.allCases.filter { page in
            needle.isEmpty || page.title.lowercased().contains(needle)
                || page.keywords.contains { $0.contains(needle) }
        }
        var result: [(title: String, pages: [SettingsPage])] = []
        for page in pages {
            if let index = result.firstIndex(where: { $0.title == page.group }) {
                result[index].pages.append(page)
            } else {
                result.append((page.group, [page]))
            }
        }
        return result
    }
}

struct SettingsView: View {
    @Bindable var model: SettingsModel
    let onClose: () -> Void

    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let radius: CGFloat = 10

    var body: some View {
        ZStack {
            IMuxColor.dim
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
            HStack(spacing: 0) {
                navigation.frame(width: 212)
                IMuxSeparator(.vertical)
                content
            }
            .frame(width: 800, height: 560)
            .clipShape(RoundedRectangle(cornerRadius: Self.radius))
            .overlay(RoundedRectangle(cornerRadius: Self.radius).strokeBorder(IMuxColor.menuBorder, lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 30, y: 18)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
        }
        .onExitCommand(perform: onClose)
        // Grab the terminal's keyboard focus: characters typed while the overlay is open must not land in the shell behind it.
        .onAppear { searchFocused = true }
    }

    // MARK: Left column

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField
                .padding(.horizontal, 12)
                .padding(.top, 14)
                .padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.groups, id: \.title) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.title)
                                .font(IMuxMetric.ui(IMuxMetric.fontSmall, .medium))
                                .foregroundStyle(IMuxColor.fg3)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 2)
                            ForEach(group.pages) { page in
                                SettingsNavRow(page: page, selected: page == model.page) { model.page = page }
                            }
                        }
                    }
                    if model.groups.isEmpty {
                        Text(L10n.tr("No matching settings", comment: "Settings search, empty result"))
                            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                            .foregroundStyle(IMuxColor.fg3)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(IMuxColor.bgSide)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: IMuxIcon.search)
                .font(.system(size: 12))
                .foregroundStyle(IMuxColor.fg3)
                .accessibilityHidden(true)
            TextField("", text: $model.query, prompt: Text(L10n.tr("Search", comment: "Settings search field placeholder")).foregroundStyle(IMuxColor.fg3))
                .textFieldStyle(.plain)
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .focused($searchFocused)
                // Return jumps to the first matching page.
                .onSubmit { if let first = model.groups.first?.pages.first { model.page = first } }
                .accessibilityLabel(L10n.tr("Search settings", comment: "Accessibility"))
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.bgTerm))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(IMuxColor.sep, lineWidth: 1))
    }

    // MARK: Right column

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text(model.page.title)
                    .font(IMuxMetric.ui(18, .semibold))
                    .foregroundStyle(IMuxColor.fg)
                Spacer()
                IMuxIconButton(IMuxIcon.close, label: L10n.tr("Close Settings (Esc)", comment: "Settings close button"), size: 13, color: IMuxColor.fg2,
                               action: onClose)
            }
            .padding(.leading, 32)
            .padding(.trailing, 18)
            .padding(.top, 18)
            .padding(.bottom, 10)
            ScrollView {
                page
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(IMuxColor.bgTerm)
    }

    @ViewBuilder
    private var page: some View {
        switch model.page {
        case .general: SettingsGeneralPage(model: model)
        case .shellIntegration: ShellIntegrationPage(model: model.shellIntegration)
        case .about: SettingsAboutPage(info: model.about, updates: model.updates, tmuxUpgrade: model.tmuxUpgrade)
        }
    }
}

private struct SettingsNavRow: View {
    let page: SettingsPage
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: page.icon)
                    .font(.system(size: 13))
                    .frame(width: 16)
                    .foregroundStyle(selected ? IMuxColor.fg : IMuxColor.fg2)
                Text(page.title)
                    .font(IMuxMetric.ui(IMuxMetric.fontRow, selected ? .medium : .regular))
                    .foregroundStyle(IMuxColor.fg)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? IMuxColor.sel : hovering ? IMuxColor.tabHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .imuxHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Common building blocks of settings pages (after macOS System Settings: grouped cards -- the section title is outside the card, rows are inside the rounded card,
// label on the left, control on the right; supplementary explanation is a footnote line below the card, not wedged between rows)

struct SettingsSection<Content: View>: View {
    let title: String?
    let footer: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(IMuxMetric.ui(IMuxMetric.fontBody, .semibold))
                    .foregroundStyle(IMuxColor.fg2)
                    .padding(.leading, 2)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 8).fill(IMuxColor.field))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(IMuxColor.sep, lineWidth: 1))
            if let footer {
                Text(footer)
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }
}

struct SettingsRow<Accessory: View>: View {
    let title: String
    /// Secondary info after the title (such as the version number), on the same line, light colored, not taking the place of the button on the right.
    var titleSuffix: String?
    let detail: String?
    /// A small icon before the explanatory text (such as update status), on the same line as the explanation.
    var detailIcon: AnyView?
    /// A line started below the explanation (such as the socket of the tmux server), not taking the place of the button on the right.
    var detailFooter: AnyView?
    var monospacedTitle = false
    var showsSeparator = true
    @ViewBuilder let accessory: Accessory

    init(_ title: String, titleSuffix: String? = nil, detail: String? = nil, monospacedTitle: Bool = false,
         showsSeparator: Bool = true, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.titleSuffix = titleSuffix
        self.detail = detail
        self.monospacedTitle = monospacedTitle
        self.showsSeparator = showsSeparator
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(monospacedTitle ? IMuxMetric.mono(IMuxMetric.fontBody) : IMuxMetric.ui(IMuxMetric.fontRow))
                        .foregroundStyle(IMuxColor.fg)
                    if let titleSuffix {
                        Text(titleSuffix)
                            .font(IMuxMetric.ui(IMuxMetric.fontBody))
                            .foregroundStyle(IMuxColor.fg2)
                    }
                }
                .textSelection(.enabled)
                if let detail {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        if let detailIcon { detailIcon }
                        Text(detail)
                            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                            .foregroundStyle(IMuxColor.fg3)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let detailFooter { detailFooter }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { if showsSeparator { IMuxSeparator(.horizontal) } }
    }
}

extension SettingsRow where Accessory == EmptyView {
    init(_ title: String, titleSuffix: String? = nil, detail: String? = nil, monospacedTitle: Bool = false,
         showsSeparator: Bool = true) {
        self.init(title, titleSuffix: titleSuffix, detail: detail, monospacedTitle: monospacedTitle,
                  showsSeparator: showsSeparator) {
            EmptyView()
        }
    }
}

/// Small status badge: dot + text. Besides color it is also told apart by text (readable for color-blind users and in grayscale screenshots).
struct SettingsStatusBadge: View {
    enum Tone { case good, warn, neutral }
    let text: String
    let tone: Tone

    var body: some View {
        let color: Color = switch tone {
        case .good: IMuxColor.running
        case .warn: IMuxColor.warn
        case .neutral: IMuxColor.fg3
        }
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
                .font(IMuxMetric.ui(IMuxMetric.fontBody, .medium))
                .foregroundStyle(IMuxColor.fg)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Capsule().fill(IMuxColor.sel))
    }
}

// MARK: - General

struct SettingsGeneralPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsSection(L10n.tr("Appearance", comment: "Settings section")) {
                SettingsRow(L10n.tr("Theme", comment: "Settings row"), showsSeparator: false) {
                    Picker(L10n.tr("Theme", comment: "Settings row"), selection: $model.appearance) {
                        ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .imuxHandCursor()
                }
            }
            SettingsSection(L10n.tr("Language", comment: "Settings section")) {
                SettingsRow(L10n.tr("Display language", comment: "Settings row"),
                            detail: model.languageNeedsRestart
                                ? L10n.tr("Takes effect after iMux restarts. Sessions keep running in tmux.",
                                          comment: "Settings row detail, language changed")
                                : L10n.tr("Also available in System Settings › General › Language & Region › Applications.",
                                          comment: "Settings row detail"),
                            showsSeparator: false) {
                    HStack(spacing: 10) {
                        if model.languageNeedsRestart, let relaunch = model.onRelaunch {
                            Button(L10n.tr("Restart Now", comment: "Relaunch iMux to apply the language"), action: relaunch)
                                .buttonStyle(.bordered)
                                .imuxHandCursor()
                        }
                        Picker(L10n.tr("Display language", comment: "Settings row"), selection: $model.language) {
                            ForEach(AppLanguage.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .imuxHandCursor()
                    }
                }
            }
            SettingsSection(L10n.tr("Input Method", comment: "Settings section")) {
                SettingsRow(L10n.tr("Switch to English when entering the terminal", comment: "Settings row"),
                            detail: L10n.tr("Switches once to your English keyboard layout (such as ABC) when the keyboard moves into the terminal from elsewhere. You can still switch back to Chinese any time. Clicking between split panes doesn't switch.",
                                            comment: "Settings row detail, input method"),
                            showsSeparator: false) {
                    Toggle("", isOn: $model.switchesToEnglishInput).toggleStyle(.switch).labelsHidden()
                        .imuxHandCursor()
                }
            }
            SettingsSection(L10n.tr("Terminal", comment: "Settings section")) {
                SettingsRow(L10n.tr("Highlight error lines", comment: "Settings row"),
                            detail: L10n.tr("Adds a faint red background to lines that start with ERROR, FATAL, Error:, panic: or Traceback. Text colors stay as the program printed them. It can also mark error-looking lines in files you print.",
                                            comment: "Settings row detail, error line highlight"),
                            showsSeparator: false) {
                    Toggle("", isOn: $model.highlightsErrorLines).toggleStyle(.switch).labelsHidden()
                        .imuxHandCursor()
                }
            }
        }
    }
}

// MARK: - About

struct SettingsAboutPage: View {
    let info: SettingsAboutInfo
    /// iMux's own new-version check (in-app update). The copy carries the object "iMux", kept separate from "Update Hook" on the "Shell Integration" page.
    @Bindable var updates: AppUpdates
    let tmuxUpgrade: TmuxUpgrade?

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(L10n.tr("A tmux-based terminal for macOS. tmux is the source of truth for sessions.", comment: "About page"))
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .foregroundStyle(IMuxColor.fg2)
                .fixedSize(horizontal: false, vertical: true)
            SettingsSection(L10n.tr("Version", comment: "Settings section")) {
                // Right of the version number is "Check for Updates"; progress and result are on this line too; a build that does not check says why in the explanation.
                if updates.isEnabled {
                    AppUpdateRow(versionText: info.appVersion, updates: updates)
                } else {
                    SettingsRow("iMux", titleSuffix: info.appVersion, detail: updates.disabledReason)
                }
                TmuxVersionRows(info: info, upgrade: tmuxUpgrade)
            }
            if updates.isEnabled {
                SettingsSection(L10n.tr("Updates", comment: "Settings section")) {
                    SettingsRow(L10n.tr("Automatically check for updates", comment: "Settings row"),
                                detail: L10n.tr("Checks once a day.", comment: "Settings row detail")) {
                        Toggle("", isOn: $updates.automaticallyChecks).toggleStyle(.switch).labelsHidden()
                            .imuxHandCursor()
                    }
                    SettingsRow(L10n.tr("Download automatically and install on quit", comment: "Settings row"),
                                detail: L10n.tr("Sessions run in tmux, so quitting and relaunching does not interrupt them.",
                                                comment: "Settings row detail"),
                                showsSeparator: false) {
                        Toggle("", isOn: $updates.automaticallyDownloads).toggleStyle(.switch).labelsHidden()
                            .disabled(!updates.automaticallyChecks)
                            .imuxHandCursor(updates.automaticallyChecks)
                    }
                }
            }
        }
        .onAppear { updates.refresh() }
    }

    private func value(_ text: String, mono: Bool = false) -> some View {
        Text(text)
            .font(mono ? IMuxMetric.mono(IMuxMetric.fontBody) : IMuxMetric.ui(IMuxMetric.fontBody))
            .foregroundStyle(IMuxColor.fg2)
            .textSelection(.enabled)
    }
}
