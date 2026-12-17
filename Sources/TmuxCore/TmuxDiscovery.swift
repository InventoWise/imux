import Foundation

public struct TmuxInstall: Sendable, Equatable {
    public let path: String
    public let version: String
    public init(path: String, version: String) {
        self.path = path
        self.version = version
    }
    public var isSupported: Bool { TmuxDiscovery.isSupported(version: version) }
}

public enum TmuxDiscoveryError: Error, Equatable {
    case notFound
    case versionUnreadable
    /// `tmux -V` did not return within `probeTimeout`.
    case timedOut
}

public enum TmuxDiscovery {
    /// Minimum supported version. pause / per-pane subscription (-A) / extended-keys all appear together in 3.2+; 3.3 is chosen to leave margin.
    public static let minimumVersion = (major: 3, minor: 3)

    /// Upper bound for each probe (login shell path lookup, `tmux -V`). On machines with heavy dotfiles the login shell
    /// takes a few hundred milliseconds; 5 seconds is an order of magnitude of headroom; beyond it the probe counts as failed and we stop waiting.
    static let probeTimeout: Duration = .seconds(5)

    /// Synchronous probe; worst case blocks for about two `probeTimeout`s. On the main thread use `findOffMainThread()`.
    public static func find() throws -> TmuxInstall {
        let path = try resolvePath()
        let version = try readVersion(at: path)
        return TmuxInstall(path: path, version: version)
    }

    /// Run `find()` on a separate thread. Running the login shell synchronously on the MainActor before connecting would leave the UI blank
    /// until it returns; uses `Thread` rather than the cooperative pool, same reason as `runOffPool` of `SystemProcessRunner`:
    /// a blocking body must not occupy a cooperative-pool thread.
    public static func findOffMainThread() async throws -> TmuxInstall {
        try await withCheckedThrowingContinuation { continuation in
            Thread { continuation.resume(with: Result { try find() }) }.start()
        }
    }

    static func resolvePath() throws -> String {
        if let override = ProcessInfo.processInfo.environment["MUX_TMUX_PATH"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        // Go through a login shell to cover all kinds of install locations such as Homebrew / MacPorts / nix.
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        if let found = try? runCapturing(shell, ["-lc", "command -v tmux"]) {
            let trimmed = found.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, FileManager.default.isExecutableFile(atPath: trimmed) {
                return trimmed
            }
        }
        for candidate in ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        throw TmuxDiscoveryError.notFound
    }

    /// Run `readVersion` on a separate thread; returns nil if it cannot be read (timeout, output does not look like a version).
    public static func readVersionOffMainThread(at path: String) async -> String? {
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: try? readVersion(at: path)) }.start()
        }
    }

    public static func readVersion(at path: String) throws -> String {
        let raw = try runCapturing(path, ["-V"]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Form: "tmux 3.6a"
        guard let v = raw.split(separator: " ").last, !v.isEmpty else {
            throw TmuxDiscoveryError.versionUnreadable
        }
        return String(v)
    }

    public static func isSupported(version: String) -> Bool {
        let parts = version.split(separator: ".")
        guard let major = Int(parts.first ?? "") else { return false }
        // The minor version may carry a letter suffix ("6a"); take only the leading digits.
        let minorDigits = String(parts.count > 1 ? parts[1] : "0").prefix { $0.isNumber }
        let minor = Int(minorDigits) ?? 0
        if major != minimumVersion.major { return major > minimumVersion.major }
        return minor >= minimumVersion.minor
    }

    /// Time-bounded: when the login shell's dotfiles start a background job that holds stdout, the old approach would wait for
    /// that job to exit (measured: `sh -c "sleep 3 & echo out"` was dragged for 3.08 seconds), see `BoundedSubprocess`.
    static func runCapturing(_ executable: String, _ arguments: [String]) throws -> String {
        guard let output = try BoundedSubprocess.capture(executable, arguments,
                                                         timeout: probeTimeout) else {
            throw TmuxDiscoveryError.timedOut
        }
        return output
    }
}
