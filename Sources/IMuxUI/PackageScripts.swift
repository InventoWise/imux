import Foundation

/// The `scripts` of a directory's package.json: the "package.json" submenu in the terminal area, the file browser and the sidebar context menu.
///
/// Read synchronously when the menu pops up: it is just a small file, no caching, no watching (add it once there is evidence of lag).
/// If the file is missing, is not valid JSON, or has no scripts, the whole item does not appear and no error is reported: most directories have no package.json anyway.
/// Does not look in parent directories and does not recurse into monorepo subpackages.
struct PackageScripts: Equatable {
    struct Script: Equatable {
        let name: String
        let body: String
    }

    enum Runner: String {
        case pnpm, yarn, bun, npm
    }

    /// How many entries the submenu lists at most: more would fill a whole screen.
    static let menuLimit = 30
    /// Maximum characters of the script body shown in a menu item (middle-truncated, same as "Command history").
    static let bodyTitleLength = 48

    let directory: String
    let runner: Runner
    /// Keep the order in package.json: authors usually put the common ones such as dev / build first.
    let scripts: [Script]

    static func load(directory: String) -> PackageScripts? {
        let base = URL(fileURLWithPath: directory)
        guard let data = try? Data(contentsOf: base.appendingPathComponent("package.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let table = root["scripts"] as? [String: Any],
              let order = PackageJSONKeys.scriptKeys(in: data) else { return nil }
        var seen = Set<String>()
        let scripts = order.compactMap { name -> Script? in
            guard seen.insert(name).inserted, let body = table[name] as? String else { return nil }
            return Script(name: name, body: body)
        }
        guard !scripts.isEmpty else { return nil }
        let exists = { (name: String) in FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path) }
        return PackageScripts(directory: directory,
                              runner: runner(packageManager: root["packageManager"] as? String, exists: exists),
                              scripts: scripts)
    }

    /// `packageManager` (corepack's `pnpm@9.1.0`) takes priority, then the lock file; if neither, npm.
    static func runner(packageManager: String?, exists: (String) -> Bool) -> Runner {
        if let name = packageManager?.split(separator: "@").first, let runner = Runner(rawValue: String(name)) {
            return runner
        }
        if exists("pnpm-lock.yaml") { return .pnpm }
        if exists("yarn.lock") { return .yarn }
        if exists("bun.lockb") || exists("bun.lock") { return .bun }
        return .npm
    }

    /// Always write `run`: names like `yarn test` or `pnpm install` collide with the package manager's own subcommands, `run` does not.
    func command(_ script: Script) -> String {
        "\(runner.rawValue) run \(FileCommands.quote(script.name))"
    }

    /// The "package.json" submenu. `run` receives the full command (`pnpm run dev`); which directory and which pane it runs in is up to the caller.
    /// When the pane is busy, a gray line at the top says who holds it and what clicking will do; entries that cannot run before exit (`.blocked`) are grayed out as a group (`ScriptRunPolicy`).
    /// "Stop X (Ctrl-C)" is not here but in the parent menu (`OverlayCoordinator.stopItem`): a program not started by a script must be stoppable too (owner decision, 2026-11-01).
    func menuItem(decision: ScriptRunPolicy.Decision = .run, run: @escaping (String) -> Void) -> BlockMenuItem {
        var items: [BlockMenuItem] = []
        var enabled = true
        switch decision {
        case .run: break
        case .confirmStop(let running):
            items += [BlockMenuItem(title: L10n.tr("\(running) is running here and will be stopped first", comment: "package.json scripts menu, busy pane"),
                                    enabled: false, action: {}), .separator]
        case .blocked(let running):
            enabled = false
            items += [BlockMenuItem(title: L10n.tr("\(running) is running here. Quit it to run a script", comment: "package.json scripts menu, busy pane"),
                                    enabled: false, action: {}), .separator]
        }
        items += scripts.prefix(Self.menuLimit).map { script in
            BlockMenuItem(title: Self.title(script), enabled: enabled) { run(command(script)) }
        }
        let rest = scripts.count - Self.menuLimit
        if rest > 0 {
            items.append(BlockMenuItem(title: L10n.tr("\(String(rest)) more…", comment: "package.json scripts menu, truncated"),
                                       enabled: false, action: {}))
        }
        return BlockMenuItem(title: "package.json", icon: "shippingbox", submenu: items)
    }

    /// Name first, body after: the same `dev` runs different things in different projects, and a glance at the body shows what a click will do.
    static func title(_ script: Script) -> String {
        let line = SessionHistory.singleLine(script.body)
        let body = line.count > bodyTitleLength
            ? String(line.prefix((bodyTitleLength - 1) / 2)) + "…" + String(line.suffix(bodyTitleLength / 2))
            : line
        return body.isEmpty ? script.name : "\(script.name)  —  \(body)"
    }
}

/// Only to get the key order of `scripts`: the dictionary `JSONSerialization` gives has no order.
/// Validity was already judged by `JSONSerialization`; this only walks the structure and does not revalidate.
enum PackageJSONKeys {
    static func scriptKeys(in data: Data) -> [String]? {
        var scanner = Scanner(bytes: [UInt8](data))
        guard scanner.consume(UInt8(ascii: "{")) else { return nil }
        while let key = scanner.nextKey() {
            if key == "scripts" {
                guard scanner.consume(UInt8(ascii: "{")) else { return nil }
                var keys: [String] = []
                while let name = scanner.nextKey() {
                    keys.append(name)
                    scanner.skipValue()
                }
                return keys
            }
            scanner.skipValue()
        }
        return nil
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        mutating func consume(_ byte: UInt8) -> Bool {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        /// The next key in the object (eats the preceding `,` and the following `:`); returns nil at `}` or on error.
        mutating func nextKey() -> String? {
            _ = consume(UInt8(ascii: ","))
            skipWhitespace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return nil }
            let start = index
            skipString()
            // Escapes (`\"`, `é`) are decoded by JSONSerialization, not reimplemented here.
            guard let key = try? JSONSerialization.jsonObject(with: Data(bytes[start..<index]),
                                                              options: .fragmentsAllowed) as? String,
                  consume(UInt8(ascii: ":")) else { return nil }
            return key
        }

        /// Walk from the opening `"` to just past the closing `"`.
        mutating func skipString() {
            index += 1
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\\"): index += 2
                case UInt8(ascii: "\""): index += 1; return
                default: index += 1
                }
            }
        }

        mutating func skipValue() {
            skipWhitespace()
            guard index < bytes.count else { return }
            switch bytes[index] {
            case UInt8(ascii: "\""):
                skipString()
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                var depth = 0
                while index < bytes.count {
                    switch bytes[index] {
                    case UInt8(ascii: "\""): skipString(); continue
                    case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                    case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
                    default: break
                    }
                    index += 1
                    if depth == 0 { return }
                }
            default:
                // Numbers, true / false / null: walk to the next delimiter.
                while index < bytes.count, ![UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]")].contains(bytes[index]) {
                    index += 1
                }
            }
        }
    }
}
