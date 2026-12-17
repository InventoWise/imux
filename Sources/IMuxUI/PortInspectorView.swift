import AppKit          // NSPasteboard; SwiftUI does not bring it in for you
import PortForensics
import SwiftUI

/// Notice bar. Mounted between the title bar and the terminal, **never steals keyboard focus**: auto-detection fires
/// while the user is typing, and a modal would swallow keystrokes; invariant 4 of `IMuxTerminalView` also
/// explicitly forbids yanking away focus the user gave deliberately.
struct PortConflictBanner: View {
    let signal: PortConflictSignal
    /// "Who holds it": `appdevapi · 0:node` (`PaneLocation`). **The most useful segment of the banner**
    /// -- the original error text only says "someone holds it"; this segment answers "who". When the pane is gone this is
    /// `nil`, and the whole segment, together with the bar after it, is omitted; the rest still holds.
    let location: String?
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            WarningTriangle(size: 12)
            Text(signal.port.map { port in L10n.tr("Port \(String(port)) is in use", comment: "Port conflict banner") }
                 ?? L10n.tr("Port conflict detected · port unknown", comment: "Port conflict banner"))
                .font(IMuxMetric.ui(IMuxMetric.fontBody, .semibold))
                .foregroundStyle(IMuxColor.fg)
            if let location {
                Text(location)
                    .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg2)
                    .lineLimit(1)
            }
            IMuxSeparator(.vertical, length: 11, color: IMuxColor.warnBorder)
            Text(signal.line)
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg2)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L10n.tr("View", comment: "Port conflict banner button"), action: onOpen).imuxButton(.accent)
            IMuxIconButton(IMuxIcon.close, label: L10n.tr("Dismiss", comment: "Restart card close button"), size: 11,
                           color: IMuxColor.fg3, action: onDismiss)
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(IMuxColor.warnBg)
        .overlay(alignment: .bottom) { IMuxSeparator(.horizontal, color: IMuxColor.warnBorder) }
        .focusable(false)
    }
}

/// Detail of the row expanded in the ports view (spec 2026-10-16-imux-port-view-design §3.4).
///
/// It used to be the permanent 360pt sidebar on the right of the main window, `PortInspectorView` (header / timestamp bar / manual input / footer);
/// the frame, list, filter and receipt moved to `PortsView`; what remains here is one port's conclusion, process and actions --
/// the safety discipline (`KillGuard` re-check, no kill for Docker forwarding processes, only sudo for other people's processes) lives here and is kept as is.
///
/// **Must not be put back into any modal presentation** (`.sheet`, `NSAlert.runModal()` and the like).
/// See the measured failure recorded in `ContentView`: during the nested modal
/// run loop of `runModal()`, a SwiftUI update triggered by %output in the main window tears out the entire
/// emphasis layer of the default button -- this view repeatedly triggers `@Observable` updates via polling and manual refresh,
/// which is the same kind of condition as the trigger of that failure (a SwiftUI update colliding with a nested modal loop).
struct PortDetailView: View {
    let model: PortForensicsModel
    /// Action receipt, shown at the bottom of `PortsView`.
    @Binding var lastMessage: String?
    /// After a copy, a "Copied" bubble pops up at the mouse (`PortsView.showCopied`); it does not take the bottom status bar.
    var onCopied: () -> Void = {}
    @State private var confirming: Int32?
    /// Stop / restart in progress (waits at most 5 seconds for the prompt to return): the buttons are greyed out with a spinner beside them.
    @State private var busy = false
    @Environment(CommandBookCoordinator.self) private var commandBook: CommandBookCoordinator?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.isLooking || model.report?.port != model.selectedPort { loading }
            else if let report = model.report {
                staleNote
                content(report)
                // The action result sits under the action row (the bottom status bar was removed). Messages like KillGuard refusing to send a signal matter most and must be said next to the button.
                if let lastMessage {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(IMuxColor.fg3)
                        Text(verbatim: lastMessage)
                            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                            .foregroundStyle(IMuxColor.fg2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 12).padding(.bottom, 12).padding(.top, -2)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Loading state. The spinner is the **only** animation in the design draft.
    private var loading: some View {
        HStack(spacing: 9) {
            ProgressView().controlSize(.small).scaleEffect(0.7)
            Text(model.selectedPort.map { port in L10n.tr("Checking who listens on \(String(port))…", comment: "Port inspector") }
                 ?? L10n.tr("Checking…", comment: "Port inspector"))
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg2)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
    }

    /// When a background refresh fails it **does not overwrite** the conclusion (review H2, see `PortForensicsModel.look`), so the timestamp stalls --
    /// a stall without explanation leaves the user unable to tell "this round failed" from "the UI is dead". The shape changes too: dashed frame + triangle,
    /// the same encoding as the other "unknown" states (design draft 5.2 stale).
    @ViewBuilder
    private var staleNote: some View {
        if let failure = model.lastProbeFailure, let at = model.lastUpdated {
            HStack(spacing: 6) {
                WarningTriangle(size: 10)
                Text(L10n.tr("The last check failed (\(failure)); below is the result from \(at.formatted(date: .omitted, time: .standard))", comment: "Port inspector"))
                    .font(IMuxMetric.ui(IMuxMetric.fontMeta))
                    .foregroundStyle(IMuxColor.fg)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.warnBg))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(IMuxColor.warnBorder, style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
            .padding(.horizontal, 12).padding(.top, 10)
        }
    }

    /// Conclusion message card (design draft 5.5). The **shape** of the ring on the left is the certainty: solid + `/` =
    /// checked and really nothing there; dashed + `?` = check failed / cannot see. The card border turns dashed too.
    private func conclusion(_ kind: CertaintyRing.Kind, _ text: String,
                            @ViewBuilder buttons: () -> some View) -> some View {
        let unknown = kind == .unknown
        return HStack(alignment: .top, spacing: 9) {
            CertaintyRing(kind)
            VStack(alignment: .leading, spacing: 8) {
                Text(text)
                    .font(IMuxMetric.ui(IMuxMetric.fontTerm))
                    .foregroundStyle(IMuxColor.fg)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) { buttons() }
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusBlock)
            .fill(unknown ? IMuxColor.warnBg : IMuxColor.field))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusBlock)
            .strokeBorder(unknown ? IMuxColor.warnBorder : IMuxColor.sep,
                          style: StrokeStyle(lineWidth: 1, dash: unknown ? [2, 2] : [])))
        .padding(.horizontal, 12).padding(.top, 12)
    }

    @ViewBuilder
    private func content(_ report: PortForensicsModel.Report) -> some View {
        switch report.outcome {
        case .free:
            // Neutral conclusion, not a warning: checked, and really nobody is listening. Solid ring + `/`.
            conclusion(.empty, L10n.tr("Nothing listens on this port now. It was taken when the error happened and released by the time you checked.", comment: "Port inspector conclusion")) {}
        case .invisible(let pids):
            // "Cannot see the details" does not mean "nothing there" -- dashed ring + `?`, never silently downgrade to free.
            conclusion(.unknown,
                       L10n.tr("Held by PID \(pids.map(String.init).joined(separator: ", ")), which belongs to another user; details need sudo.", comment: "Port inspector conclusion")) {
                Button(L10n.tr("Copy sudo Command", comment: "Port inspector button")) {
                    copy("sudo lsof -nP -iTCP:\(report.port) -sTCP:LISTEN")
                }
                .imuxButton(.plain)
            }
        case .probeUnavailable(let reason):
            conclusion(.unknown, L10n.tr("Probe unavailable: \(reason)", comment: "Port inspector conclusion")) {
                Button(L10n.tr("Copy a Command to Run Yourself", comment: "Port inspector button")) {
                    copy("lsof -nP -iTCP:\(report.port) -sTCP:LISTEN")
                }
                .imuxButton(.plain)
            }
        case .listeners:
            ForEach(report.entries) { entry in
                row(entry, port: report.port, showsHeading: report.entries.count > 1)
                if entry.id != report.entries.last?.id { IMuxSeparator(.horizontal).padding(.leading, 12) }
            }
        }
    }

    /// Detail of one listener (spec 2026-10-16-imux-port-view-design §3.4): a field table on top, one row of actions below.
    ///
    /// Fields hold only what the table row lacks: command line, directory, start, attribution, parent process, user (when not the current user), address.
    /// The process name and PID are already in the table row; they are labelled at the top of each segment only when one port has several listeners.
    @ViewBuilder
    private func row(_ entry: PortForensicsModel.Entry, port: Int, showsHeading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeading {
                Text(verbatim: "\(entry.listener.commandName) · PID \(entry.listener.pid)")
                    .font(IMuxMetric.mono(IMuxMetric.fontSmall, .semibold))
                    .foregroundStyle(IMuxColor.fg)
            }
            fields(entry)
            actionBar(entry, port: port)
            confirmation(entry)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Fields hold only what the table row lacks and what helps the user decide (settled in three passes, spec §3.4): directory (which project), command (which service),
    /// uptime (was it forgotten); source only when not in a pane; attribution reason only when uncertain; user only when not the current user.
    /// Directory and command are selectable, and **selecting copies** (`CopyOnSelectText`, owner decision, 2026-10-16).
    private func fields(_ entry: PortForensicsModel.Entry) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
            if let cwd = entry.cwd {
                field(L10n.tr("Folder", comment: "Port inspector field")) {
                    HStack(spacing: 6) {
                        CopyOnSelectText(text: cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~"),
                                         truncation: .byTruncatingHead) { _ in onCopied() }
                        // Open this directory in Finder (owner decision, 2026-10-16). iMux's file browser hangs off the terminal block,
                        // and the ports view replaces the terminal area, so it is unusable here; hence Finder.
                        IMuxIconButton(IMuxIcon.folder, label: L10n.tr("Open in Finder", comment: "Port inspector"), size: 11) {
                            NSWorkspace.shared.open(URL(fileURLWithPath: cwd, isDirectory: true))
                        }
                        .help(L10n.tr("Open \(cwd) in Finder", comment: "Port inspector"))
                    }
                }
            }
            if let line = entry.commandLine {
                field(L10n.tr("Command", comment: "Command editor field")) {
                    CopyOnSelectText(text: line, maxLines: 3) { _ in onCopied() }
                }
            }
            if let started = entry.startedAt {
                let start = ProcessStart.parse(started)
                field(L10n.tr("Running", comment: "Port inspector field: uptime")) {
                    Text(verbatim: start.map { ProcessStart.uptime(Date().timeIntervalSince($0)) } ?? started)
                        .help(start.map { _ in L10n.tr("Started \(ProcessStart.describe(started, now: Date()))", comment: "Port inspector") } ?? "")
                }
            }
            if entry.chain.count > 1, !entry.attribution.isPane {
                field(L10n.tr("Origin", comment: "Port inspector field: parent command chain")) { Text(Self.commandChainText(entry.chain)).lineLimit(1).truncationMode(.tail) }
            }
            if let note = Self.uncertainAttribution(entry.attribution) {
                field(L10n.tr("Owner", comment: "Port inspector field")) {
                    HStack(alignment: .center, spacing: 5) {
                        CertaintyRing(.unknown, diameter: 11)
                        Text(note).foregroundStyle(IMuxColor.warn)
                    }
                }
            }
            if !entry.canTerminate {
                field(L10n.tr("User", comment: "Port inspector field")) {
                    Text(L10n.tr("\(entry.listener.user) (not you; ending it needs sudo)", comment: "Port inspector"))
                }
            }
        }
    }

    /// The reason line when attribution is uncertain; certain ones (pane, container, definitely not under a pane) are already in the table's OWNER column, so this returns nil.
    /// The dashed question-mark shape encoding is kept here: "don't know" must not look like "know".
    static func uncertainAttribution(_ attribution: PortAttribution) -> String? {
        switch attribution {
        // **Do not** write it as "in another tmux server": the criterion is only "the chain has a tmux, but under it there is no pane
        // known in my snapshot". When the snapshot has not caught up, the hit may well be our own server.
        case .otherTmuxServer: L10n.tr("In tmux, but not in a pane iMux currently sees", comment: "Port owner")
        case .dockerUnreachable(let why): why
        case .attributionUnavailable: L10n.tr("The process tree couldn't be read, so the owner is unknown", comment: "Port owner")
        case .pane, .docker, .unattributed: nil
        }
    }

    private func field<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        GridRow {
            Text(label)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg3)
                .gridColumnAlignment(.trailing)
            value()
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Actions are gathered in one row; the same set of buttons is colored by semantics: primary accent, ordinary plain, dangerous danger.
    /// - The pane foreground is this service: go to pane / stop (Ctrl-C) / restart -- this stops the whole foreground task, cleaner than SIGTERM to
    ///   a single child process (`next-server` is a child of `pnpm → node`; killing only it leaves its parent running).
    /// - Otherwise: go to pane (if any) + end process (SIGTERM, two-step confirmation).
    /// - Docker forwarding process, other people's process: no end button, one line of explanation in `confirmation`; the command is copied from the row's context menu.
    @ViewBuilder
    private func actionBar(_ entry: PortForensicsModel.Entry, port: Int) -> some View {
        let control = paneControl(entry)
        HStack(spacing: 8) {
            if case .pane = entry.attribution {
                Button(L10n.tr("Go to Pane", comment: "Port inspector button")) { jump(entry) }.imuxButton(.accent)
            }
            if let control, let commandBook {
                Button(L10n.tr("Stop (Ctrl-C)", comment: "Port inspector button")) { run { await commandBook.stop(control) } }
                    .imuxButton(.danger)
                    .disabled(busy)
                    .help(L10n.tr("Sends Ctrl-C to \(control.paneID) and waits for the prompt (same as pressing Ctrl-C in the terminal)", comment: "Port inspector button"))
                Button(L10n.tr("Restart", comment: "Reclaim sheet button")) { run { await commandBook.restart(control) } }
                    .imuxButton(.plain)
                    .disabled(busy || !control.canRestart)
                    .opacity(control.canRestart ? 1 : 0.45)
                    .help(control.restartBlocker ?? L10n.tr("Stops it, then reruns in \(control.paneID): \(control.command ?? "")", comment: "Port inspector button"))
                if busy { ProgressView().controlSize(.small).scaleEffect(0.6) }
            } else if !entry.isDockerProxy, entry.canTerminate {
                // **The criterion is `isDockerProxy`, not `attribution`**: killing Docker's forwarding process takes down all of Docker;
                // `.dockerButUnreachable` and `.notDocker` must not fall into the kill branch either.
                killButton(entry)
            }
        }
    }

    /// When the pane foreground is the task this listener belongs to, offer stop / restart; otherwise nil (fall back to end process).
    private func paneControl(_ entry: PortForensicsModel.Entry) -> PaneControl? {
        guard !entry.isDockerProxy, entry.canTerminate, let commandBook,
              case .pane(_, _, _, _, let paneID) = entry.attribution else { return nil }
        return commandBook.paneControl(paneID: paneID)
    }

    /// Stop / restart: write the receipt when done and re-check immediately (the port should disappear from the list or come back).
    private func run(_ work: @escaping @MainActor () async -> String) {
        busy = true
        Task {
            lastMessage = await work()
            busy = false
            model.refreshAll()
        }
    }

    /// "End process" -> inline confirmation -> SIGTERM; when the re-check shows it still running, this cell becomes "Force quit (SIGKILL)".
    @ViewBuilder
    private func killButton(_ entry: PortForensicsModel.Entry) -> some View {
        let recheck = model.forceKillRecheck?.pid == entry.listener.pid ? model.forceKillRecheck?.outcome : nil
        if recheck == .stillRunning {
            // Force quit fires on a single click: the user has already confirmed once. What really blocks "killing the wrong process" is the `KillGuard` re-check
            // that `terminate(force: true)` runs again by itself, not the confirmation box. The label says SIGKILL: the process gets no chance to clean up.
            Button(L10n.tr("Force Quit (SIGKILL)", comment: "Port inspector button")) {
                Task { lastMessage = await model.terminate(entry, force: true) }
            }
            .imuxButton(.dangerSolid)
        } else if confirming != entry.listener.pid {
            Button(L10n.tr("End Process", comment: "Port inspector button")) { confirming = entry.listener.pid }
                .imuxButton(.danger)
        }
    }

    /// Inline two-step confirmation, and the verdict of the re-check after SIGTERM. The confirm button carries the process name and pid -- confirmation of a destructive action
    /// must say clearly which one is about to be killed.
    @ViewBuilder
    private func confirmation(_ entry: PortForensicsModel.Entry) -> some View {
        if confirming == entry.listener.pid {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    // Build the title as a `String` first: `Button("…\(integer)…")` goes through `LocalizedStringKey` interpolation,
                    // which adds a thousands separator to the pid (`43,127`), and the pid is what gets passed to kill.
                    let title = L10n.tr("Confirm Ending \(entry.listener.commandName) (\(String(entry.listener.pid)))", comment: "Port inspector button")
                    Button(title) {
                        confirming = nil
                        Task { lastMessage = await model.terminate(entry, force: false) }
                    }
                    .imuxButton(.dangerSolid)
                    Button(L10n.tr("Cancel", comment: "Sheet button")) { confirming = nil }.imuxButton(.cancel)
                }
                // When the start time was not collected, `KillGuard` falls back to command-name matching -- the criterion that "pid reuse" cannot block;
                // the fallback stays, but it must be stated before the user presses the button.
                if entry.identityCheckIsDegraded {
                    HStack(spacing: 6) {
                        WarningTriangle(size: 10)
                        Text(L10n.tr("No start time was captured, so only the command name is compared; a reused PID could be mistaken.", comment: "Port inspector"))
                            .font(IMuxMetric.ui(IMuxMetric.fontMeta))
                            .foregroundStyle(IMuxColor.fg)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.warnBg))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(IMuxColor.warnBorder, style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusBlock).fill(IMuxColor.dangerBg))
        }
        if let recheck = model.forceKillRecheck, recheck.pid == entry.listener.pid {
            // Three states: the entry for `.stillRunning` is in the action row; `.unknown` **must not** be written as "probe timed out" --
            // the code only knows lstart could not be obtained, and cannot tell a timeout from an exit that just happened (see `PortForensicsModel.checkIdentity`).
            switch recheck.outcome {
            case .stillRunning: note(L10n.tr("SIGTERM was sent, but the process is still running", comment: "Port inspector"))
            case .exited: note(L10n.tr("Exited", comment: "Port inspector"))
            case .unknown: note(L10n.tr("Check failed; status unknown", comment: "Port inspector"))
            }
        }
        if entry.isDockerProxy { note(dockerNote(entry)) }
    }

    /// The three phrasings for a Docker forwarding process, **which must stay separate**: container found / not found / asked and docker says there is none.
    private func dockerNote(_ entry: PortForensicsModel.Entry) -> String {
        switch entry.attribution {
        case .docker(let c): L10n.tr("This is Docker's port-forwarding process. Stop the container \(c.name), not this.", comment: "Port inspector")
        case .dockerUnreachable: L10n.tr("This is Docker's port-forwarding process, but the container name wasn't found. Find it with docker ps, then docker stop it.", comment: "Port inspector")
        // Asked, and docker clearly says there is none: never tell the user to look for a container that was just confirmed not to exist.
        default: L10n.tr("This is Docker's port-forwarding process, but no container publishes this port. It may be Docker's own service; don't end it.", comment: "Port inspector")
        }
    }

    /// The window is permanent; a jump writes "requested", not "jumped": all four layers on the way of `onJump` are silent
    /// (an error in `select` is swallowed by `try?`, `focus` returns silently when it cannot find the rect, ...), so there is no evidence to support "jumped".
    /// `onJump == nil` is judged separately: when nil, not even the request was sent.
    private func jump(_ entry: PortForensicsModel.Entry) {
        guard model.onJump != nil, case .pane(_, _, _, _, let paneID) = entry.attribution else {
            lastMessage = L10n.tr("Couldn't jump there", comment: "Port inspector")
            return
        }
        model.onJump?(entry.attribution)
        lastMessage = L10n.tr("Asked to switch to \(paneID) (if keyboard focus didn't follow, click the terminal)", comment: "Port inspector")
    }

    /// The note row in the entry. 11pt / `--fg2`, distinct from buttons.
    private func note(_ text: String) -> some View {
        Text(text)
            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
            .foregroundStyle(IMuxColor.fg2)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        onCopied()
    }
}

extension PortDetailView {
    /// Display text of the command chain.
    ///
    /// Takes the **basename** rather than "the token before the first space": the latter shows the whole path
    /// for a command with a full path (measured `/Users/tester/.nvm/versions/node/v22.22.3/bin/node
    /// ← node ← node ← -zsh`), while the other cells in the chain are short names, so it reads misaligned.
    ///
    /// **A segment that is empty after taking the basename is filtered out** (re-review Important-4 correction:
    /// originally verified only on the use case "the whole chain has a single empty command"; when the chain length is 1
    /// `joined` naturally yields no separator, so that test is
    /// completely insensitive to the criterion "does an empty segment appear" -- in the real multi-element case, without filtering it would produce strings like `"node ←  ← -zsh"`
    /// with an empty segment, see the test `commandChainFiltersEmptySegmentInMiddle`).
    /// Whether an empty command can appear in real `ps` output is unverified; here it is handled as "defensively
    /// produce no empty segment", which does not assert that this path is reachable in reality.
    static func commandChainText(_ chain: [ProcessFacts]) -> String {
        var parts: [String] = []
        for facts in chain {
            let executable = facts.command.split(separator: " ").first ?? ""
            let name = executable.split(separator: "/").last ?? executable
            let text = String(name)
            guard !text.isEmpty else { continue }
            parts.append(text)
        }
        return parts.joined(separator: " ← ")
    }

    /// Address dedup: dual stack often reports two literally identical `*:5000` (two real sockets); showing one is enough.
    static func uniqueAddresses(_ addresses: [String]) -> [String] {
        var seen: Set<String> = []
        return addresses.filter { seen.insert($0).inserted }
    }
}

/// Display of `ps -o lstart=`. The format of `lstart` varies with locale (measured in C locale: `Fri Oct  2 03:00:41 2026`),
/// when recognized it is written as "10-02 03:00 · up 14 days", when not recognized it is given as is -- display only; it must not be dropped just because the format is unseen.
enum ProcessStart {
    static func parse(_ lstart: String) -> Date? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return parser.date(from: lstart.split(separator: " ").joined(separator: " "))
    }

    static func describe(_ lstart: String, now: Date) -> String {
        guard let date = parse(lstart) else { return lstart }
        let shown = DateFormatter()
        shown.dateFormat = Calendar.current.isDate(date, equalTo: now, toGranularity: .year) ? "MM-dd HH:mm" : "yyyy-MM-dd HH:mm"
        return L10n.tr("\(shown.string(from: date)) · running for \(uptime(now.timeIntervalSince(date)))", comment: "Process start time and uptime")
    }

    static func uptime(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return L10n.tr("under a minute", comment: "Uptime") }
        if s < 3_600 { return L10n.tr("\(s / 60) minutes", comment: "Uptime") }
        if s < 86_400 { return L10n.tr("\(s / 3_600) hours", comment: "Uptime") }
        return L10n.tr("\(s / 86_400) days", comment: "Uptime")
    }
}
