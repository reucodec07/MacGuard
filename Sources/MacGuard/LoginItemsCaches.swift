import Foundation

/// Centralized TTL-bound cache actor to reduce repetitive I/O across overlapping/burst refreshes.
actor LoginItemsCaches {
    static let shared = LoginItemsCaches()

    private var systemLabels: Set<String> = []
    private var systemTimestamp: Date = Date.distantPast

    private var appCache: [String: URL] = [:]
    private var appTimestamp: Date = Date.distantPast

    private var appIndex = AppIndex()
    private var appIndexTimestamp: Date = Date.distantPast

    /// Fetches the system state domain cache, internally managing a strict 2s TTL.
    func getSystemCache() async -> Set<String> {
        if Date().timeIntervalSince(systemTimestamp) < 2.0 {
            return systemLabels
        }
        let fresh = await SystemDomainStateCache.build()
        systemLabels = fresh
        systemTimestamp = Date()
        return fresh
    }

    /// Bundle-id → .app index. Built once on a background thread and reused for two minutes.
    func getAppIndex() async -> AppIndex {
        if appIndex.count > 0, Date().timeIntervalSince(appIndexTimestamp) < 120 {
            return appIndex
        }
        let built = await Task.detached(priority: .utility) { AppIndex.build() }.value
        appIndex = built
        appIndexTimestamp = Date()
        return built
    }

    private var classicItems: [LoginItem]? = []
    private var classicTimestamp: Date = Date.distantPast

    /// "Open at Login" apps are fetched through System Events (a second or so, and permission-gated), so
    /// background refreshes reuse a ≤15 s old answer. Anything the user asks for explicitly bypasses it.
    /// `nil` = the list could not be read (System Events unavailable / not allowed).
    func getClassicLoginItems(useCache: Bool, fetch: @Sendable () async -> [LoginItem]?) async -> [LoginItem]? {
        if useCache, Date().timeIntervalSince(classicTimestamp) < 15 { return classicItems }
        let fresh = await fetch()
        classicItems = fresh
        classicTimestamp = Date()
        return fresh
    }

    func invalidateClassicLoginItems() { classicTimestamp = .distantPast }

    /// Fetches the base app URL mapping pool. Handled merging explicitly after sweeps.
    func getAppCache() -> [String: URL] {
        return appCache // Caches grow monolithically; logic determines updates dynamically
    }

    /// Merges missing URLs back to maintain an O(1) App lookup dictionary.
    func updateAppCache(_ newCache: [String: URL]) {
        appCache.merge(newCache) { _, new in new }
        appTimestamp = Date()
    }
}
