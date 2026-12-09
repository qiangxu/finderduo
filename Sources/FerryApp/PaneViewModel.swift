import FerryKit
import Foundation
import SwiftUI

/// State and navigation for one pane of the dual-pane browser.
@MainActor
public final class PaneViewModel: ObservableObject {
    @Published public private(set) var source: SourceRef
    @Published public private(set) var currentPath: String = "/"
    @Published public private(set) var entries: [RemoteEntry] = []
    @Published public var selection: Set<String> = []
    @Published public private(set) var state: SessionState = .disconnected
    @Published public private(set) var errorMessage: String?

    private var fileSource: FileSource?
    private var generation = 0

    private let pool: ConnectionPool
    private let favorites: () -> [Favorite]
    private let recents: RecentsStore
    private let cache: CachePaths
    private let opener: FileOpening
    private let now: () -> Date
    private let downloads: DownloadMonitor?

    public init(
        source: SourceRef = .local,
        pool: ConnectionPool,
        favorites: @escaping () -> [Favorite],
        recents: RecentsStore,
        cache: CachePaths,
        opener: FileOpening = WorkspaceFileOpener(),
        downloads: DownloadMonitor? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.source = source
        self.pool = pool
        self.favorites = favorites
        self.recents = recents
        self.cache = cache
        self.opener = opener
        self.downloads = downloads
        self.now = now
    }

    /// Points the pane at `source`. A nil `path` lands on the source's default location.
    public func open(source newSource: SourceRef, path: String?) async {
        generation += 1
        let myGeneration = generation
        source = newSource
        fileSource = nil
        entries = []
        selection = []
        errorMessage = nil
        state = .connecting
        do {
            let fs = try await pool.source(for: newSource)
            let landing: String
            switch newSource {
            case .local:
                if let path { landing = path } else { landing = try await fs.homeDirectory() }
            case .favorite(let id):
                guard let favorite = favorites().first(where: { $0.id == id }) else {
                    throw SFTPError.io("Unknown favorite.")
                }
                landing = try await pool.landingPath(for: favorite, overridePath: path)
            }
            let listed = try await fs.list(landing)
            guard myGeneration == generation else { return }
            fileSource = fs
            currentPath = landing
            entries = listed
            state = .connected
            record(landing)
        } catch {
            guard myGeneration == generation else { return }
            state = .failed(describe(error))
        }
    }

    public func navigate(to path: String) async {
        guard let fs = fileSource else { return }
        generation += 1
        let myGeneration = generation
        do {
            let listed = try await fs.list(path)
            guard myGeneration == generation else { return }
            currentPath = path
            entries = listed
            selection = []
            errorMessage = nil
            record(path)
        } catch {
            guard myGeneration == generation else { return }
            errorMessage = describe(error)
        }
    }

    public func goUp() async {
        let parent = RemotePath.parent(currentPath)
        guard parent != currentPath else { return }
        await navigate(to: parent)
    }

    public func openEntry(_ entry: RemoteEntry) async {
        if entry.resolvedIsDirectory {
            await navigate(to: entry.path)
            return
        }
        guard let fs = fileSource else { return }
        let myGeneration = generation
        switch source {
        case .local:
            opener.open(url: URL(fileURLWithPath: entry.path))
        case .favorite(let id):
            let host = favorites().first(where: { $0.id == id })?.host ?? id.uuidString
            // Prefer the SFTPSession path: its download runs on a dedicated channel
            // so opening a file never blocks browsing or other opens.
            let coordinator = (fs as? SFTPSession).map { FileOpenCoordinator(session: $0, cache: cache, opener: opener) }
                ?? FileOpenCoordinator(source: fs, host: host, cache: cache, opener: opener)
            // Run the open (which downloads to cache for files not yet cached) in
            // a cancellable task, and report progress to the status bar. A cached
            // open fires no progress, so it never shows a row.
            let downloadID = UUID()
            let name = entry.name
            let total = entry.size
            let monitor = downloads
            let task = Task<Void, Error> {
                try await coordinator.open(entry, onProgress: { bytes in
                    Task { @MainActor in
                        monitor?.report(id: downloadID, name: name, total: total, completed: bytes)
                    }
                })
            }
            monitor?.setCancel(downloadID) { task.cancel() }
            do {
                try await task.value
            } catch is CancellationError {
                // User cancelled from the status bar; nothing to report.
            } catch {
                if myGeneration == generation { errorMessage = describe(error) }
            }
            monitor?.finish(downloadID)
        }
    }

    /// The local cached copy of a remote file, if the file has been opened before
    /// (open-to-view downloads into this content-addressed cache). Returns nil for
    /// a local pane, a directory, or a remote file not yet cached. Dragging a file
    /// out to another app needs a concrete local URL, so this is what a remote
    /// drag-out hands over — a file you've opened drags out, one you haven't does not.
    public func cachedLocalURL(for entry: RemoteEntry) -> URL? {
        guard case .favorite(let id) = source, !entry.resolvedIsDirectory else { return nil }
        guard let host = favorites().first(where: { $0.id == id })?.host else { return nil }
        let url = cache.cacheURL(host: host, remotePath: entry.path, mtime: entry.modified, size: entry.size)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Jumps the pane to a typed path, resolved against this pane's current
    /// source (a remote pane takes a remote path, a local pane a local one). A
    /// directory is opened; a file is revealed — its folder opens and the file
    /// is selected (Finder's ⌘⇧G behavior). A relative path is taken under the
    /// current directory. An unknown path leaves the pane put and sets an error.
    public func goToPath(_ rawPath: String) async {
        guard let fs = fileSource else { return }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var path = trimmed.hasPrefix("/") ? trimmed : RemotePath.join(currentPath, trimmed)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        let parent = RemotePath.parent(path)
        // A path that is its own parent (root) can only be a directory.
        guard parent != path else { await navigate(to: path); return }
        // Classify via the parent listing rather than listing `path` itself: a
        // source's answer to listing a *file* varies (some SFTP servers don't
        // error), but `resolvedIsDirectory` is computed consistently for both
        // local and remote, and the listing is reused to reveal a file with no
        // extra round trip.
        generation += 1
        let myGeneration = generation
        let listing: [RemoteEntry]
        do {
            listing = try await fs.list(parent)
        } catch {
            guard myGeneration == generation else { return }
            // Parent unreadable; fall back to treating `path` as a directory.
            await navigate(to: path)
            return
        }
        guard myGeneration == generation else { return }
        guard let entry = listing.first(where: { $0.path == path }) else {
            errorMessage = "找不到：\(path)"
            return
        }
        if entry.resolvedIsDirectory {
            await navigate(to: path)
        } else {
            currentPath = parent
            entries = listing
            selection = [path]
            errorMessage = nil
            record(parent)
        }
    }

    /// Opens the pane's current directory in the system Finder. Only local
    /// paths exist in the Mac filesystem, so this is a no-op for a remote source.
    public func revealCurrentDirectoryInFinder() {
        guard source == .local else { return }
        opener.revealInFinder(path: currentPath)
    }

    public func dismissError() {
        errorMessage = nil
    }


    private func record(_ path: String) {
        _ = try? recents.upsert(source: source, path: path, origin: .ferry, now: now())
    }
}
