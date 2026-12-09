import Foundation

/// Max unpinned entries kept per `(source, origin)` pair. Pinned entries are exempt.
public let recentsCapPerSourceOrigin = 25

/// Reads and writes the recents list as a JSON file.
public struct RecentsStore {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// `~/Library/Application Support/FinderDuo/recents.json`.
    public static func defaultFileURL() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return support
            .appendingPathComponent("FinderDuo", isDirectory: true)
            .appendingPathComponent("recents.json")
    }

    /// Returns an empty list when the file does not exist yet.
    public func load() throws -> [RecentEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode([RecentEntry].self, from: data)
    }

    /// Writes the full list, creating the parent directory if needed.
    public func save(_ entries: [RecentEntry]) throws {
        let data = try Self.encode(entries)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }

    /// Records a visit. Dedups on `(source, path)` (refreshing `lastVisited`), then evicts the
    /// oldest unpinned entries beyond the cap, separately for each `(source, origin)` pair.
    @discardableResult
    public func upsert(source: SourceRef, path: String, origin: RecentOrigin, now: Date) throws -> [RecentEntry] {
        var entries = try load()
        if let i = entries.firstIndex(where: { $0.source == source && $0.path == path }) {
            entries[i].lastVisited = now
            entries[i].visitCount += 1
        } else {
            entries.append(RecentEntry(source: source, path: path,
                                       displayName: Self.displayName(for: path),
                                       lastVisited: now, origin: origin))
        }
        entries = Self.evict(entries)
        try save(entries)
        return entries
    }

    @discardableResult
    public func setPinned(_ id: UUID, _ pinned: Bool) throws -> [RecentEntry] {
        var entries = try load()
        if let i = entries.firstIndex(where: { $0.id == id }) {
            entries[i].pinned = pinned
        }
        entries = Self.evict(entries)
        try save(entries)
        return entries
    }

    @discardableResult
    public func remove(_ id: UUID) throws -> [RecentEntry] {
        var entries = try load()
        entries.removeAll { $0.id == id }
        try save(entries)
        return entries
    }

    /// Turns each favorite's bookmarks into pinned `.ferry` entries under that favorite.
    /// Existing `(source, path)` entries are pinned in place rather than duplicated.
    @discardableResult
    public func migratePins(from favorites: [Favorite]) throws -> [RecentEntry] {
        var entries = try load()
        let now = Date()
        for fav in favorites {
            let source = SourceRef.favorite(fav.id)
            for bm in fav.bookmarks {
                if let i = entries.firstIndex(where: { $0.source == source && $0.path == bm.path }) {
                    entries[i].pinned = true
                } else {
                    entries.append(RecentEntry(source: source, path: bm.path, displayName: bm.name,
                                               lastVisited: now, pinned: true, origin: .ferry))
                }
            }
        }
        entries = Self.evict(entries)
        try save(entries)
        return entries
    }

    // MARK: - Frecency (the "I'm Lucky" ranking)

    /// Days over which one visit's weight halves in the frecency score.
    public static let frecencyHalfLifeDays: Double = 7

    /// Frecency: visit count weighted down by age, so a folder opened often AND
    /// recently outranks one opened once today or many times long ago. A visit's
    /// contribution halves every `halfLifeDays`.
    public static func frecencyScore(visitCount: Int, lastVisited: Date, now: Date,
                                     halfLifeDays: Double = frecencyHalfLifeDays) -> Double {
        let ageDays = max(0, now.timeIntervalSince(lastVisited)) / 86_400
        return Double(max(1, visitCount)) * pow(0.5, ageDays / halfLifeDays)
    }

    /// The `limit` highest-frecency entries, most useful first, ties broken by
    /// most recently visited. Caller pre-filters (e.g. drops pinned entries).
    public static func topByFrecency(_ entries: [RecentEntry], now: Date, limit: Int,
                                     halfLifeDays: Double = frecencyHalfLifeDays) -> [RecentEntry] {
        entries
            .map { ($0, frecencyScore(visitCount: $0.visitCount, lastVisited: $0.lastVisited,
                                      now: now, halfLifeDays: halfLifeDays)) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.lastVisited > $1.0.lastVisited }
            .prefix(max(0, limit))
            .map(\.0)
    }

    private static func displayName(for path: String) -> String {
        let last = path.split(separator: "/").last.map(String.init)
        return last ?? path
    }

    private struct Group: Hashable {
        let source: SourceRef
        let origin: RecentOrigin
    }

    private static func evict(_ entries: [RecentEntry]) -> [RecentEntry] {
        var drop = Set<UUID>()
        let groups = Dictionary(grouping: entries.filter { !$0.pinned }) { Group(source: $0.source, origin: $0.origin) }
        for (_, group) in groups where group.count > recentsCapPerSourceOrigin {
            let sorted = group.sorted { $0.lastVisited > $1.lastVisited }
            for e in sorted.dropFirst(recentsCapPerSourceOrigin) { drop.insert(e.id) }
        }
        return entries.filter { !drop.contains($0.id) }
    }

    private static func encode(_ entries: [RecentEntry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(entries)
    }
}
