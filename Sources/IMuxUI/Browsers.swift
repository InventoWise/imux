import AppKit
import UniformTypeIdentifiers

/// The browsers on this computer that can open web pages (for the right-click menu of a URL in the terminal; owner decision, 2026-10-26).
struct Browser: Equatable {
    let name: String
    let appURL: URL
    let isDefault: Bool
}

enum Browsers {
    /// Only http / https are accepted: `file:` and custom schemes can directly launch local programs.
    static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    /// Browsers that can open this URL: the default browser first, the rest by name.
    ///
    /// Not all http handlers registered with LaunchServices are browsers (measured on this machine on 10-26: Parallels, ChatGPT, Folx, iTerm,
    /// helper programs embedded in Atlas, and Chrome for Testing in the puppeteer / playwright cache), so filter again (`looksLikeBrowser`):
    /// it must also open HTML files, its http registration must not be Alternate / None (iTerm is Alternate), it must not be embedded in another app,
    /// and it must not be in a hidden / cache directory. The default browser is kept unconditionally.
    static func installed(for url: URL, workspace: NSWorkspace = .shared) -> [Browser] {
        let defaultApp = workspace.urlForApplication(toOpen: url)?.standardizedFileURL
        let htmlOpeners = Set(workspace.urlsForApplications(toOpen: .html).map(\.standardizedFileURL.path))
        let candidates = workspace.urlsForApplications(toOpen: url).filter { app in
            app.standardizedFileURL == defaultApp
                || (htmlOpeners.contains(app.standardizedFileURL.path) && looksLikeBrowser(app.path, httpRank: httpRank(app)))
        }
        return list(apps: candidates, defaultApp: defaultApp,
                    bundleID: { Bundle(url: $0)?.bundleIdentifier },
                    name: { FileManager.default.displayName(atPath: $0.path) })
    }

    /// Rules on the path and the http registration rank (a pure function).
    static func looksLikeBrowser(_ path: String, httpRank: String?) -> Bool {
        if let rank = httpRank, rank == "Alternate" || rank == "None" { return false }
        if path.contains(".app/Contents/") { return false }               // helper programs embedded in another app
        if path.contains("/Library/Caches/") { return false }
        let components = (path as NSString).pathComponents
        return !components.contains { $0.hasPrefix(".") && $0.count > 1 }  // things like ~/.cache/puppeteer
    }

    /// The `LSHandlerRank` an app registers for http in its Info.plist; not written = nil.
    private static func httpRank(_ app: URL) -> String? {
        let types = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        return types.first { ($0["CFBundleURLSchemes"] as? [String])?.contains("http") == true }?["LSHandlerRank"] as? String
    }

    /// The pure-function part: dedupe, sort, mark the default.
    static func list(apps: [URL], defaultApp: URL?, bundleID: (URL) -> String?, name: (URL) -> String) -> [Browser] {
        var byID: [String: URL] = [:]
        var order: [String] = []
        for app in apps.map(\.standardizedFileURL) {
            let id = bundleID(app) ?? app.path
            if let existing = byID[id] {
                if !existing.path.hasPrefix("/Applications/") && app.path.hasPrefix("/Applications/") { byID[id] = app }
            } else {
                byID[id] = app
                order.append(id)
            }
        }
        let defaultID = defaultApp.map { bundleID($0) ?? $0.path }
        let browsers = order.compactMap { id in byID[id].map { app in
            Browser(name: (name(app) as NSString).deletingPathExtension, appURL: app, isDefault: id == defaultID)
        } }
        return browsers.sorted { a, b in
            a.isDefault != b.isDefault ? a.isDefault : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func open(_ url: URL, with browser: Browser) {
        NSWorkspace.shared.open([url], withApplicationAt: browser.appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    /// The app icon in the menu (16pt); when the app is gone (a fake path in tests), fall back to the SF Symbol of `icon`.
    static func iconIfAvailable(_ browser: Browser) -> NSImage? {
        FileManager.default.fileExists(atPath: browser.appURL.path) ? icon(browser) : nil
    }

    static func icon(_ browser: Browser) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: browser.appURL.path)
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
