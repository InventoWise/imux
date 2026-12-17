import Foundation

/// One observation: a running candidate, already reconstructed, redacted and passed through the built-in rules (the age threshold not yet checked).
/// Not named `Observation`, because it would shadow Swift's Observation module, and the `@Observable` macro expansion (`Observation.Observable`) fails to compile in files that import CommandBook (measured 2026-09-18).
public struct ScanObservation: Equatable, Sendable {
    public let key: ObservedKey
    public let needsCompletion: Bool
    public let origin: EntryOrigin
    public let run: RunIdentity
    public let shell: RunIdentity

    public init(key: ObservedKey, needsCompletion: Bool, origin: EntryOrigin,
                run: RunIdentity, shell: RunIdentity) {
        self.key = key; self.needsCompletion = needsCompletion; self.origin = origin
        self.run = run; self.shell = shell
    }
}

/// Merges each scan round into the document (spec §6.3, §6.4). Pure functions: time, liveness check and id generation are all injected.
public enum ObservationLedger {
    /// Only classify after this many consecutive missed rounds, so a scan landing in the middle of a process exit doesn't misclassify.
    public static let confirmationScans = 2

    /// - Parameter isAlive: whether this run (pid + start time) is still in the process table now. Processes that can't be attributed or were blocked by a rule
    ///   also count as alive: "stopped or not" only looks at whether the process is still there, not whether it can be attributed.
    public static func applyScan(_ observations: [ScanObservation], isAlive: (RunIdentity) -> Bool,
                                 now: Date, makeID: () -> UUID = UUID.init,
                                 to document: CommandBookDocument) -> CommandBookDocument {
        var doc = document
        var runs = doc.running.runs
        var lost = doc.running.lost
        var seen = Set<RunIdentity>()

        for observation in observations {
            let entryID: UUID
            let existing = doc.entries.firstIndex(where: { $0.observed == observation.key })
            // Observations matching a "stop collecting" rule are not written into the document (spec §5.1 ③). Pinned entries are an exception: an explicit choice about a single entry
            // takes precedence over a rule about a class (spec §5.2), and their running state is updated as usual.
            let isPinnedEntry = existing.map { doc.isPinned(doc.entries[$0].id) } ?? false
            if doc.matchesRule(command: observation.key.command), !isPinnedEntry { continue }
            if let index = existing {
                var entry = doc.entries[index]
                // Can't compare with just one lastRun: with two concurrent runs of the same entry, each round would alternately be "different from lastRun",
                // and the run count would inflate every 10 seconds.
                let known = runs.contains { $0.entryID == entry.id && $0.run == observation.run }
                // lastRun can be nil in schema v2 (added manually, not run yet); wrap with .some when comparing with the non-optional run.
                if !known && entry.lastRun != .some(observation.run) {
                    entry.runCount += 1
                    entry.lastRun = observation.run
                }
                entry.lastSeenAt = now
                entry.origin = observation.origin
                // For an edited entry, `command` is user-written text (secrets may already be filled in), while what is observed is still the redacted
                // original command, which must not be used to turn the entry back to "needs completion".
                if entry.editedAt == nil { entry.needsCompletion = observation.needsCompletion }
                doc.entries[index] = entry
                entryID = entry.id
            } else {
                // The 30-second threshold only blocks new entries (spec §4.1 item 4).
                guard AdmissionPolicy.isOldEnough(startedAt: observation.run.startedAt, now: now) else {
                    continue
                }
                let entry = CommandEntry(
                    id: makeID(), command: observation.key.command, cwd: observation.key.cwd,
                    observed: observation.key, origin: observation.origin,
                    needsCompletion: observation.needsCompletion, firstSeenAt: now, lastSeenAt: now,
                    runCount: 1, lastRun: observation.run)
                doc.entries.append(entry)
                entryID = entry.id
            }
            seen.insert(observation.run)
            if let index = runs.firstIndex(where: { $0.run == observation.run }) {
                runs[index].missedScans = 0
            } else {
                runs.append(RunRecord(entryID: entryID, run: observation.run, shell: observation.shell,
                                      origin: observation.origin))
            }
            lost.removeAll { $0.entryID == entryID }   // running again, the earlier lost record is void
        }

        var kept: [RunRecord] = []
        for var record in runs {
            if seen.contains(record.run) { kept.append(record); continue }
            if isAlive(record.run) { record.missedScans = 0; kept.append(record); continue }
            record.missedScans += 1
            guard record.missedScans >= confirmationScans else { kept.append(record); continue }
            guard !isAlive(record.shell) else { continue }   // shell still alive: you stopped it yourself
            record.lostAt = now
            record.lostReason = record.session != nil ? .tmux : .terminal
            record.lastSeenAt = now
            lost.removeAll { $0.entryID == record.entryID }
            lost.append(record)
        }

        if kept != doc.running.runs || lost != doc.running.lost { doc.running.updatedAt = now }
        doc.running.runs = kept
        doc.running.lost = lost
        doc.running.lastScanAt = now
        return doc
    }

    /// Classifies every run read from the file when iMux starts (spec §6.4 last item). After a boot all shells are replaced,
    /// so all naturally count as lost, with no need for a special "just rebooted" check; the boot time only decides the wording.
    public static func classifyOnStartup(isAlive: (RunIdentity) -> Bool, bootTime: Date?, now: Date,
                                         _ document: CommandBookDocument) -> CommandBookDocument {
        var doc = document
        let rebooted = doc.running.bootTime != nil && bootTime != nil && doc.running.bootTime != bootTime
        let lastSeen = doc.running.lastScanAt ?? doc.running.updatedAt
        if let last = doc.running.lastScanAt, now.timeIntervalSince(last) > 60 {
            doc.running.offlineGaps = Array((doc.running.offlineGaps + [DateInterval(start: last, end: now)])
                .suffix(100))
        }
        var kept: [RunRecord] = []
        var lost = doc.running.lost
        for var record in doc.running.runs {
            if isAlive(record.run) { record.missedScans = 0; kept.append(record); continue }
            if !rebooted, isAlive(record.shell) { continue }
            record.lostAt = now
            record.lostReason = rebooted ? .reboot : (record.session != nil ? .tmux : .terminal)
            record.lastSeenAt = lastSeen
            lost.removeAll { $0.entryID == record.entryID }
            lost.append(record)
        }
        if kept != doc.running.runs || lost != doc.running.lost { doc.running.updatedAt = now }
        doc.running.runs = kept
        doc.running.lost = lost
        if let bootTime { doc.running.bootTime = bootTime }
        return doc
    }
}
