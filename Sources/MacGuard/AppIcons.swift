import AppKit

/// Real application icons for lists (processes, installed apps). Main-thread only (it is called from
/// SwiftUI bodies); icons are cached per .app path so scrolling and the 2 s refresh don't re-ask
/// LaunchServices.
enum AppIconCache {
    private static var cache: [String: NSImage] = [:]

    static func icon(forFile path: String) -> NSImage {
        if let hit = cache[path] { return hit }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache[path] = image
        return image
    }

    /// The icon of the app a process belongs to (helpers resolve to their parent app), or nil for plain
    /// command-line tools and system daemons — callers fall back to a letter badge.
    static func icon(forProcessPath path: String) -> NSImage? {
        guard let app = AppIndex.enclosingApp(forPath: path) else { return nil }
        return icon(forFile: app.path)
    }
}
