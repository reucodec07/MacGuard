import Foundation

/// Maps bundle identifiers to installed .app bundles.
///
/// The old code resolved every login item by re-scanning /Applications and re-reading every
/// Info.plist *per item, on the main thread* (hundreds of items × hundreds of apps). This builds the
/// index once, off the main thread, and answers lookups from memory.
struct AppIndex {
    private(set) var byBundleID: [String: URL] = [:]   // lower-cased bundle id
    private(set) var byName: [String: URL] = [:]       // lower-cased name, spaces removed

    var count: Int { byBundleID.count }

    static var standardDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            home.appendingPathComponent("Applications"),
        ]
    }

    /// Scans each directory and, one level down, vendor sub-folders such as /Applications/Utilities.
    static func build(directories: [URL] = AppIndex.standardDirectories,
                      fileManager fm: FileManager = .default) -> AppIndex {
        var index = AppIndex()
        for dir in directories {
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for child in children {
                if child.pathExtension == "app" {
                    index.add(app: child)
                } else if (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                          let nested = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
                    for app in nested where app.pathExtension == "app" { index.add(app: app) }
                }
            }
        }
        return index
    }

    mutating func add(app: URL) {
        let name = app.deletingPathExtension().lastPathComponent.lowercased().replacingOccurrences(of: " ", with: "")
        if byName[name] == nil { byName[name] = app }

        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let bundleID = dict["CFBundleIdentifier"] as? String, !bundleID.isEmpty else { return }
        let key = bundleID.lowercased()
        if byBundleID[key] == nil { byBundleID[key] = app }
    }

    private static let genericSegments: Set<String> = [
        "com", "org", "net", "apple", "helper", "agent", "daemon", "launcher", "service",
        "updater", "update", "login", "loginitem", "mac", "macos", "desktop", "client", "app",
    ]

    /// Exact bundle-id match, then the longest *parent* identifier (helpers are usually named
    /// `<app id>.helper`), then — conservatively — an app whose name equals a distinctive segment.
    func lookup(identifier rawIdentifier: String) -> URL? {
        let identifier = BTMParser.stripIdentifierPrefix(rawIdentifier).lowercased()
        guard !identifier.isEmpty else { return nil }
        if let exact = byBundleID[identifier] { return exact }

        var parts = identifier.split(separator: ".").map(String.init)
        while parts.count > 2 {
            parts.removeLast()
            if let parent = byBundleID[parts.joined(separator: ".")] { return parent }
        }

        for segment in identifier.split(separator: ".").map(String.init)
        where segment.count >= 4 && !AppIndex.genericSegments.contains(segment) {
            if let app = byName[segment] { return app }
        }
        return nil
    }

    /// The outermost `.app` containing `path` (so a helper inside Foo.app resolves to Foo.app).
    static func enclosingApp(forPath path: String) -> URL? {
        var built = ""
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            built += "/" + component
            if component.hasSuffix(".app") { return URL(fileURLWithPath: built) }
        }
        return nil
    }
}
