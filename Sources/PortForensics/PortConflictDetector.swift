import Foundation

/// One port-conflict signal.
public struct PortConflictSignal: Equatable, Sendable {
    public let paneID: String
    /// nil = recognized as a port conflict, but the port number can't be extracted (a bare `OSError`, a line that never finishes).
    /// **Not a failure**, but the end point of degradation: the UI uses it to guide the user to manual input.
    public let port: Int?
    /// The error line's original text with ANSI stripped. Shown as is in the panel — the user recognizes their own error,
    /// which is far more trustworthy than our paraphrase.
    public let line: String

    public init(paneID: String, port: Int?, line: String) {
        self.paneID = paneID
        self.port = port
        self.line = line
    }
}

/// Finds port conflicts in the `%output` byte stream.
///
/// **Two-level filtering**: level one looks for three discriminator words on every chunk, and only a hit goes to level two (line assembly +
/// ANSI stripping + regex). The earlier implementation built a lowercase copy of the whole accumulated buffer with
/// `hay.map { ... }` inside `firstNeedleIndex`, paying for it again on every `observe()` call.
///
/// **Almost all of this cost comes from actor isolation, not from the algorithm being slow**: this type as a whole is
/// `@MainActor`, and when a closure literal is formed in an actor-isolated context the optimizer can't
/// specialize it into `Array.map`; `map` degrades into per-element thick closure calls — move the same line
/// `hay.map { ... }` outside the actor (a top-level function, or an ordinary non-actor type) and the cost disappears at once.
/// **This is not a trade-off of algorithm optimization, it is a trap that almost inevitably happens and the compiler doesn't warn about**:
/// any code in this type that rewrites `map` + a closure literal on every call path silently
/// pays the same bill, and neither code review nor the compiler can see it. **The figure 78x was only
/// measured on `map`** — `filter`/`reduce` go through the same mechanism ("closure literal formed
/// in an actor-isolated context, optimizer can't specialize into it"), so one may expect a similar cost, but it hasn't been measured; don't carry this
/// specific multiplier over to them (the comment on `PortForensicsModel.PortAttributor` is worded on this basis).
/// **A benchmark
/// must drive the real `PortConflictDetector` across modules** — replicating the same scan logic outside the actor
/// measures "how fast is this algorithm itself", not "how fast is this method in this class",
/// and the two differ by 78x here (35.9 ns/byte inside `@MainActor` vs 0.46
/// ns/byte in a non-actor context, the same line `hay.map { ... }`; exact numbers in task-1-report.md fix round 2);
/// the first version of the benchmark replicated it outside the actor and measured a false conclusion of only 1.4–1.6x on the clean corpus
/// (same, fix rounds 1/2).
///
/// Measured (Apple M4 Pro, macOS 26.0.1, Swift 6.2.4, `swift build -c release`,
/// driving the real `observe` across modules, average of 3 runs per corpus; full data in
/// task-1-report.md fix round 2):
/// - **Clean corpus** (no discriminator word, the path 99.99% of bytes actually take): 128 B chunk
///   old ~212 ms/MB → new ~17 ms/MB (about 12x); 1024 B chunk ~56 → ~4.5 ms/MB
///   (about 12x). On the same machine under the same conditions SwiftTerm `Terminal.feed` (128 B chunk) takes about
///   21 ms/MB — after the fix the discriminator filter is **in the same order of magnitude as the downstream VT state machine it filters for**,
///   not a negligible constant term; before the fix it was ten times that.
/// - **Inside the candidate window** (a discriminator word hit, waiting for a newline that is slow to arrive; long single-line logs or lines
///   chopped up by tmux): a corpus mixed with long candidate lines about 2.1x, the extreme candidate-accumulation corpus about 2.3x — much smaller than the clean
///   corpus's 12x. **Not a discounted fix: the bottleneck of this branch was never in
///   `firstNeedleIndex`**: once in this window, the regex scanning of `stripANSI` and `extractPort` is the main cost; this fix touched only one part of it,
///   the bottleneck moved elsewhere, it wasn't
///   fixed in the wrong place.
///
/// The performance accounting above comes **entirely** from removing `hay.map { ... }` from the hot path, and has nothing to do with whether `foldByte`
/// is marked `nonisolated` — in the hot path `foldByte` is called directly, not as a closure passed to
/// `map`, and the isolation annotation has no effect on direct calls. `foldByte` is marked `nonisolated`
/// only so that the function-value conversion of `.map(foldByte)` on the `needlesLower` line passes the type
/// check (see that function's comment); that line runs only once at startup, not on the hot path. Removing
/// `nonisolated` would fail to compile, but would not make the performance here regress.
///
/// **The most important rule of this type: don't extract the port before the newline after the discriminator word has arrived.**
/// tmux's `%output` is cut at its own pace, and the buffer may well hold only
/// `...address already in use 0.0.0.0:130` — the regex would **successfully** extract `130`,
/// a valid, queryable, completely wrong port number, and the user would go and kill an unrelated process with it.
/// If it grows past `maxPending` and still no newline arrives, report "port unknown" rather than making do with a truncated number.
@MainActor
public final class PortConflictDetector {
    /// Discriminator words. Covers Node / Go / Python / Ruby / nginx / Java (`already in use`),
    /// Docker (`already allocated`), and the older Node format that prints only the error code (`EADDRINUSE`).
    /// Stored directly as lowercase — the hot path of `firstNeedleIndex` only needs to lowercase the hay side on the fly,
    /// the three short needle strings are converted once at startup, with no need to recompute on every observe().
    private static let needlesLower: [[UInt8]] = [
        Array("already in use".utf8),
        Array("already allocated".utf8),
        Array("EADDRINUSE".utf8),
    ].map { $0.map(foldByte) }
    /// Tail kept when there is no candidate, enough to catch a discriminator word that was cut in two.
    private static let maxTail = 512
    /// Upper bound for waiting for a newline once a candidate has hit. Past it, judge "port unknown".
    private static let maxPending = 4096

    private var buffers: [String: [UInt8]] = [:]
    private var cooldowns: [String: ContinuousClock.Instant] = [:]
    private let cooldown: Duration
    private let now: () -> ContinuousClock.Instant

    public init(cooldown: Duration = .seconds(30),
                now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.cooldown = cooldown
        self.now = now
    }

    /// Call this only when the pane is really gone — a cold path (at most once per pane lifetime),
    /// `filter` + closure literal here is not subject to the hot-path rule of this type (see the type comment).
    public func forget(pane: String) {
        buffers[pane] = nil
        // The cooldown key of `emit` is "pane#port"; clear by prefix, otherwise when a new
        // process in the same pane takes another port, it would still be suppressed by the cooldown left by this pane's previous error.
        let prefix = "\(pane)#"
        cooldowns = cooldowns.filter { !$0.key.hasPrefix(prefix) }
    }

    public func observe(pane: String, bytes: [UInt8]) -> PortConflictSignal? {
        var buf = buffers[pane] ?? []
        buf.append(contentsOf: bytes)

        guard let hit = Self.firstNeedleIndex(in: buf) else {
            buffers[pane] = Array(buf.suffix(Self.maxTail))
            return nil
        }

        guard let end = buf[hit...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) else {
            // The line isn't finished. **Never** extract the port here.
            if buf.count > Self.maxPending {
                buffers[pane] = []
                // I2 fix: the degraded display line must share the same "walk back to line start"
                // start computation as the normal path, and must not be cut starting at the discriminator word hit. On this branch port is always
                // nil, and the user can only judge by reading the original line — and it was exactly this path that
                // used to cut off the text before the discriminator word (e.g. the part before "already in use" in "Error: listen EADDRINUSE: ").
                let line = Self.stripANSI(Self.text(buf[Self.lineStart(in: buf, before: hit)...]))
                return emit(pane: pane, line: line, port: nil)
            }
            buffers[pane] = buf
            return nil
        }

        let start = Self.lineStart(in: buf, before: hit)
        let line = Self.stripANSI(Self.text(buf[start..<end]))
        buffers[pane] = Array(buf[(end + 1)...].suffix(Self.maxTail))
        return emit(pane: pane, line: line, port: Self.extractPort(from: line))
    }

    /// The cooldown is per `(pane, port)` — when nodemon / air / cargo-watch collide on a port they spit out
    /// the same error every two seconds, and without a cooldown the hint bar would twitch. The unknown-port one is recorded under `(pane, -)`.
    private func emit(pane: String, line: String, port: Int?) -> PortConflictSignal? {
        let key = "\(pane)#\(port.map(String.init) ?? "-")"
        let t = now()
        if let last = cooldowns[key], last.advanced(by: cooldown) > t { return nil }
        cooldowns[key] = t
        return PortConflictSignal(paneID: pane, port: port, line: line)
    }

    private static func text(_ slice: ArraySlice<UInt8>) -> String {
        String(decoding: slice, as: UTF8.self)
    }

    /// From `hit` (the discriminator word's start) look back for the previous newline to return to the start of that line; 0 if not found.
    /// The normal path and the maxPending degraded path share this start computation — both paths display
    /// "the original error line", and if only one walked back to the line start the `line` semantics of the two paths would be inconsistent.
    private static func lineStart(in buf: [UInt8], before hit: Int) -> Int {
        buf[..<hit].lastIndex(where: { $0 == 0x0A || $0 == 0x0D }).map { $0 + 1 } ?? 0
    }

    /// ASCII uppercase to lowercase; non-letters returned as is. Discriminator words and error messages are all ASCII, so this suffices.
    /// `nonisolated`: a pure function that touches no `@MainActor` state; marking it lets it be passed as a first-class function value
    /// to `.map(foldByte)` in `needlesLower` — otherwise Swift 6 would treat it as a
    /// closure type carrying MainActor isolation, which doesn't match the bare signature `.map` wants.
    @inline(__always)
    nonisolated private static func foldByte(_ b: UInt8) -> UInt8 {
        b >= 65 && b <= 90 ? b + 32 : b
    }

    /// Case-insensitive multi-needle scan.
    ///
    /// C1 fix: the original draft (including the "build no temp array" version) first made a lowercase copy of the whole thing with `hay.map { ... }`
    /// — `observe()` recomputes it over the whole accumulated buffer every time, and since this type is
    /// `@MainActor`, the real cost of this `map` is an order of magnitude more than running it in
    /// a non-actor context (principle, cross-module measured numbers and the SwiftTerm comparison in the type comment at the top of this file).
    /// The change: the needle-side lowercase table is computed once at startup in `needlesLower`; the hay side builds no copy,
    /// converting byte by byte as it reads (`foldByte` inlined, and it must be `nonisolated`).
    /// Differential fuzzing over about 45,000 random-split calls (three corpora: never hits / mixed with long candidate lines / extreme candidate
    /// accumulation) showed zero divergence from the old implementation — this change touches only performance, not results.
    private static func firstNeedleIndex(in hay: [UInt8]) -> Int? {
        guard !hay.isEmpty else { return nil }
        var best: Int?
        for n in needlesLower {
            guard n.count <= hay.count else { continue }
            // A global optimum already found can't be improved by this needle hitting at a later position,
            // so finish early — purely a performance prune, doesn't change the semantics of "take the earliest hit position".
            let searchLimit = best.map { Swift.min($0, hay.count - n.count + 1) } ?? (hay.count - n.count + 1)
            for i in 0..<searchLimit {
                var matched = true
                for j in 0..<n.count {
                    if foldByte(hay[i + j]) != n[j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    best = i
                    break
                }
            }
        }
        return best
    }

    /// Strips CSI and OSC. Runs only on the candidate window, not on the hot path.
    public static func stripANSI(_ s: String) -> String {
        var out = ""
        var it = s.makeIterator()
        while let c = it.next() {
            guard c == "\u{1B}" else { out.append(c); continue }
            guard let kind = it.next() else { break }
            if kind == "[" {                       // CSI: consume up to @–~
                while let t = it.next(), !("\u{40}"..."\u{7E}" ~= t) { continue }
            } else if kind == "]" {                // OSC: consume up to BEL or ST (ESC \)
                oscLoop: while let t = it.next() {
                    if t == "\u{07}" { break oscLoop }
                    if t == "\u{1B}" {
                        // ST = ESC followed by '\'. Swallow both characters together so '\' doesn't leak into the output;
                        // the discriminator fixtures only use CSI coloring so far, and no test covers this branch directly,
                        // but swallowing two characters is the only way that won't make later text be mistaken for OSC content.
                        _ = it.next()
                        break oscLoop
                    }
                }
            }
        }
        return out
    }

    /// Ordered patterns, the first hit wins, and the value must fall within 1–65535.
    ///
    /// Built at runtime with `try! Regex(_:)` rather than a regex literal: the bare-slash syntax of literals depends on a
    /// compiler flag, while runtime construction is the same in any configuration, and these patterns are constants,
    /// so a construction failure means the code is wrong; crashing at startup beats giving a wrong answer when the user presses a button.
    private static let patterns: [Regex<AnyRegexOutput>] = [
        #"Bind for \S*?:(\d{1,5}) failed"#,          // Docker
        #"bind\(\) to \S*?:(\d{1,5}) failed"#,       // nginx
        #"EADDRINUSE.*:(\d{1,5})\b"#,                // Node (greedy → takes the last colon-number)
        #"listen tcp \S*:(\d{1,5}):"#,               // Go
        #"\(\s*'[^']*'\s*,\s*(\d{1,5})\s*\)"#,       // Python/uvicorn address tuple
        #"\bport\s+(\d{1,5})\b"#,                    // Puma
    ].map { try! Regex($0) }

    public static func extractPort(from line: String) -> Int? {
        for pattern in patterns {
            guard let m = try? pattern.firstMatch(in: line), m.count > 1,
                  let range = m[1].range,
                  let value = Int(line[range]),
                  (1...65535).contains(value) else { continue }
            return value
        }
        return nil
    }
}
