import Foundation

/// Everything in the notebook file (spec §6.1, appendix B).
///
/// **schemaVersion 5**: `autoBackup` (the Runbook's "Auto Backup", spec 2026-10-18-imux-runbook-auto-backup-design).
/// **4**: `projects` (called `scenes` in slice 4; renamed along with the field after the UI began calling it "project").
/// **3** (slice 4): on top of 2, added `hidden`, `hideRules` and scenes.
/// 2 (slice 3) added `pinned`, an entry's `title` / `editedAt`, the manual source, and `lastRun` may be empty.
/// When fields are added later, `schemaVersion` goes up by 1: an older iMux reading a higher version opens it read-only instead of overwriting in the old format
/// (`CommandBookFile.load`), so new fields aren't silently lost. Files from older versions load as usual, with missing fields defaulted.
public struct CommandBookDocument: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 5

    public var schemaVersion: Int
    public var entries: [CommandEntry]
    /// **Ordered** ids of pinned entries: it expresses both "is pinned" and the order. Recorded only here (spec §6.1).
    public var pinned: [UUID]
    /// Ids of hidden entries. Same shape as `pinned`: "is hidden" is recorded only here, and old files need no per-entry field.
    public var hidden: [UUID]
    public var projects: [CommandProject]
    public var hideRules: [HideRule]
    public var running: RunningState
    /// Auto backup of tmux sessions. Old files lack this field; defaults to empty.
    public var autoBackup: SessionBackup

    public init(schemaVersion: Int = CommandBookDocument.currentSchemaVersion,
                entries: [CommandEntry] = [], pinned: [UUID] = [], hidden: [UUID] = [],
                projects: [CommandProject] = [], hideRules: [HideRule] = [],
                running: RunningState = RunningState(), autoBackup: SessionBackup = SessionBackup()) {
        self.schemaVersion = schemaVersion; self.entries = entries; self.pinned = pinned
        self.hidden = hidden; self.projects = projects; self.hideRules = hideRules; self.running = running
        self.autoBackup = autoBackup
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, entries, pinned, hidden, projects, hideRules, running, autoBackup
        /// In version 3 this field was called `scenes`. Old files are read under that key and written back as `projects`.
        case legacyScenes = "scenes"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        entries = try container.decode([CommandEntry].self, forKey: .entries)
        // Files from older versions lack these fields: pinned was added in 2, the rest in 3.
        pinned = try container.decodeIfPresent([UUID].self, forKey: .pinned) ?? []
        hidden = try container.decodeIfPresent([UUID].self, forKey: .hidden) ?? []
        projects = try container.decodeIfPresent([CommandProject].self, forKey: .projects)
            ?? container.decodeIfPresent([CommandProject].self, forKey: .legacyScenes) ?? []
        hideRules = try container.decodeIfPresent([HideRule].self, forKey: .hideRules) ?? []
        running = try container.decode(RunningState.self, forKey: .running)
        autoBackup = try container.decodeIfPresent(SessionBackup.self, forKey: .autoBackup) ?? SessionBackup()
    }

    /// Hand-written encode: `legacyScenes` in `CodingKeys` has no matching property, so the compiler can't synthesize it;
    /// always writes with the new key `projects`.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(entries, forKey: .entries)
        try container.encode(pinned, forKey: .pinned)
        try container.encode(hidden, forKey: .hidden)
        try container.encode(projects, forKey: .projects)
        try container.encode(hideRules, forKey: .hideRules)
        try container.encode(running, forKey: .running)
        try container.encode(autoBackup, forKey: .autoBackup)
    }

    public func entry(id: UUID) -> CommandEntry? { entries.first { $0.id == id } }
}

/// Observation key: the reconstructed, redacted command plus the working directory. Later observations match existing entries through it.
public struct ObservedKey: Codable, Hashable, Sendable {
    public let command: String
    public let cwd: String
    public init(command: String, cwd: String) { self.command = command; self.cwd = cwd }
}

/// Entry source. session and window **record names, not ids**: tmux's `$N` / `@N` are not stable across a server restart.
public enum EntryOrigin: Equatable, Sendable {
    case tmux(session: String, window: String)
    case external(terminal: String?)
    /// Added manually by the user, never observed yet. After it is observed, the source is updated to the actual location.
    case manual
}

extension EntryOrigin: Codable {
    private enum CodingKeys: String, CodingKey { case kind, session, window, terminal }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "tmux":
            self = .tmux(session: try container.decode(String.self, forKey: .session),
                         window: try container.decode(String.self, forKey: .window))
        case "external":
            self = .external(terminal: try container.decodeIfPresent(String.self, forKey: .terminal))
        case "manual":
            self = .manual
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container,
                                                   debugDescription: "Unknown source: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .tmux(let session, let window):
            try container.encode("tmux", forKey: .kind)
            try container.encode(session, forKey: .session)
            try container.encode(window, forKey: .window)
        case .external(let terminal):
            try container.encode("external", forKey: .kind)
            try container.encodeIfPresent(terminal, forKey: .terminal)
        case .manual:
            try container.encode("manual", forKey: .kind)
        }
    }
}

public struct CommandEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    /// The text actually typed into the shell at launch.
    public var command: String
    public var cwd: String
    public var observed: ObservedKey
    public var origin: EntryOrigin
    /// True when it contains a redaction placeholder; can't be launched until completed.
    public var needsCompletion: Bool
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    public var runCount: Int
    /// Most recent run, for display only; whether a run is new is judged by `RunningState.runs` (spec §6.3).
    /// nil for entries added manually and never run.
    public var lastRun: RunIdentity?
    /// Optional name, used as the window name at launch (spec §7.1).
    public var title: String?
    /// Time of the user's last edit (or manual add). A value means `command` is user-written text,
    /// and observation no longer overrides `needsCompletion` (see `ObservationLedger`).
    public var editedAt: Date?
    /// The user's note (multi-line, filled in the edit sheet). Optional: old files without the key still load, and the key isn't written when there is no note,
    /// so `schemaVersion` isn't bumped; an older iMux reading it ignores it (its rewrite of the file drops the note, acceptable).
    public var note: String?

    public init(id: UUID, command: String, cwd: String, observed: ObservedKey, origin: EntryOrigin,
                needsCompletion: Bool, firstSeenAt: Date, lastSeenAt: Date, runCount: Int,
                lastRun: RunIdentity?, title: String? = nil, editedAt: Date? = nil, note: String? = nil) {
        self.id = id; self.command = command; self.cwd = cwd; self.observed = observed
        self.origin = origin; self.needsCompletion = needsCompletion
        self.firstSeenAt = firstSeenAt; self.lastSeenAt = lastSeenAt
        self.runCount = runCount; self.lastRun = lastRun
        self.title = title; self.editedAt = editedAt; self.note = note
    }
}

/// How the command was lost decides the wording of the restart offer (spec §7.3).
public enum LostReason: String, Codable, Sendable { case reboot, tmux, terminal }

/// One run. The same entry may have several runs at the same time.
public struct RunRecord: Codable, Equatable, Sendable {
    public let entryID: UUID
    public let run: RunIdentity
    /// Parent shell. When the command disappears, check whether it is still alive: alive means you stopped it yourself, gone means it was lost along with the terminal (spec §6.4).
    public let shell: RunIdentity
    public let session: String?
    public let window: String?
    public let terminal: String?
    /// Consecutive scan rounds missed; classified only after 2.
    public var missedScans: Int
    public var lostAt: Date?
    public var lostReason: LostReason?
    /// Last time iMux saw it running, used for the stale hint.
    public var lastSeenAt: Date?

    public init(entryID: UUID, run: RunIdentity, shell: RunIdentity, origin: EntryOrigin) {
        self.entryID = entryID; self.run = run; self.shell = shell
        switch origin {
        case .tmux(let session, let window):
            self.session = session; self.window = window; self.terminal = nil
        case .external(let terminal):
            self.session = nil; self.window = nil; self.terminal = terminal
        case .manual:
            self.session = nil; self.window = nil; self.terminal = nil
        }
        missedScans = 0
    }
}

public struct RunningState: Codable, Equatable, Sendable {
    public var updatedAt: Date?
    /// Time of iMux's last scan. Updated every round in memory; written to disk at most once every 5 minutes (`CommandBookStore`).
    public var lastScanAt: Date?
    public var bootTime: Date?
    /// Currently running, including those being checked for having stopped (`missedScans > 0`).
    public var runs: [RunRecord]
    /// Lost along with the terminal, waiting for the user to decide whether to restart. Only the latest one per entry is kept.
    public var lost: [RunRecord]
    /// Last time the user dismissed the restart banner; only a loss newer than this brings the banner back.
    public var offerDismissedAt: Date?
    /// Periods when iMux was offline (recorded only if more than 60 seconds passed since the last scan at startup), at most 100 kept.
    /// The slice-2 data checkpoint uses it to measure "how long iMux was actually online" (spec §13).
    public var offlineGaps: [DateInterval]

    public init() { runs = []; lost = []; offlineGaps = [] }

    /// Actually running now: those with `missedScans > 0` are confirmed gone and only waiting for the second scan round before classification (`ObservationLedger`),
    /// so the UI and launch must no longer treat them as running — otherwise for up to 20 seconds after Ctrl-C they show "already running" and can't be launched.
    public var activeRuns: [RunRecord] { runs.filter { $0.missedScans == 0 } }
    public var activeEntryIDs: Set<UUID> { Set(activeRuns.map(\.entryID)) }
}
