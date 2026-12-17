import Foundation

/// Docker port-forwarding process recognition and `docker ps` parsing.
///
/// Why it needs separate recognition: **killing Docker's forwarding process is wrong** — it isn't your service,
/// it is Docker itself, and killing it disturbs the whole of Docker. Operations on this path must be replaced entirely with
/// `docker stop <container>`.
public enum DockerOutput {
    public static let proxyCommands: Set<String> = [
        "com.docker.backend", "docker-proxy", "vpnkit", "com.docker.vpnkit",
    ]

    public static func isDockerProxy(_ commandName: String) -> Bool {
        proxyCommands.contains(commandName)
    }

    /// Candidate install locations of the docker CLI, in priority order.
    ///
    /// **Do not hardcode a single path.** It used to be hardcoded as `/usr/local/bin/docker` (where Docker
    /// Desktop lives on Intel), while Homebrew on Apple Silicon and colima
    /// install `/opt/homebrew/bin/docker` — on such machines `process.run()` simply
    /// throws, `exitCode == -1`, and `docker(port:)` then **always** returns
    /// `.dockerButUnreachable`. That is not an edge case; it is the default behavior on those machines.
    ///
    /// Don't use the login-shell `command -v` approach of `TmuxDiscovery.resolvePath()`:
    /// it needs a separate `/bin/sh -lc`, which runs head-on into the
    /// "no shell wrapping" contract stated by `ProcessRunner` (see that protocol's docs). Probing the filesystem by a fixed candidate table
    /// can't find a docker in a custom PATH, but it introduces no shell, doesn't violate the contract,
    /// and needs no extra process.
    public static let executableCandidates = [
        "/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/usr/bin/docker",
    ]

    /// - Parameter isExecutable: injection point kept only for tests; production uses the filesystem.
    /// - Returns: the first candidate that really exists; if there is none, returns the first candidate so that
    ///   `docker(port:)` still gets `exitCode == -1` and honestly reports "couldn't launch" —
    ///   it should not invent a "docker is not installed" conclusion itself.
    public static func resolvedExecutablePath(
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String {
        executableCandidates.first(where: isExecutable) ?? executableCandidates[0]
    }

    /// Input is the output of `--format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Ports}}'`.
    /// TAB-separated rather than spaces: image names and port strings can both contain spaces.
    public static func parse(_ text: String) -> [DockerContainer] {
        text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count >= 4, !f[0].isEmpty else { return nil }
            return DockerContainer(id: String(f[0]), name: String(f[1]),
                                   image: String(f[2]), ports: String(f[3]))
        }
    }
}
