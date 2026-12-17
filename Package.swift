// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "iMux",
    // Localization (spec 2026-10-16-imux-localization-design): development language is English; unsupported system languages fall back to English.
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TmuxCore", targets: ["TmuxCore"]),
        .library(name: "TmuxRender", targets: ["TmuxRender"]),
        .library(name: "IMuxUI", targets: ["IMuxUI"]),
        .executable(name: "imux", targets: ["IMuxApp"]),
        .executable(name: "imux-spike", targets: ["IMuxSpikeCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.17.0"),  // 1.17: OSC 133 semantic prompt API (command status bands)
        // In-app updates (spec 2026-10-16-imux-in-app-update). Used only by IMuxUpdater; IMuxUI and the tests don't link it.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.0"),
    ],
    targets: [
        .target(name: "TmuxCore"),
        .target(
            name: "TmuxRender",
            dependencies: ["TmuxCore", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        // Port forensics. Depends only on Foundation — it does not *depend* on TmuxCore, nor on SwiftUI.
        // (That is not "knows nothing about tmux": `ProcessTree.isTmuxServer` hardcodes the `tmux`
        // executable name, and `PortConflictSignal.paneID` is tmux vocabulary. What holds is the
        // dependency boundary, not conceptual ignorance.) The attribution step (parent chain → pane_pid)
        // stays in IMuxUI, because only there are both the process tree and the tmux snapshot visible.
        .target(name: "PortForensics", exclude: ["Localization"], resources: [.process("Resources")]),
        // Command book: rules and file format for process table → command entries. Depends only on Foundation;
        // the macOS libproc probe lives in the same target behind conditional compilation (same role as PortForensics).
        // The string catalog `Localization/Localizable.xcstrings` is the single source; command-line `swift build`
        // doesn't compile it, so scripts/compile-strings.sh precompiles it into Resources/<lang>.lproj (spec §4).
        .target(name: "CommandBook", exclude: ["Localization"], resources: [.process("Resources")]),
        // Shared test teardown (depended on only by test targets). Teardown must trust the process table,
        // not tmux's replies; see the type comment on `TmuxSocketReaper` for why.
        // It depends on TestShellIsolation not to call it: being linked into the test bundle is enough.
        .target(name: "TmuxTestSupport", dependencies: ["TestShellIsolation"]),
        // As soon as the test process loads, ZDOTDIR is pointed at an empty temp directory, so shells started by
        // tests never write the developer's ~/.zsh_history. It needs a load-time constructor, hence C (see the source).
        .target(name: "TestShellIsolation"),
        // GUI logic lives in a library rather than the executable target, so headless tests can drive it.
        .target(
            name: "IMuxUI",
            dependencies: ["TmuxCore", "TmuxRender", "PortForensics", "CommandBook",
                           .product(name: "SwiftTerm", package: "SwiftTerm")],
            exclude: ["Localization"],
            resources: [.process("Resources")]
        ),
        // Sparkle adapter: connects `AppUpdateDriver` (a protocol in IMuxUI) to Sparkle. It is a separate target
        // so IMuxUI and IMuxUITests don't link Sparkle — settings, menus and policy stay testable in IMuxUI.
        .target(name: "IMuxUpdater",
                dependencies: ["IMuxUI", .product(name: "Sparkle", package: "Sparkle")]),
        // A very thin entry point; only `main`.
        .executableTarget(name: "IMuxApp", dependencies: ["IMuxUI", "IMuxUpdater"]),
        .executableTarget(name: "IMuxSpikeCLI", dependencies: ["TmuxCore", "TmuxRender", "CommandBook"]),
        .testTarget(
            name: "TmuxCoreTests",
            dependencies: ["TmuxCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "TmuxIntegrationTests",
            dependencies: ["TmuxCore", "TmuxRender", "TmuxTestSupport"]
        ),
        // "PortForensics" is listed explicitly instead of relying on transitive visibility through IMuxUI:
        // `PortAttributionTests.swift` does `import PortForensics` directly. Transitive visibility compiles
        // today but is not behavior SwiftPM guarantees (explicit module builds tighten it), so the
        // dependency is pinned explicitly.
        .testTarget(name: "IMuxUITests",
                   dependencies: ["IMuxUI", "TmuxCore", "TmuxRender", "PortForensics",
                                  "CommandBook", "TmuxTestSupport"]),
        .testTarget(
            name: "PortForensicsTests",
            dependencies: ["PortForensics"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "CommandBookTests", dependencies: ["CommandBook"],
                    resources: [.copy("Fixtures")]),
    ]
)
