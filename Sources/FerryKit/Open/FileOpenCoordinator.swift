import AppKit
import Foundation

/// Opens a local file with the user's default application.
public protocol FileOpening: Sendable {
    func open(url: URL)
    /// Opens a directory (given by filesystem path) in the system Finder.
    func revealInFinder(path: String)
}

public extension FileOpening {
    // Default so existing conformers (and test spies) that only open files
    // keep compiling; the production opener overrides it.
    func revealInFinder(path: String) {}
}

/// Production opener backed by `NSWorkspace`.
public struct WorkspaceFileOpener: FileOpening {
    public init() {}

    public func open(url: URL) {
        NSWorkspace.shared.open(url)
    }

    public func revealInFinder(path: String) {
        // The file-viewer API always targets Finder, even when FinderDuo is
        // registered as a folder handler (so a plain NSWorkspace.open on a
        // folder could reopen FinderDuo itself). A nil first argument opens a
        // Finder window rooted at `path`, showing the folder's contents.
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }
}

/// "Click a remote file and it opens": downloads into the content-addressed
/// cache (skipped when a cached copy already exists), then hands the local URL
/// to the opener. View-only; no write-back.
public struct FileOpenCoordinator: Sendable {
    private let host: String
    private let download: @Sendable (_ remotePath: String, _ to: URL, _ onProgress: @Sendable (Int64) -> Void) async throws -> Void
    private let cache: CachePaths
    private let opener: FileOpening

    public init(session: SFTPSession, cache: CachePaths, opener: FileOpening = WorkspaceFileOpener()) {
        self.host = session.host
        // Open-to-view downloads run on their own SFTP channel so a large file
        // never blocks browsing or another open on the main channel.
        self.download = { path, url, onProgress in
            try await session.downloadIsolated(path, to: url, onProgress: onProgress)
        }
        self.cache = cache
        self.opener = opener
    }

    /// Streams the file through any `FileSource` (chunked `openRead`). `host` keys the cache.
    public init(source: FileSource, host: String, cache: CachePaths, opener: FileOpening = WorkspaceFileOpener()) {
        self.host = host
        self.download = { path, url, onProgress in
            let handle = try await source.openRead(path)
            do {
                FileManager.default.createFile(atPath: url.path, contents: nil)
                let out = try FileHandle(forWritingTo: url)
                defer { try? out.close() }
                var offset: UInt64 = 0
                while true {
                    let chunk = try await handle.read(offset: offset, length: 256 * 1024)
                    if chunk.isEmpty { break }
                    try out.write(contentsOf: chunk)
                    offset += UInt64(chunk.count)
                    onProgress(Int64(offset))
                }
            } catch {
                try? await handle.close()
                throw error
            }
            try await handle.close()
        }
        self.cache = cache
        self.opener = opener
    }

    public func open(
        _ entry: RemoteEntry, onProgress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws {
        let fm = FileManager.default
        let url = cache.cacheURL(
            host: host, remotePath: entry.path, mtime: entry.modified, size: entry.size
        )
        if !fm.fileExists(atPath: url.path) {
            let dir = url.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // Download to a unique temp file and move into place only on success,
            // so a file at `url` is always complete.
            let part = dir.appendingPathComponent(".\(UUID().uuidString).part")
            do {
                try await download(entry.path, part, onProgress)
                if fm.fileExists(atPath: url.path) {
                    // A concurrent open finished first; keep its copy.
                    try? fm.removeItem(at: part)
                } else {
                    try fm.moveItem(at: part, to: url)
                }
            } catch {
                try? fm.removeItem(at: part)
                throw error
            }
            // A download grew the cache: evict least-recently-used entries if over the cap.
            cache.enforceLimit()
        }
        // Mark this entry as just used so LRU eviction keeps frequently-opened files.
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        opener.open(url: url)
    }
}
