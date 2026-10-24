import CryptoKit
import Foundation

/// Maps a remote file to a local cache location. The directory name is a hash of
/// (host, remotePath, mtime, size), so a changed remote file never reuses a stale
/// cached copy. The last path component keeps the remote file name and extension
/// so that NSWorkspace can open the file with the right application.
public struct CachePaths: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `Caches/FinderDuo/` inside the user's caches directory.
    public static func defaultRoot() throws -> URL {
        try FileManager.default
            .url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("FinderDuo", isDirectory: true)
    }

    public func cacheURL(host: String, remotePath: String, mtime: Date, size: Int64) -> URL {
        // Unit separator between fields so that ("ab", "c") and ("a", "bc") hash differently.
        let key = [
            host,
            remotePath,
            String(mtime.timeIntervalSince1970.bitPattern),
            String(size),
        ].joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(key.utf8))
        let dirName = digest.map { String(format: "%02x", $0) }.joined()

        return root
            .appendingPathComponent(dirName, isDirectory: true)
            .appendingPathComponent(Self.fileName(of: remotePath), isDirectory: false)
    }

    private static func fileName(of remotePath: String) -> String {
        let last = remotePath.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        return (last.isEmpty || last == "." || last == "..") ? "file" : last
    }

    // MARK: - Maintenance

    /// Default cache ceiling: 1 GiB. The view cache only accumulates (a changed
    /// remote file hashes to a new entry and never reuses the old), so a cap with
    /// LRU eviction is what keeps it from growing without bound.
    public static let defaultMaxBytes: Int64 = 1 << 30

    /// Total bytes currently held in the cache.
    public func totalSize() -> Int64 {
        entries().reduce(0) { $0 + $1.size }
    }

    /// Removes the whole cache (every downloaded copy).
    public func clear() {
        let fm = FileManager.default
        for item in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: item)
        }
    }

    /// Evicts least-recently-used entries (oldest modification date, which `open`
    /// refreshes on each use) until the cache is at or under `maxBytes`.
    public func enforceLimit(maxBytes: Int64 = CachePaths.defaultMaxBytes) {
        var all = entries()
        var total = all.reduce(0) { $0 + $1.size }
        guard total > maxBytes else { return }
        for entry in all.sorted(by: { $0.date < $1.date }) {
            if total <= maxBytes { break }
            try? FileManager.default.removeItem(at: entry.dir)
            total -= entry.size
        }
        all.removeAll()
    }

    /// One cached file lives at `root/<hash>/<name>`; each top-level dir is one entry.
    private struct Entry { let dir: URL; let size: Int64; let date: Date }

    private func entries() -> [Entry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey]
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        return dirs.map { dir in
            var size: Int64 = 0
            var date = Date.distantPast
            let files = (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys, options: [])) ?? []
            for file in files {
                let v = try? file.resourceValues(forKeys: Set(keys))
                size += Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
                if let d = v?.contentModificationDate, d > date { date = d }
            }
            return Entry(dir: dir, size: size, date: date)
        }
    }
}
