import CommandBook
import Foundation
import Observation
import SwiftUI

// The "arrow keys turn into ^[[A" hint.
//
// Symptom: the foreground program does not read the keyboard (`ssh -N` tunnel, `sleep`, `tail -f`, a stuck connection), the pane's tty stays in canonical
// mode, and when an arrow key is pressed the terminal driver echoes ESC as two visible characters `^[`, so `^[[A` appears on screen. Users (including the author
// himself, 2026-10-16) first think "iMux is broken". In fact the key was sent to no program and is harmless.
//
// The criterion looks only at facts, no guessing: **an escape-sequence key was just sent, and the pane immediately output a literal `^[[` / `^[O`**.
// Measured (tmux 3.6a, isolated socket, pipe-pane capturing pane output): with `sleep 20` in the foreground, send-keys
// Up Left Home yields `^[[A^[[D^[[1~`; with an interactive zsh in the foreground only `\a~` appears, no `^[` -- shell, vim,
// less and other programs that handle keys themselves never echo `^[`, so there are no false reports.

/// One per pane, a plain value type.
struct RawEchoDetector {
    /// How soon after sending an escape-sequence key an echo still counts. The echo is done synchronously by the tty driver and usually takes
    /// tens of milliseconds via tmux; 1.5 seconds is given so slow networks / high load do not miss it. A `^[[` outside the window (printed by the program itself) does not count.
    static let window: TimeInterval = 1.5

    private var escapeSentAt: Date?

    /// Keyboard input. Those starting with CSI (`ESC [`) and SS3 (`ESC O`) are arrow keys, Home/End, F keys, PageUp, etc.
    mutating func noteInput(_ bytes: [UInt8], now: Date) {
        guard bytes.count >= 3, bytes[0] == 0x1B, bytes[1] == 0x5B || bytes[1] == 0x4F else { return }
        escapeSentAt = now
    }

    /// Pane output. Returns true = the key just sent was echoed verbatim. Fires once and resets, so a burst of keys is reported only once.
    mutating func noteOutput(_ bytes: [UInt8], now: Date) -> Bool {
        guard let sent = escapeSentAt else { return false }
        guard now.timeIntervalSince(sent) <= Self.window else { escapeSentAt = nil; return false }
        guard Self.containsCaretEscape(bytes) else { return false }
        escapeSentAt = nil
        return true
    }

    /// A literal `^[[` or `^[O` (0x5E 0x5B 0x5B / 0x5E 0x5B 0x4F).
    static func containsCaretEscape(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 3 else { return false }
        for i in 0...(bytes.count - 3) where bytes[i] == 0x5E && bytes[i + 1] == 0x5B
            && (bytes[i + 2] == 0x5B || bytes[i + 2] == 0x4F) {
            return true
        }
        return false
    }
}

/// One hint: which pane, what is in the foreground, what to say, what to suggest.
public struct RawEchoHint: Equatable, Identifiable, Sendable {
    public let paneID: String
    /// tmux's `pane_current_command`.
    public let command: String
    /// Full arguments of the foreground process (looked up via libproc); nil when not found, and the suggestion goes by command name only.
    public let argv: [String]?

    public var id: String { paneID + "|" + command }

    public init(paneID: String, command: String, argv: [String]?) {
        self.paneID = paneID
        self.command = command
        self.argv = argv
    }

    /// `ssh -N` (including combined forms like `-fN`, `-NL...`): forwards ports only, opens no remote shell.
    var isTunnelSSH: Bool {
        guard command == "ssh", let argv else { return false }
        return argv.dropFirst().contains { arg in
            arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.dropFirst().contains("N")
                // The value of `-o`, the forwarding spec of `-L` etc. are not switches; only combined switches whose characters after the first are all letters are accepted.
                && arg.dropFirst().allSatisfy(\.isLetter)
        }
    }

    public var title: String { L10n.tr("“\(command)” holds the foreground and isn't reading keyboard input", comment: "Raw echo hint") }

    public var explanation: String {
        L10n.tr("Keys like the arrows are echoed by the terminal as characters like ^[[A. They reach no program and do no harm; this is not an iMux error.", comment: "Raw echo hint")
    }

    public var advice: String {
        if isTunnelSSH {
            return L10n.tr("This is a port-forwarding-only ssh (-N); it prints nothing once connected, and the tunnel is working. Ctrl-C closes the tunnel. To keep it in the background and use this pane, use -fN instead of -N next time.", comment: "Raw echo hint")
        }
        if command == "ssh" {
            return L10n.tr("ssh may still be connecting, or the connection is stuck. Wait a moment, or press Ctrl-C to give up (if connected but stuck, press Return, ~, . in turn to force a disconnect).", comment: "Raw echo hint")
        }
        return L10n.tr("To use this pane, press Ctrl-C to end it (the program stops). To keep it running, open a new pane instead.", comment: "Raw echo hint")
    }

    /// The text on the "Send Ctrl-C" button: states the consequence clearly.
    public var interruptTitle: String {
        isTunnelSSH ? L10n.tr("Close Tunnel (Ctrl-C)", comment: "Raw echo hint button") : L10n.tr("End It (Ctrl-C)", comment: "Raw echo hint button")
    }
}

/// Hint state. `IMuxSession` holds one; shared by every connection (dismissals are remembered for this run, not persisted).
@MainActor
@Observable
public final class RawEchoHints {
    public private(set) var current: RawEchoHint?
    /// Dismissed (pane + command) pairs: the same program in the same pane is not hinted again; a different program is hinted again.
    @ObservationIgnored private var dismissed: Set<String> = []

    public init() {}

    func show(_ hint: RawEchoHint) {
        guard !dismissed.contains(hint.id), current != hint else { return }
        current = hint
    }

    public func dismiss() {
        guard let current else { return }
        dismissed.insert(current.id)
        self.current = nil
    }

    func clear() { if current != nil { current = nil } }

    /// Full arguments of the foreground process. Scans the process table (libproc) and blocks, so callers put it on a background thread. nil when not found.
    nonisolated static func foregroundArgv(command: String, shellPID: Int32,
                                           probe: any ProcessProbe = LibprocProcessProbe()) -> [String]? {
        guard shellPID > 0, let summaries = try? probe.summaries(),
              let pid = foregroundPID(command: command, shellPID: shellPID, in: summaries) else { return nil }
        return probe.details(pid: pid)?.argv
    }

    /// Used to find argv of the foreground process: under the pane's shell, the shallowest descendant whose name equals `command`. Pure function.
    nonisolated static func foregroundPID(command: String, shellPID: Int32,
                                          in summaries: [ProcessSummary]) -> Int32? {
        let children = Dictionary(grouping: summaries, by: \.ppid)
        var level = [shellPID]
        var seen: Set<Int32> = [shellPID]
        while !level.isEmpty {
            let next = level.flatMap { children[$0] ?? [] }.filter { seen.insert($0.pid).inserted }
                .sorted { $0.pid < $1.pid }
            if let hit = next.first(where: { $0.name == command }) { return hit.pid }
            level = next.map(\.pid)
        }
        return nil
    }
}

/// The banner at the top of the terminal area. Shown only while the pane's foreground is still the program the hint is about: after Ctrl-C or the program exiting,
/// it disappears by itself on the next snapshot (within 1 second of the subscription, 3 seconds as the fallback), without the user closing it again.
struct RawEchoBanner: View {
    let hint: RawEchoHint
    let onInterrupt: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: IMuxIcon.keyboardEcho)
                .foregroundStyle(IMuxColor.accent)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(hint.title)
                    .font(IMuxMetric.ui(IMuxMetric.fontBody, .semibold))
                    .foregroundStyle(IMuxColor.fg)
                Text(hint.explanation + hint.advice)
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(hint.interruptTitle, action: onInterrupt).imuxButton(.plain)
            IMuxIconButton(IMuxIcon.close, label: L10n.tr("Dismiss", comment: "Restart card close button"), size: 11, color: IMuxColor.fg3, action: onDismiss)
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(IMuxColor.headOn)
        .overlay(alignment: .bottom) { IMuxSeparator(.horizontal) }
        .focusable(false)
    }
}

/// One cell of the banner area in `ContentView`.
struct RawEchoBannerSlot: View {
    let session: IMuxSession

    var body: some View {
        if let hint = session.rawEcho.current,
           session.model.snapshot?.pane(hint.paneID)?.currentCommand == hint.command {
            RawEchoBanner(hint: hint,
                          onInterrupt: { session.interruptForeground(hint) },
                          onDismiss: { session.rawEcho.dismiss() })
        }
    }
}
