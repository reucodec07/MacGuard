import Foundation
import AppKit
import Darwin

// The model types (CleanupCategory, SafetyLevel, CleanupItem), the rule engine and the AI-merge
// safety clamps live in Logic/ so they can be unit-tested; this file is the macOS-facing engine.

class CleanupEngine: ObservableObject {
    /// Shared so staging survives switching tabs (the analyzer it works from is shared too).
    static let shared = CleanupEngine()

    @Published var suggestions:   [CleanupItem] = []
    @Published var staged:        [CleanupItem] = []
    @Published var isAnalysing    = false
    @Published var isAIEnhancing  = false   // second phase — AI review in progress
    @Published var aiSummary:     String?   // Haiku's one-line overview
    /// Notes about the scan itself (apps that must be quit, missing Full Disk Access).
    @Published var scanNotice:    String?
    @Published var isDeleting     = false
    @Published var deleteResult:  String?
    /// True once something was actually removed since the last analysis (the disk view then rescans).
    @Published var itemsRemoved   = false

    private let ai = AICleanupAnalyser()
    private var analysisGeneration = 0      // main-thread only; guards against stale results

    // MARK: — Analyse a scanned folder tree for cleanup opportunities
    // Phase 1: rule engine (fast, no network)
    // Phase 2: AI review (async, falls back silently on failure)

    func analyse(rootURL: URL, allItems: [DiskItem], apiKey: String? = nil) {
        analysisGeneration += 1
        let generation = analysisGeneration

        isAnalysing   = true
        itemsRemoved  = false
        isAIEnhancing = false
        aiSummary     = nil
        scanNotice    = nil
        suggestions   = []
        staged        = []

        // Which apps are running right now (used to avoid auto-staging a live app's container).
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })

        // @MainActor: this class is not actor-isolated, and every @Published write below must be on main.
        Task { @MainActor [weak self] in
            let outcome = await CleanupEngine.scan(allItems: allItems, runningBundleIDs: running)
            let sorted = outcome.items
            guard let self = self, generation == self.analysisGeneration else { return }
            self.scanNotice = outcome.notices.isEmpty ? nil : outcome.notices.joined(separator: "\n")

            // Phase 1 complete — show results immediately
            self.suggestions = sorted
            self.staged      = sorted.filter { $0.safety == .safe }
            self.isAnalysing = false

            // Phase 2 — optional AI review. Send at most 30 items to stay within token limits.
            guard let key = apiKey, !key.isEmpty, !sorted.isEmpty else { return }
            let itemsForAI = Array(sorted.prefix(30))
            let safetyBefore = Dictionary(uniqueKeysWithValues: sorted.map { ($0.url.path, $0.safety) })

            self.isAIEnhancing = true
            self.ai.enhance(items: itemsForAI, rootURL: rootURL, apiKey: key) { [weak self] enhanced, summary in
                guard let self = self, generation == self.analysisGeneration else { return }
                let aiPaths   = Set(itemsForAI.map { $0.url.path })
                let untouched = sorted.filter { !aiPaths.contains($0.url.path) }
                let merged    = (untouched + enhanced).sorted {
                    if $0.safety != $1.safety { return $0.safety < $1.safety }
                    return $0.size > $1.size
                }
                self.suggestions   = merged
                // Keep what the user has staged/unstaged in the meantime; only *drop* items the AI
                // made more cautious. (The old code reset staging to "all safe" when the reply landed.)
                let stagedNow = Set(self.staged.map { $0.url.path })
                self.staged = merged.filter { item in
                    stagedNow.contains(item.url.path) && item.safety <= (safetyBefore[item.url.path] ?? item.safety)
                }
                self.aiSummary     = summary
                self.isAIEnhancing = false
            }
        }
    }

    // MARK: — Rule engine driver (runs off the main thread)

    private static func lastAccessedDays(_ url: URL) -> Int? {
        guard let vals = try? url.resourceValues(forKeys: [.contentAccessDateKey]),
              let date = vals.contentAccessDate else { return nil }
        let days = Calendar.current.dateComponents([.day], from: date, to: Date()).day ?? 0
        return max(0, days)
    }

    private static func makeItem(url: URL, size: Int64, category: CleanupCategory,
                                             safety: SafetyLevel, reason: String,
                                             running: Set<String>, displayName: String? = nil) -> CleanupItem {
        let path = url.path
        let name = url.lastPathComponent.lowercased()
        let accessed = lastAccessedDays(url)
        // Caches and containers are named after the app's bundle id: a running app is using them right now.
        let runningLower = Set(running.map { $0.lowercased() })
        let containerRunning = (path.contains("/Containers/") || path.contains("/Library/Caches/")) && runningLower.contains(name)
        let confidence = CleanupRules.confidence(
            path: path, lowerName: name, ext: url.pathExtension.lowercased(),
            category: category, safety: safety, lastAccessedDays: accessed,
            containerIsRunning: containerRunning)
        return CleanupItem(url: url, name: displayName ?? url.lastPathComponent, size: size, category: category,
                           safety: safety, reason: reason, confidence: confidence, lastAccessedDays: accessed)
    }

    struct ScanOutcome {
        var items: [CleanupItem]
        /// Things the user should know about the scan itself ("quit Chrome to include its cookies").
        var notices: [String]
    }

    static func scanForSuggestions(allItems: [DiskItem], runningBundleIDs: Set<String>,
                                   includeKnownJunkLocations: Bool = true) async -> [CleanupItem] {
        await scan(allItems: allItems, runningBundleIDs: runningBundleIDs,
                   includeKnownJunkLocations: includeKnownJunkLocations).items
    }

    private static func daysSinceModified(_ path: String) -> Int? {
        guard let date = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return nil }
        return max(0, Calendar.current.dateComponents([.day], from: date, to: Date()).day ?? 0)
    }

    static func scan(allItems: [DiskItem], runningBundleIDs: Set<String>,
                     includeKnownJunkLocations: Bool = true) async -> ScanOutcome {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var found: [CleanupItem] = []
        var seen = Set<String>()
        var notices: [String] = []

        // 1. Classify what the disk scan already found
        for item in allItems where !item.isPending && item.size > 0 {
            let path = item.url.path
            guard UninstallSafety.isSafeDeletionTarget(path, home: home),
                  let c = CleanupRules.classify(path: path, lowerName: item.name.lowercased(),
                                                ext: item.url.pathExtension.lowercased(), size: item.size,
                                                sizeLabel: item.sizeLabel, home: home) else { continue }
            found.append(makeItem(url: item.url, size: item.size, category: c.category, safety: c.safety,
                                  reason: c.reason, running: runningBundleIDs))
            seen.insert(path)
        }

        // 2. The junk catalog: caches, logs, cookies, build products, old installers … (no folder scan needed)
        if includeKnownJunkLocations {
            let runningLower = Set(runningBundleIDs.map { $0.lowercased() })
            var blockedApps: [String] = []
            var pending: [(JunkCandidate, URL)] = []

            for target in JunkCatalog.targets(home: home) {
                let candidates = JunkCatalog.candidates(
                    for: target, home: home,
                    list: { try? fm.contentsOfDirectory(atPath: $0) },
                    exists: { FileProbe.lstatInfo($0).exists },
                    isDirectory: { FileProbe.isRealDirectory($0) },
                    ageDays: { daysSinceModified($0) })
                guard !candidates.isEmpty else { continue }

                // An app that is running has its cache / cookie database open: leave those alone and say why.
                if target.appBundleIDs.contains(where: { runningLower.contains($0.lowercased()) }) {
                    if let name = target.appName, !blockedApps.contains(name) { blockedApps.append(name) }
                    continue
                }
                for c in candidates where !seen.contains(c.path) { pending.append((c, URL(fileURLWithPath: c.path))) }
            }

            // Size in bounded parallel batches (ProcessRunner also caps concurrent `du`s).
            var index = 0
            while index < pending.count {
                let batch = Array(pending[index..<min(index + 8, pending.count)])
                index += 8
                let sized = await withTaskGroup(of: (Int, Int64).self, returning: [(Int, Int64)].self) { group in
                    for (offset, entry) in batch.enumerated() {
                        group.addTask { (offset, await FileProbe.size(of: entry.1.path)) }
                    }
                    var out: [(Int, Int64)] = []
                    for await entry in group { out.append(entry) }
                    return out
                }
                for (offset, size) in sized {
                    let (candidate, url) = batch[offset]
                    guard size >= candidate.target.minSize, size > 0, !seen.contains(candidate.path) else { continue }
                    found.append(makeItem(url: url, size: size, category: candidate.target.category,
                                          safety: candidate.safety, reason: candidate.reason,
                                          running: runningBundleIDs, displayName: candidate.title))
                    seen.insert(candidate.path)
                }
            }

            if !blockedApps.isEmpty {
                notices.append("Quit \(blockedApps.joined(separator: ", ")) to include \(blockedApps.count == 1 ? "its" : "their") cache and cookie files — they are in use right now.")
            }
            if FileProbe.hasFullDiskAccess() == false {
                notices.append("Full Disk Access is off, so macOS hides Safari's cookies, Mail downloads and some app data. Turn it on in System Settings ▸ Privacy & Security to include them.")
            }
        }

        let sorted = found.sorted {
            if $0.safety != $1.safety { return $0.safety < $1.safety }
            return $0.size > $1.size
        }
        return ScanOutcome(items: sorted, notices: notices)
    }

    // MARK: — Staging

    func stage(_ item: CleanupItem) {
        guard !staged.contains(item) else { return }
        staged.append(item)
    }

    func unstage(_ item: CleanupItem) {
        staged.removeAll { $0.id == item.id }
    }

    func toggleStage(_ item: CleanupItem) {
        staged.contains(item) ? unstage(item) : stage(item)
    }

    func stageAll(safety: SafetyLevel) {
        let toAdd = suggestions.filter { $0.safety == safety && !staged.contains($0) }
        staged.append(contentsOf: toAdd)
    }

    func unstageAll() { staged = [] }

    // MARK: — Computed staging stats

    var stagedSize:        Int64  { staged.reduce(0) { $0 + $1.size } }
    var stagedSizeLabel:   String { ByteFormat.string(stagedSize) }
    var stagedSafeCount:   Int    { staged.filter { $0.safety == .safe    }.count }
    var stagedCautionCount: Int   { staged.filter { $0.safety == .caution }.count }
    var stagedReviewCount: Int    { staged.filter { $0.safety == .review  }.count }

    // Worst safety level in the current staged set
    var overallSafety: SafetyLevel {
        if stagedReviewCount  > 0 { return .review  }
        if stagedCautionCount > 0 { return .caution }
        return .safe
    }

    // MARK: — Computed: items eligible for permanent delete
    var permanentDeleteEligible: [CleanupItem] {
        staged.filter { $0.canPermanentlyDelete }
    }
    var permanentDeleteSize: Int64 {
        permanentDeleteEligible.reduce(0) { $0 + $1.size }
    }
    var permanentDeleteSizeLabel: String { ByteFormat.string(permanentDeleteSize) }

    // MARK: — Execute: permanent delete (only high-confidence safe items)
    // Uses FileManager.removeItem — irreversible. Only called after the
    // two-step "type DELETE" confirmation in the UI.
    func permanentDelete(completion: @escaping (Int, Int64, String?) -> Void) {
        let eligible = permanentDeleteEligible
        guard !eligible.isEmpty, !isDeleting else { return }     // one deletion at a time
        isDeleting = true
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var deletedCount: Int   = 0
            var freedBytes:   Int64 = 0
            var failures:     [String] = []

            for item in eligible {
                // Final safety checks immediately before deleting
                guard item.canPermanentlyDelete,
                      UninstallSafety.isSafeDeletionTarget(item.url.path, home: home) else {
                    failures.append(item.name)
                    continue
                }
                do {
                    try FileManager.default.removeItem(at: item.url)
                    deletedCount += 1
                    freedBytes   += item.size
                } catch {
                    failures.append(item.name)
                }
            }

            let failMsg = failures.isEmpty ? nil
                : "\(failures.count) item(s) could not be deleted"

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let failedNames = Set(failures)
                let deletedIDs = Set(eligible.filter { !failedNames.contains($0.name) }.map { $0.id })
                self.staged      = self.staged.filter { !deletedIDs.contains($0.id) }
                self.suggestions = self.suggestions.filter { !deletedIDs.contains($0.id) }
                self.isDeleting  = false
                if deletedCount > 0 { self.itemsRemoved = true }
                completion(deletedCount, freedBytes, failMsg)
            }
        }
    }

    // MARK: — Execute: move to Trash (never permanent delete)

    func moveToTrash(completion: @escaping (Int, Int64, String?) -> Void) {
        guard !staged.isEmpty, !isDeleting else { return }       // one deletion at a time
        isDeleting   = true
        deleteResult = nil

        let toDelete = staged
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var deletedCount: Int  = 0
            var freedBytes:   Int64 = 0
            var failures:     [String] = []
            var trashedIDs = Set<UUID>()

            for item in toDelete {
                let path = item.url.path
                guard UninstallSafety.isSafeDeletionTarget(path, home: home) else {
                    failures.append("\(item.name) (protected location)")
                    continue
                }

                // Item already gone — count as success
                var st = Darwin.stat()
                guard lstat(path, &st) == 0 else {
                    deletedCount += 1
                    trashedIDs.insert(item.id)
                    continue
                }

                var trashedURL: NSURL?
                do {
                    try FileManager.default.trashItem(at: item.url, resultingItemURL: &trashedURL)
                    deletedCount += 1
                    freedBytes   += item.size
                    trashedIDs.insert(item.id)
                } catch {
                    // Strip immutable flags + extended attributes, then retry once.
                    for (exe, args) in [
                        ("/usr/bin/chflags", ["-R", "nouchg", path]),
                        ("/usr/bin/xattr",   ["-cr",          path])
                    ] {
                        let t = Process()
                        t.executableURL  = URL(fileURLWithPath: exe)
                        t.arguments      = args
                        t.standardInput  = FileHandle.nullDevice
                        t.standardOutput = FileHandle.nullDevice
                        t.standardError  = FileHandle.nullDevice
                        try? t.run(); t.waitUntilExit()
                    }
                    // NOTE: the old code also ran `pkill -f <container id>` here, which kills *every*
                    // process whose command line mentions the id — including unrelated apps — and
                    // risks corrupting a live app's data. If an app is using the item, say so instead.
                    var retryURL: NSURL?
                    do {
                        try FileManager.default.trashItem(at: item.url, resultingItemURL: &retryURL)
                        deletedCount += 1
                        freedBytes   += item.size
                        trashedIDs.insert(item.id)
                    } catch let retryError {
                        let hint = path.contains("/Containers/") ? " — quit the app first" : ""
                        failures.append("\(item.name) (\(retryError.localizedDescription)\(hint))")
                    }
                }
            }

            let failMsg = failures.isEmpty
                ? nil
                : "\(failures.count) item(s) could not be moved to Trash:\n\(failures.prefix(3).joined(separator: "\n"))"

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Remove only what was really trashed (matching by id; the old code matched by name,
                // so two items with the same name were both treated as failed or both as done).
                self.staged      = self.staged.filter { !trashedIDs.contains($0.id) }
                self.suggestions = self.suggestions.filter { !trashedIDs.contains($0.id) }
                self.isDeleting  = false
                if deletedCount > 0 { self.itemsRemoved = true }
                completion(deletedCount, freedBytes, failMsg)
            }
        }
    }
}
