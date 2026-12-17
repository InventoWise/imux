import Foundation
import TmuxCore

let arguments = Array(CommandLine.arguments.dropFirst())

func usage() -> Never {
    print("""
    imux-spike — Phase 0 protocol spike

      imux-spike doctor              check tmux availability and version
      imux-spike attach <session>    interactively attach to a session on the default server
      imux-spike soak --minutes N    continuous output load (sampled by scripts/soak.sh)
      imux-spike capture-procs …   capture a process-table fixture (see scripts/capture-proc-fixtures.sh)
    """)
    exit(1)
}

guard let command = arguments.first else { usage() }

switch command {
case "doctor":
    let install = try TmuxDiscovery.find()
    print("tmux \(install.version) at \(install.path)")
    print(install.isSupported
          ? "version meets the minimum requirement (\(TmuxDiscovery.minimumVersion.major).\(TmuxDiscovery.minimumVersion.minor))"
          : "version too old, minimum required is 3.3")
    exit(install.isSupported ? 0 : 1)

case "attach":
    guard arguments.count >= 2 else { usage() }
    try await GateRunner.attach(sessionName: arguments[1])

case "capture-procs":
    try CaptureProcs.run(Array(arguments.dropFirst()))

case "soak":
    let minutes = arguments.firstIndex(of: "--minutes").flatMap { index -> Int? in
        index + 1 < arguments.count ? Int(arguments[index + 1]) : nil
    } ?? 30
    // SIGTERM / SIGINT become cancellation, so soak finishes normally instead of being killed by the default action and leaving an orphan server.
    let soak = Task { try await GateRunner.soak(minutes: minutes) }
    let termination = GateRunner.cancelOnTermination(soak)
    do {
        try await soak.value
    } catch is CancellationError {
        // Cancelled at an await such as the handshake: soak's defer has already cleaned up.
    }
    withExtendedLifetime(termination) {}

default:
    usage()
}
