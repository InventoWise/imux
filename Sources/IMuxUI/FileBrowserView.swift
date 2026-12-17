import SwiftUI

/// The file browser: a panel that unfolds below the path bar and floats over the terminal content (spec 2026-10-16-imux-files-dropdown).
///
/// It does not enter the layout and does not change the terminal size: it used to be a 300pt column on the right of the main area, and each open and close made the terminal narrower and then wider again,
/// tmux resized along, and the foreground program received two SIGWINCHes and redrew the whole screen. The width follows the terminal block, and for the height see `panelHeight`.
public struct FileBrowserView: View {
    let model: FileBrowserModel
    /// The height from the path bar's lower edge to the block bottom; the panel computes its own height from it.
    let availableHeight: CGFloat
    /// The base for "Copy Relative Path" (the session's `#{session_path}`).
    var sessionPath: String?
    /// The focused pane's cwd: a command in the menu writes a relative path when it is under it (`FileCommands.argument`).
    var terminalCwd: String?
    let onClose: () -> Void
    /// Send a command into the focused pane to execute. Returns nil = sent (the caller will collapse the panel so the output can be seen);
    /// otherwise the reason it was not sent (no focused pane, the foreground is not an idle shell), shown at the bottom — a silent failure would make the
    /// user think the command had run.
    let onRun: (String) -> String?
    /// The directory where package.json lives → the "package.json" submenu (runs in the focused pane, `OverlayCoordinator.packageScriptsItem`).
    var packageScripts: (String) -> BlockMenuItem? = { _ in nil }

    @State private var hovered: String?
    @State private var selected: String?
    @State private var notice: String?
    @FocusState private var searchFocused: Bool
    /// The width taken by the list's persistent scroller (system "Show scroll bars: Always", or a mouse is connected): the right side of the column header yields the same amount,
    /// otherwise the fixed-width columns on the right of the rows get squeezed left and misalign with the header (user screenshot: MODIFIED sat right of the date; the persistent bar measured 17pt).
    /// **Measure it, do not compute it from system settings**: when the content is not long enough the ScrollView hides the scroller, and then it takes no width.
    @State private var listWidth: CGFloat = 0
    @State private var rowsWidth: CGFloat = 0
    private var scrollerInset: CGFloat { max(0, listWidth - rowsWidth) }

    /// The id of the parent-directory row; a real name can never be `..` (directory listing does not return it).
    private static let parentID = ".."
    /// The id of the current-directory row (`.`), likewise unable to collide with a real name.
    private static let currentID = "."

    public init(model: FileBrowserModel, availableHeight: CGFloat, sessionPath: String? = nil,
                terminalCwd: String? = nil,
                onClose: @escaping () -> Void,
                onRun: @escaping (String) -> String?) {
        self.model = model
        self.availableHeight = availableHeight
        self.sessionPath = sessionPath
        self.terminalCwd = terminalCwd
        self.onClose = onClose
        self.onRun = onRun
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            IMuxSeparator(.horizontal)
            columnHeader
            IMuxSeparator(.horizontal)
            list
            IMuxSeparator(.horizontal)
            footer
        }
        .frame(height: Self.panelHeight(entries: max(model.entries.count, 1) + 2, available: availableHeight))
        // Opaque background: `panel` is a 97%-opaque overlay color, and when laid over the terminal the text beneath still shows through (user screenshot).
        .background(panelShape.fill(IMuxColor.bgSide))
        .clipShape(panelShape)
        .overlay(panelShape.stroke(IMuxColor.menuBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    }

    /// Square corners on the top edge to meet the path bar, rounded on the bottom: it looks like the path bar "unfolded".
    private var panelShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(bottomLeadingRadius: IMuxMetric.radiusWindow,
                               bottomTrailingRadius: IMuxMetric.radiusWindow)
    }

    static let rowHeight: CGFloat = 24
    /// Header + column header + bottom + divider and the list's top and bottom padding.
    static let chromeHeight: CGFloat = IMuxMetric.panelHeaderHeight + 22 + 30 + 3 + 4

    /// Height rule (set by the owner): at least half of the usable height, at most two thirds, in between hugging the content.
    /// At least 1/3 below stays so the terminal remains visible.
    static func panelHeight(entries: Int, available: CGFloat) -> CGFloat {
        let content = chromeHeight + CGFloat(entries) * rowHeight
        return min(max(content, available / 2), available * 2 / 3)
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 10) {
                navButton(IMuxIcon.back, L10n.tr("Back", comment: "File browser"), model.canGoBack) { model.goBack() }
                navButton(IMuxIcon.forward, L10n.tr("Forward", comment: "File browser"), model.canGoForward) { model.goForward() }
                // Going up a level became a `..` row at the top of the list (same as `ls -a`), no longer a separate button.
            }
            // **Truncate from the left, keeping the trailing directory name**: nearly all the information of a path is at the end,
            // and cutting the tail cuts everything.
            Text(displayPath)
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg2)
                .lineLimit(1)
                .truncationMode(.head)
            cdButton
            Spacer(minLength: 0)
            searchField
            IMuxIconButton(IMuxIcon.close, label: L10n.tr("Close File Browser", comment: "Path bar"), size: 11, action: onClose)
        }
        .padding(.leading, 10).padding(.trailing, 8)
        .frame(height: IMuxMetric.panelHeaderHeight)
    }

    /// The "cd here" right after the path (owner decision, 2026-10-26): the same action as double-clicking the `.` row, with no need to find that row in the list first.
    /// Not shown when the terminal is already in this directory (same as the `.` row's "Terminal's current folder").
    @ViewBuilder
    private var cdButton: some View {
        if !FileCommands.isSameDirectory(model.path, terminalCwd) {
            let label = L10n.tr("cd to \(displayPath) in the terminal", comment: "File browser")
            Button {
                notice = onRun("cd " + FileCommands.argument(model.path, cwd: terminalCwd))
            } label: {
                Image(systemName: "arrow.right.to.line")
                    .font(.system(size: 11))
                    .foregroundStyle(IMuxColor.accent)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .imuxHandCursor()
            .help(label)
            .accessibilityLabel(label)
        }
    }

    /// The search field on the right of the title bar, left of the × (owner decision, 2026-10-26), styled like the port list's filter field.
    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: IMuxIcon.search)
                .font(.system(size: 10))
                .foregroundStyle(IMuxColor.fg3)
            TextField("", text: Bindable(model).query,
                      prompt: Text(L10n.tr("Search this folder", comment: "File browser search placeholder")).foregroundStyle(IMuxColor.fg3))
                .textFieldStyle(.plain)
                .foregroundStyle(IMuxColor.fg)
                .focused($searchFocused)
            if !model.query.isEmpty {
                IMuxIconButton("xmark.circle.fill", label: L10n.tr("Clear filter", comment: "Accessibility"), size: 10,
                               color: IMuxColor.fg3) { model.query = "" }
            }
        }
        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
        .padding(.horizontal, 7)
        .frame(width: 180, height: 20)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow).fill(IMuxColor.field))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
            .strokeBorder(searchFocused ? IMuxColor.accentBorder : IMuxColor.sep, lineWidth: 1))
        .help(L10n.tr("Filter this folder by name, hidden files included", comment: "File browser search"))
    }

    /// The hidden-files toggle at the bottom right (owner decision, 2026-10-26: the top right was given to the search field). Eye = hidden files currently shown, crossed-out eye = hidden;
    /// ⇧⌘. is the same key as Finder (the key is recognized in `ContentView.handlePaneShortcut`: when focus is in the terminal, SwiftUI shortcuts are not received).
    private var hiddenToggle: some View {
        Button { model.showsHidden.toggle() } label: {
            Image(systemName: model.showsHidden ? "eye" : "eye.slash")
                .font(.system(size: 12))
                .foregroundStyle(model.showsHidden ? IMuxColor.fg3 : IMuxColor.accent)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .help(model.showsHidden ? L10n.tr("Hide Hidden Files (⇧⌘.)", comment: "File browser")
                                : L10n.tr("Show Hidden Files (⇧⌘.)", comment: "File browser"))
        .accessibilityLabel(model.showsHidden ? L10n.tr("Hide Hidden Files", comment: "File browser")
                                              : L10n.tr("Show Hidden Files", comment: "File browser"))
    }

    private func navButton(_ symbol: String, _ label: String, _ enabled: Bool,
                           _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(IMuxColor.fg3)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .imuxHandCursor(enabled)
        .opacity(enabled ? 1 : 0.35)
        .help(label)
        .accessibilityLabel(label)
    }

    /// Column headers are clickable to sort (like Finder): the current sort column is darkened with a direction arrow, and clicking again reverses.
    ///
    /// **The whole cell is clickable**, not only the text: each cell stretches to fill the position of that column in the row (including half of the 8pt gap between two columns),
    /// the whole cell gets a fill on hover, and vertical divider lines are drawn between columns — at a glance you see these are clickable column headers.
    /// The width matches the rows exactly: row = 6 + 8 + icon 15 + 8 → name starts at 37; name, 8, modified 120, 8, size 70, right 14.
    private var columnHeader: some View {
        HStack(spacing: 0) {
            sortHeader("NAME", .name, insets: EdgeInsets(top: 0, leading: 37, bottom: 0, trailing: 4))
                .frame(maxWidth: .infinity)
            sortHeader("MODIFIED", .modified, insets: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                .frame(width: 4 + Self.modifiedWidth + 4)
            sortHeader("SIZE", .size, alignment: .trailing,
                       insets: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 14))
                .frame(width: 4 + Self.sizeWidth + 14)
        }
        .font(IMuxMetric.mono(IMuxMetric.fontMicro))
        .kerning(0.2)
        .padding(.trailing, scrollerInset)
        .frame(height: 22)
    }

    /// In a `.trailing`-aligned column the arrow goes before the text, so the text's right edge can align with the numbers below.
    /// Except for the first column, a vertical divider is drawn on the cell's left edge (landing in the middle of the gap between two columns).
    private func sortHeader(_ title: String, _ key: FileBrowserModel.SortKey,
                            alignment: Alignment = .leading, insets: EdgeInsets) -> some View {
        SortHeaderCell(title: title, active: model.sortKey == key, ascending: model.ascending,
                       alignment: alignment, insets: insets, divider: key != .name) {
            model.sort(by: key)
        }
    }

    @ViewBuilder
    private var list: some View {
        if let failure = model.failure {
            // An empty list has two causes, which lead to completely different next steps for the user: the directory is empty vs. it cannot be read.
            VStack(spacing: 6) {
                WarningTriangle(size: 12)
                Text(L10n.tr("Can't read this folder", comment: "File browser")).font(IMuxMetric.ui(IMuxMetric.fontBody))
                    .foregroundStyle(IMuxColor.fg2)
                Text(verbatim: failure).font(IMuxMetric.ui(IMuxMetric.fontMeta))
                    .foregroundStyle(IMuxColor.fg3)
                    .multilineTextAlignment(.center)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    currentRow
                    if model.canGoUp { parentRow }
                    ForEach(model.entries) { entry in row(entry) }
                    if model.entries.isEmpty {
                        // The reason for emptiness must be stated correctly: nothing found by search, everything hidden, truly empty — the next step differs for each.
                        Text(!model.query.allSatisfy(\.isWhitespace) ? L10n.tr("No matches", comment: "File browser")
                             : model.hiddenCount > 0 ? L10n.tr("Only hidden files here", comment: "File browser")
                             : L10n.tr("This folder is empty", comment: "File browser"))
                            .font(IMuxMetric.ui(IMuxMetric.fontBody))
                            .foregroundStyle(IMuxColor.fg3)
                            .padding(.vertical, 16)
                    }
                }
                .padding(.vertical, 2)
                .background(GeometryReader { geometry in
                    Color.clear.onChange(of: geometry.size.width, initial: true) { _, width in rowsWidth = width }
                })
            }
            .background(GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size.width, initial: true) { _, width in listWidth = width }
            })
            .onChange(of: model.path) { _, _ in selected = nil }
        }
    }

    private static let modifiedWidth: CGFloat = 120
    private static let sizeWidth: CGFloat = 70

    /// The `.` row: the directory being browsed itself (same as `ls -a`, placed above `..`).
    ///
    /// Double-clicking a directory = the panel goes in; double-clicking `.` = make the terminal go here too (`cd`) — an extension of the same gesture,
    /// giving a nearby anchor after browsing elsewhere (originally there was only the "cd in this block" button at the bottom, far from the list,
    /// and it was shown even when the terminal was already here). When the terminal is already here it is marked "Terminal's current folder" and double-clicking does nothing.
    /// When the foreground is not an idle shell `onRun` sends nothing and the reason is shown at the bottom.
    private var currentRow: some View {
        let here = FileCommands.isSameDirectory(model.path, terminalCwd)
        return rowFrame(id: Self.currentID, isDirectory: true, hidden: false,
                        open: here ? nil : { notice = onRun("cd " + FileCommands.argument(model.path, cwd: terminalCwd)) },
                        menu: { menuItems(path: model.path, isDirectory: true, isText: false) }) {
            Image(systemName: here ? "terminal" : "arrow.right.to.line")
                .font(.system(size: 11))
                .foregroundStyle(isSelected(Self.currentID) ? .white : (here ? IMuxColor.accent : IMuxColor.fg3))
                .frame(width: 15)
            nameText(Self.currentID)
            Text(here ? L10n.tr("Terminal's current folder", comment: "File browser") : L10n.tr("Double-click to cd here", comment: "File browser"))
                .foregroundStyle(here && !isSelected(Self.currentID) ? IMuxColor.accent : .secondary)
                .frame(width: Self.modifiedWidth + 8 + Self.sizeWidth, alignment: .leading)
        }
        .help(here ? L10n.tr("The terminal is in this folder", comment: "File browser")
                   : L10n.tr("Double-click to cd to \(displayPath) in the terminal", comment: "File browser"))
        .accessibilityLabel(here ? L10n.tr("Current folder, where the terminal is", comment: "File browser, accessibility")
                                 : L10n.tr("Current folder; double-click to cd here in the terminal", comment: "File browser, accessibility"))
    }

    private var parentRow: some View {
        let parent = (model.path as NSString).deletingLastPathComponent
        return rowFrame(id: Self.parentID, isDirectory: true, hidden: false,
                        open: { model.goUp() },
                        menu: { menuItems(path: parent, isDirectory: true, isText: false) }) {
            // An up arrow with a bend (↰): "back up one level", looking more like a return than a straight up arrow.
            Image(systemName: "arrow.turn.left.up")
                .font(.system(size: 11))
                .foregroundStyle(IMuxColor.fg3)
                .frame(width: 15)
            nameText(Self.parentID)
            Text(L10n.tr("Parent Folder", comment: "File browser"))
                .frame(width: Self.modifiedWidth + 8 + Self.sizeWidth, alignment: .leading)
        }
        .accessibilityLabel(L10n.tr("Parent Folder", comment: "File browser"))
    }

    private func row(_ entry: FileBrowserModel.Entry) -> some View {
        let path = (model.path as NSString).appendingPathComponent(entry.name)
        return rowFrame(id: entry.name, isDirectory: entry.isDirectory, hidden: entry.isHidden,
                        open: entry.isDirectory ? { model.go(to: path) } : nil,
                        menu: { menuItems(path: path, isDirectory: entry.isDirectory, isText: entry.isText) }) {
            Image(systemName: entry.isDirectory ? IMuxIcon.folder : IMuxIcon.file)
                .font(.system(size: 12))
                .foregroundStyle(isSelected(entry.name) ? .white
                                 : (entry.isDirectory ? IMuxColor.accent : IMuxColor.fg3))
                .frame(width: 15)
            nameText(entry.name)
            Text(verbatim: Self.modifiedText(entry.modified))
                .frame(width: Self.modifiedWidth, alignment: .leading)
            Text(verbatim: Self.sizeText(entry.size))
                .frame(width: Self.sizeWidth, alignment: .trailing)
        }
        .accessibilityLabel(entry.isDirectory ? L10n.tr("Folder \(entry.name)", comment: "File browser, accessibility") : entry.name)
    }

    private func nameText(_ name: String) -> some View {
        Text(name)
            .font(IMuxMetric.mono(IMuxMetric.fontBody))
            .foregroundStyle(isSelected(name) ? .white : IMuxColor.fg)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func isSelected(_ id: String) -> Bool { selected == id }

    /// The common shell of a row: click selects (solid accent fill, Finder's language), double-click opens a directory; hover only lays a light fill.
    private func rowFrame<Cells: View>(id: String, isDirectory: Bool, hidden: Bool,
                                       open: (() -> Void)?, menu: @escaping () -> [BlockMenuItem],
                                       @ViewBuilder cells: () -> Cells) -> some View {
        let isSelected = isSelected(id)
        return HStack(spacing: 8) { cells() }
            .font(IMuxMetric.mono(IMuxMetric.fontMeta))
            .foregroundStyle(isSelected ? Color.white.opacity(0.8) : IMuxColor.fg3)
            // Hidden files are **shown but not emphasized** — terminal users looking for `.env`, `.git` is routine.
            .opacity(hidden && !isSelected ? 0.55 : 1)
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                .fill(isSelected ? IMuxColor.accent : (hovered == id ? IMuxColor.sel : .clear)))
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .onHover { hovered = $0 ? id : (hovered == id ? nil : hovered) }
            // Double-click opens, click selects (same as Finder). The click goes simultaneous: it does not wait for the double-click decision, so selection gives feedback immediately.
            .imuxHandCursor()
            .onTapGesture(count: 2) { open?() }
            .simultaneousGesture(TapGesture().onEnded { selected = id })
            // Right-click first selects this row and then pops the menu (same as Finder).
            .overlay(RightClickMenu(onOpen: { selected = id }, items: menu))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The menu is computed only at the right-click moment (`RightClickMenu`'s `items` is a closure): package.json needs a file read, which cannot happen on every redraw.
    private func menuItems(path: String, isDirectory: Bool, isText: Bool) -> [BlockMenuItem] {
        var items = FileCommands.items(path: path, isDirectory: isDirectory, isText: isText,
                                       terminalCwd: terminalCwd, sessionPath: sessionPath) { notice = onRun($0) }
        if !isDirectory, (path as NSString).lastPathComponent == "package.json",
           let item = packageScripts((path as NSString).deletingLastPathComponent) {
            items = [item, .separator] + items
        }
        return items
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(L10n.tr("\(model.entries.count) items", comment: "File browser count"))
            if model.hiddenCount > 0 {
                Text(L10n.tr("\(model.hiddenCount) hidden", comment: "File browser count"))
                    .foregroundStyle(IMuxColor.fg3.opacity(0.8))
            }
            Spacer(minLength: 6)
            // The "cd in this block" button has been merged into the `.` row at the top of the list (only one entry is kept).
            if let notice {
                Text(verbatim: notice).foregroundStyle(IMuxColor.fg2).lineLimit(1)
            }
            hiddenToggle
        }
        .font(IMuxMetric.ui(IMuxMetric.fontMeta))
        .foregroundStyle(IMuxColor.fg3)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .onChange(of: model.path) { _, _ in notice = nil }
    }

    private var displayPath: String {
        model.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    // MARK: - Formatting

    /// **Not building a formatter per row**: a list may have hundreds of rows, and constructing a `DateFormatter`
    /// is notoriously slow; building it inside a row would visibly stutter while scrolling.
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yy-MM-dd HH:mm"
        return f
    }()

    static func modifiedText(_ date: Date?) -> String {
        guard let date else { return "—" }
        return dateFormatter.string(from: date)
    }

    /// Directories show no size (`size == nil`) — for a directory `fileSize` gives the byte count of the directory entry itself,
    /// not the content size, and displaying it would be a misleading number.
    static func sizeText(_ size: Int64?) -> String {
        guard let size else { return "—" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

/// One column header cell of the file panel: the whole cell is clickable, gets a fill on hover, and its left edge can carry a divider.
struct SortHeaderCell: View {
    let title: String
    let active: Bool
    let ascending: Bool
    let alignment: Alignment
    let insets: EdgeInsets
    let divider: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let arrow = Image(systemName: ascending ? "chevron.up" : "chevron.down")
            .font(.system(size: 7, weight: .bold))
            .opacity(active ? 1 : 0)
        Button(action: action) {
            HStack(spacing: 3) {
                if alignment == .trailing { arrow }
                Text(verbatim: title)
                if alignment != .trailing { arrow }
            }
            .foregroundStyle(active || hovering ? IMuxColor.fg2 : IMuxColor.fg3)
            .padding(insets)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .background(hovering ? IMuxColor.sel : .clear)
            .overlay(alignment: .leading) {
                if divider {
                    Rectangle().fill(IMuxColor.sep).frame(width: 1, height: 12)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .help(active ? L10n.tr("Click again to reverse the order", comment: "File browser sort")
                     : L10n.tr("Sort by \(title.lowercased())", comment: "File browser sort"))
        .accessibilityLabel(!active ? L10n.tr("Sort by \(title)", comment: "File browser sort")
                            : ascending ? L10n.tr("Sort by \(title), ascending", comment: "File browser sort")
                                        : L10n.tr("Sort by \(title), descending", comment: "File browser sort"))
    }
}
