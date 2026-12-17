import Foundation
import SwiftUI
import TmuxCore

/// The four chrome layers of a terminal block (design draft view 3): header / cwd bar 20pt / body / tmux status bar 19pt.
///
/// **No longer wrapped in a card** (rounded corners, border and outer margin all removed), after the right pane of the Claude desktop app: the main area is this one block,
/// running from the window top to the bottom. The header is the title bar of this column -- same height as the traffic-light row of the left column (`titleBarHeight`),
/// on the left the session name that can be renamed in place (`SessionTitleField`), on the right the zoomed state, the ⋮ menu and ×.
///
/// **One structural trade-off must be spelled out: a block = one window, not one pane.**
///
/// In the design draft's 2×2 grid, each block is **one window of a different session**. The main area of this implementation shows only
/// the current window of the selected session (spec 2026-10-15); showing several sessions on one screen uses tmux panes.
/// The block body is then split by tmux into several panes.
///
/// Doing it the other way round -- wrapping each pane in its own chrome -- **simply does not work geometrically**: a pane's rectangle is computed by tmux in
/// cells; we report the container size to tmux, tmux returns a set of cell rectangles, and we lay them out as `rectangle × cellSize`.
/// After adding 65pt of chrome around each pane, the height that can actually draw text in the pane view no longer equals
/// the `rect.rows` that tmux believes, and the two sides mismatch on the spot. To fix it the chrome would have to be folded into the reported cell count,
/// but the amount of chrome depends on the pane count, and the pane count depends on the reported cell count -- a cycle.
public struct TerminalBlockView<Content: View>: View {
    let sessionName: String
    let window: TmuxWindowInfo
    /// Non-nil = the title can be renamed with a click (session level, via `IMuxSession.renameSession`).
    var onRename: ((String) -> Void)?
    /// What is running in the foreground (same classification and icons as the sidebar row), drawn to the left of the title.
    var category: ProcessCategory?
    /// The focused pane. The cwd bar and the right side of the status bar show **its** path and command --
    /// the panes in one window can have different cwds, and using the window-level value would say the wrong thing.
    let focusedPane: TmuxPaneInfo?
    let isFocused: Bool
    /// The file browser is optional; when `nil` that entry does not appear at all: a button that does nothing when clicked is worse than no button.
    var onOpenFiles: (() -> Void)?
    /// File browser open: the icon on the left of the path bar turns into a list and is highlighted.
    var isFilesOpen = false
    /// The file browser panel (the parameter is the body height). Non-nil = open: floats over the body from the lower edge of the path bar downward,
    /// not entering layout, not changing the terminal size (spec 2026-10-16-imux-files-dropdown).
    var filesPanel: ((CGFloat) -> AnyView)?
    /// Click on the body outside the panel: only closes the panel, and this click does not fall through to the terminal.
    var onCloseFiles: (() -> Void)?
    /// The session's starting directory (`#{session_path}`), the reference for "Copy relative path".
    var sessionPath: String?
    @State private var cwdHovered = false
    /// The history dropdown to the left of "lines" in the title bar (spec 2026-10-24-imux-per-session-history-design §4). nil = does not appear.
    /// A "command history" clock button was once reserved on the right of the path bar, and it never had a data source; it was removed along with this.
    var history: SessionHistoryContext?
    /// The focused pane searched by the title bar search field (`TerminalSearch`); nil = does not appear (the pane is not built yet).
    var search: TerminalSearch?
    /// Non-nil = a pane in this block is zoomed: the block header shows "Zoomed", and clicking it restores.
    var onUnzoom: (() -> Void)?
    /// ×: kill this session, popping the same confirmation dialog as the left-column right-click "Kill Session" (Cancel is the default).
    /// It only ever means this one thing (owner decision, 2026-10-17): the old ⋮ had a single unclickable item "Zoom pane" when there was no split;
    /// split panes are closed only with ⌘W and there is no second × -- one button doing different things by state is where destructive operations are most easily mis-clicked.
    var onClose: (() -> Void)?
    /// "Move to the Group of the Current Folder": change the session's starting directory to the focused pane's current directory (the parameter).
    var onAdoptDirectory: ((String) -> Void)?
    /// Right side of the title bar (left of ⋮): total lines of the focused pane (scrollback + screen) and the total memory of this session
    /// (spec 2026-10-16-imux-memory-design §3.3). nil = not available yet, that item is not shown.
    var lineCount: Int?
    var memory: SessionMemory?
    /// The "Reclaim Memory" menu popped by clicking the memory (spec §3.6). nil = memory is only text, not clickable.
    var memoryMenu: (() -> [BlockMenuItem])?
    /// The banner under the title bar (port conflicts, commands lost on restart). Placed here rather than atop the whole column:
    /// the title bar must hug the window top, aligned with the traffic-light row of the left column.
    var banner: AnyView?
    @ViewBuilder let content: () -> Content

    // internal: the parameters contain the module-internal `ProcessCategory`; the block view is used only inside this module.
    init(sessionName: String, window: TmuxWindowInfo,
                focusedPane: TmuxPaneInfo?, isFocused: Bool,
                onRename: ((String) -> Void)? = nil,
                category: ProcessCategory? = nil,
                onOpenFiles: (() -> Void)? = nil,
                isFilesOpen: Bool = false,
                filesPanel: ((CGFloat) -> AnyView)? = nil,
                onCloseFiles: (() -> Void)? = nil,
                sessionPath: String? = nil,
                history: SessionHistoryContext? = nil,
                search: TerminalSearch? = nil,
                onUnzoom: (() -> Void)? = nil,
                onClose: (() -> Void)? = nil,
                onAdoptDirectory: ((String) -> Void)? = nil,
                lineCount: Int? = nil,
                memory: SessionMemory? = nil,
                memoryMenu: (() -> [BlockMenuItem])? = nil,
                banner: AnyView? = nil,
                @ViewBuilder content: @escaping () -> Content) {
        self.sessionName = sessionName
        self.window = window
        self.onRename = onRename
        self.category = category
        self.focusedPane = focusedPane
        self.isFocused = isFocused
        self.onOpenFiles = onOpenFiles
        self.isFilesOpen = isFilesOpen
        self.filesPanel = filesPanel
        self.onCloseFiles = onCloseFiles
        self.sessionPath = sessionPath
        self.history = history
        self.search = search
        self.onUnzoom = onUnzoom
        self.onClose = onClose
        self.onAdoptDirectory = onAdoptDirectory
        self.lineCount = lineCount
        self.memory = memory
        self.memoryMenu = memoryMenu
        self.banner = banner
        self.content = content
    }

    public var body: some View {
        VStack(spacing: 0) {
            // The title bar is on the upper layer: the hover "Rename" hint must be drawn over the cwd bar below.
            headerBar.zIndex(1)
            IMuxSeparator(.horizontal)
            banner
            cwdBar
            IMuxSeparator(.horizontal)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    if let filesPanel {
                        GeometryReader { geometry in
                            ZStack(alignment: .top) {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture { onCloseFiles?() }
                                filesPanel(geometry.size.height)
                                    .padding(.horizontal, 8)
                            }
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
        }
        .background(IMuxColor.bgBlock)
    }

    // MARK: - 1. Header

    private var headerBar: some View {
        HStack(spacing: 4) {
            // Icon and title align by baseline: with center alignment the text line box includes the descender, and the icon looks too high (user screenshot).
            HStack(alignment: .firstTextBaseline, spacing: 4) {
            // The category icon replaces the window name that used to follow the title (mostly the command name given by automatic-rename, such as `ssh`).
            if let category {
                Image(systemName: category.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(category.tint)
                    .frame(width: 18)
                    .help(focusedPane.map { "\(category.label) · \($0.currentCommand)" } ?? category.label)
                    .accessibilityLabel(category.label)
            }
            if let onRename {
                SessionTitleField(sessionID: window.sessionID, name: sessionName, onRename: onRename)
            } else {
                Text(sessionName)
                    .font(IMuxMetric.ui(14, .semibold))
                    .foregroundStyle(IMuxColor.fg)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
            }
            }
            // Local / remote: written only when remote -- local is the norm, and an always-shown `user@host` is noise.
            if let remoteTarget {
                HStack(spacing: 4) {
                    Image(systemName: IMuxIcon.remoteHost)
                        .font(.system(size: 10))
                    Text(remoteTarget)
                        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                        .lineLimit(1)
                }
                .foregroundStyle(IMuxColor.fg2)
                .help(L10n.tr("Remote: \(remoteTarget)", comment: "Block title bar"))
                .accessibilityLabel(L10n.tr("Remote \(remoteTarget)", comment: "Block title bar, accessibility"))
            }
            Spacer(minLength: 6)
            HStack(spacing: IMuxMetric.iconGap) {
                if let onUnzoom {
                    Button(action: onUnzoom) {
                        Text(L10n.tr("Zoomed", comment: "Block title bar badge"))
                            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                            .foregroundStyle(IMuxColor.accent)
                    }
                    .buttonStyle(.plain)
                    .imuxHandCursor()
                    .help(L10n.tr("Restore Pane (⇧⌘↩)", comment: "Block title bar"))
                }
                // The search field is leftmost (owner decision, 2026-10-26), a divider separates the history / line count after it.
                if let search {
                    TerminalSearchField(search: search)
                    if history != nil || lineCount != nil || memory != nil { divider }
                }
                // This session's command history: left of "lines" (owner decision, 2026-10-24).
                if let history {
                    SessionHistoryButton(context: history)
                    if lineCount != nil || memory != nil { divider }
                }
                // Open Folder is at the far right of the path bar (following the path it refers to).
                // Lines and memory (the owner asked to move them here from the path bar, 2026-10-16), a divider separates them from block actions.
                if lineCount != nil || memory != nil {
                    stats
                    if onClose != nil { divider }
                }
                if let onClose {
                    headerButton(IMuxIcon.close, label: L10n.tr("Kill Session…", comment: "Block title bar close button; asks first"),
                                 action: onClose)
                }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: IMuxMetric.titleBarHeight)
        .background(IMuxColor.bgSide)
    }

    /// Dividers between the groups on the right of the title bar: history | lines · memory | ×.
    private var divider: some View {
        Rectangle().fill(IMuxColor.sep).frame(width: 1, height: 14)
            .padding(.horizontal, 2)
            .accessibilityHidden(true)
    }

    private func headerButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        HeaderIconButton(icon: icon, label: label, action: action)
    }

    // MARK: - 2. cwd bar (path bar)

    /// The left "icon + path" as a whole is the toggle of the file browser: when open the icon becomes a list with an accent background;
    /// right-click is the path menu (`PathMenu`: copy path, move to the group of the current directory).
    /// The right side is the window tag. The ⋮ on the right used to be the same menu as right-click, and the owner asked to remove it; lines and memory were put here first,
    /// and later moved to the left of the title bar's ⋮ (2026-10-16).
    private var cwdBar: some View {
        HStack(spacing: 4) {
            let cwd = HStack(spacing: 6) {
                Image(systemName: isFilesOpen ? "list.bullet" : IMuxIcon.folder)
                    .font(.system(size: 11, weight: isFilesOpen ? .semibold : .regular))
                    .foregroundStyle(isFilesOpen ? IMuxColor.accent : IMuxColor.fg2)
                    .frame(width: 22, height: 20)
                    .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                        .fill(isFilesOpen ? IMuxColor.accentBg : (cwdHovered ? IMuxColor.sel : .clear)))
                Text(displayPath)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(cwdHovered ? IMuxColor.fg : (isFocused ? IMuxColor.fg2 : IMuxColor.fg3))
            }
            .contentShape(Rectangle())
            if let onOpenFiles {
                Button(action: onOpenFiles) { cwd }
                    .buttonStyle(.plain)
                    .imuxHandCursor()
                    .onHover { cwdHovered = $0 }
                    .animation(IMuxMetric.hover, value: cwdHovered)
                    .help(isFilesOpen ? L10n.tr("Close File Browser", comment: "Path bar") : L10n.tr("Open in File Browser", comment: "Path bar"))
                    .accessibilityLabel(isFilesOpen ? L10n.tr("Close File Browser", comment: "Path bar")
                                                    : L10n.tr("Open \(displayPath) in File Browser", comment: "Path bar, accessibility"))
                    .contextMenu { BlockMenuContent(items: pathMenuItems) }
            } else {
                cwd.accessibilityLabel(L10n.tr("Current folder \(displayPath)", comment: "Path bar, accessibility"))
                    .contextMenu { BlockMenuContent(items: pathMenuItems) }
            }
            if isOutsideHome {
                // The current directory is not in the session's starting directory: groups do not follow `cd` (`SessionHome`), so say so here.
                Text(L10n.tr("Outside start folder", comment: "Path bar badge: cwd is outside the session's start folder"))
                    .font(IMuxMetric.ui(IMuxMetric.fontMeta, .medium))
                    .foregroundStyle(IMuxColor.fg3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().strokeBorder(IMuxColor.sep, lineWidth: 1))
                    .fixedSize()
                    .help(L10n.tr("Outside this session’s starting folder (\(homeDisplay)).\nSidebar groups follow the starting folder, not cd. To switch groups, right-click the path and choose “Move to the Group of the Current Folder”.", comment: "Path bar tooltip when outside the starting folder"))
            }
            Spacer(minLength: 6)
            windowTag
        }
        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: IMuxMetric.blockCwdHeight)
        .background(isFocused ? IMuxColor.subOn : IMuxColor.subOff)
    }

    /// "1,846 lines · 158MB". The line count is always tertiary gray; memory is colored by level (normal gray, warning yellow, severe red, same as the sidebar badge),
    /// and is a button when there is a reclaim menu (spec 2026-10-16-imux-memory-design §3.6). Each carries its own hover description and they are not merged into one
    /// accessibility element: merged, the button could not be clicked.
    @ViewBuilder
    private var stats: some View {
        if lineCount != nil || memory != nil {
            HStack(spacing: 0) {
                if let lineCount {
                    Text(PaneLineCount.format(lineCount))
                        .foregroundStyle(IMuxColor.fg3)
                        .help(L10n.tr("Focused pane: \(PaneLineCount.format(lineCount)) (scrollback + screen)", comment: "Line count tooltip"))
                }
                if lineCount != nil, memory != nil {
                    Text(" · ").foregroundStyle(IMuxColor.fg3).accessibilityHidden(true)
                }
                if let memory {
                    if let memoryMenu {
                        MemoryMenuButton(memory: memory, items: memoryMenu)
                    } else {
                        Text(SessionMemory.format(memory.total))
                            .foregroundStyle(memory.level.tint ?? IMuxColor.fg3)
                            .help(L10n.tr("This session: \(memory.detail)", comment: "Memory tooltip"))
                    }
                }
            }
            .font(IMuxMetric.mono(IMuxMetric.fontSmall))
            .lineLimit(1)
            .fixedSize()
        }
    }

    private var pathMenuItems: [BlockMenuItem] {
        let path = focusedPane?.currentPath ?? NSHomeDirectory()
        let target = sessionPath.flatMap { SessionHome.adoptTarget(currentPath: focusedPane?.currentPath, home: $0) }
        return PathMenu.items(path: path, base: sessionPath,
                              adopt: target.flatMap { target in onAdoptDirectory.map { adopt in { adopt(target) } } })
    }

    private var isOutsideHome: Bool {
        guard let sessionPath, !sessionPath.isEmpty, let path = focusedPane?.currentPath else { return false }
        return !SessionHome.contains(path, home: sessionPath)
    }

    private var homeDisplay: String {
        (sessionPath ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    /// The `index:window-name · foreground command` on the right of the path bar. The ports panel's attribution chip uses the same
    /// notation (`session · index:window · pane`), so the user can match the two at a glance.
    ///
    /// A status bar imitating the tmux status line used to sit at the bottom of the block (window tag on the left, foreground command on the right); the owner first asked to
    /// move the window tag here, then the command too (2026-10-16), and the bottom bar was removed entirely:
    /// a single command name taking a whole row is not worth it, and hugging the terminal's lower edge it was once reported as a bug, mistaken for a leftover tmux status bar in the terminal.
    ///
    /// When the command name equals the window name (common with automatic-rename) it is not repeated. Names can be very long, so truncate by character count
    /// rather than limiting the frame width: `frame(maxWidth:)` would stretch even short names to the maximum width, leaving a big gap before the line count on the right.
    private var windowTag: some View {
        let name = window.name.count > 24 ? window.name.prefix(23) + "…" : window.name
        let showsCommand = !command.isEmpty && command != window.name
        return HStack(spacing: 0) {
            Text(verbatim: "\(window.index):\(name)")
            if showsCommand {
                Text(verbatim: " · \(command)").foregroundStyle(IMuxColor.fg3)
            }
        }
            .lineLimit(1)
            .foregroundStyle(isFocused ? IMuxColor.fg2 : IMuxColor.fg3)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem).fill(IMuxColor.sep))
            .fixedSize()
            .help("tmux window \(window.index):\(window.name)"
                  + (command.isEmpty ? "" : "\n" + L10n.tr("Foreground command \(command)", comment: "Window tag tooltip")))
            .accessibilityElement(children: .combine)
    }

    // MARK: - Derived

    private var command: String { focusedPane?.currentCommand ?? "" }

    private var displayPath: String {
        (focusedPane?.currentPath ?? "~")
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    /// The criterion for a remote block.
    ///
    /// **It used to be `command.hasPrefix("ssh ")`, which never holds** -- in a measured screenshot a
    /// block running ssh was drawn as local. Reason: `currentCommand` comes from
    /// `#{pane_current_command}`, which is the **command name** (`ssh` / `node` / `zsh`),
    /// not the full command line, so there is no space or argument after it.
    ///
    /// A consequence is that **the target host cannot be obtained**: the command name has no `user@host`. Switched to
    /// `pane_title` -- ssh sets the terminal title to the remote host name and tmux exposes it, and this is
    /// the only field in the existing snapshot that really carries that information. When it cannot be obtained show the two letters `ssh`,
    /// **never invent a host name**.
    private var remoteTarget: String? {
        guard command == "ssh" || command.hasPrefix("ssh ") else { return nil }
        let title = focusedPane?.title.trimmingCharacters(in: .whitespaces) ?? ""
        // **`pane_title` defaults to the local host name** -- tmux fills it in itself, ssh does not change it.
        // Measured: a block connected to ip-172-31-10-235 was labelled `mac.lan`, which is the local machine.
        // When equal to the local name treat it as "no remote info obtained" and show only `ssh`: **never invent a host name**,
        // a confidently wrong answer is much worse than "don't know".
        guard !title.isEmpty, !LocalHost.names.contains(title) else { return "ssh" }
        return title
    }

}

/// The local host name. **A separate non-generic type**: `TerminalBlockView` is generic, and Swift does not allow
/// a generic type to hold static stored properties, while these two values only need computing once per process.
enum LocalHost {
    /// The various spellings of the local host name, used to see through "`pane_title` is actually the local name".
    ///
    /// **Must use POSIX `gethostname()`, not `ProcessInfo.hostName` alone**: measured on this
    /// machine the former gives `mac.lan` (consistent with the `hostname` command and tmux's `#{host}`), the latter
    /// gives `tester-mac-mini.local`. Comparing only the latter, the `mac.lan` in `pane_title` slips
    /// through the criterion all the way and a remote block is labelled with the local name -- exactly what this criterion is meant to block.
    /// The short name (before the first dot) is included too, since the two sources are inconsistent about carrying the domain.
    static let names: Set<String> = {
        var full: [String] = [primary, ProcessInfo.processInfo.hostName]
        full.append(contentsOf: full.map { String($0.prefix { $0 != "." }) })
        return Set(full.filter { !$0.isEmpty })
    }()

    /// The name seen by the `hostname` command -- also the one the user sees in their own shell prompt.
    static let primary: String = {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else {
            return ProcessInfo.processInfo.hostName
        }
        return String(cString: buffer)
    }()
}

// MARK: - Title bar tool buttons

/// Icon buttons on the right of the title bar: on hover the icon darkens and a rounded background is laid under it (same colors as `IMuxIconButton`).
private struct HeaderIconButton: View {
    let icon: String
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HeaderButtonFace(icon: icon, hovering: hovering)
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct HeaderButtonFace: View {
    let icon: String
    let hovering: Bool

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 13))
            .foregroundStyle(hovering ? IMuxColor.fg : IMuxColor.fg2)
            .frame(width: 26, height: 24)
            .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                .fill(hovering ? IMuxColor.sel : .clear))
            .contentShape(Rectangle())
    }
}
