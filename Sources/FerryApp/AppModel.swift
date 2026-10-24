import FerryKit
import Foundation
import SwiftUI

/// Asks the user to confirm an unknown host key via a SwiftUI alert.
@MainActor
public final class HostKeyPrompter: ObservableObject {
    public struct Request {
        let host: String
        let port: Int
        let fingerprint: String
        let continuation: CheckedContinuation<Bool, Never>
    }

    @Published var request: Request?

    nonisolated public init() {}

    func ask(host: String, port: Int, fingerprint: String) async -> Bool {
        await withCheckedContinuation { cont in
            // A superseded prompt must not hang its connect forever: reject it first.
            request?.continuation.resume(returning: false)
            request = Request(host: host, port: port, fingerprint: fingerprint, continuation: cont)
        }
    }

    func resolve(_ accepted: Bool) {
        request?.continuation.resume(returning: accepted)
        request = nil
    }
}

/// Composition root: builds and owns the connection pool, recents store, transfer engine,
/// Finder sync and the dual-pane `BrowserCoordinator`, and runs the one-time
/// favorites→recents migration on launch.
/// Holds the current favorites so pool/pane closures can read them without capturing `self`
/// during `AppModel.init` (and so they always see the latest list after edits).
private final class FavoritesHolder: @unchecked Sendable {
    var value: [Favorite] = []
}

/// Bridges the `TransferEngine`'s progress callback (invoked off the main actor)
/// to the `BrowserCoordinator`'s published value on the main actor. The
/// coordinator is wired in after it is constructed.
private final class ProgressRelay: @unchecked Sendable {
    weak var coordinator: BrowserCoordinator?
    func emit(_ progress: TransferProgress) {
        Task { @MainActor [weak self] in self?.coordinator?.reportProgress(progress) }
    }
}

@MainActor
public final class AppModel: ObservableObject {
    nonisolated public static let keychainService = "com.finderduo.sftp"

    /// One-time rename migration: the app's data used to live under a "Ferry"
    /// directory; move it to "FinderDuo" so a renamed build inherits favorites,
    /// recents and known_hosts. A no-op once migrated (or on a fresh install),
    /// since it only acts when the old dir exists and the new one does not.
    nonisolated public static func migrateLegacyDataIfNeeded() {
        let fm = FileManager.default
        func move(in base: FileManager.SearchPathDirectory) {
            guard let root = try? fm.url(for: base, in: .userDomainMask, appropriateFor: nil, create: false)
            else { return }
            let old = root.appendingPathComponent("Ferry", isDirectory: true)
            let new = root.appendingPathComponent("FinderDuo", isDirectory: true)
            guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { return }
            try? fm.moveItem(at: old, to: new)
        }
        move(in: .applicationSupportDirectory)
        move(in: .cachesDirectory)
    }

    public let prompter: HostKeyPrompter
    public let credentials: CredentialStore
    public let favoritesStore: FavoritesStore

    public let pool: ConnectionPool
    public let recents: RecentsStore
    public let transfer: TransferEngine
    public let finder: FinderSync
    public let cachePaths: CachePaths
    public let conflicts: ConflictPrompter
    public let coordinator: BrowserCoordinator

    @Published public var favorites: [Favorite] = [] {
        didSet { favoritesHolder.value = favorites }
    }
    @Published public var errorMessage: String?

    private let favoritesHolder = FavoritesHolder()

    /// Guards the one-time default landing of both panes at HOME.
    private var didLandDefaultPanes = false

    public convenience init() {
        AppModel.migrateLegacyDataIfNeeded()
        self.init(
            favoritesURL: nil, recentsURL: nil, knownHostsURL: nil, cacheRoot: nil,
            keychainService: AppModel.keychainService, finderQuery: AppleScriptFinderQuery())
    }

    /// Designated init. File URLs default to the real Application Support locations; tests
    /// inject temp paths and a stub Finder query.
    public init(
        favoritesURL: URL?,
        recentsURL: URL?,
        knownHostsURL: URL?,
        cacheRoot: URL?,
        keychainService: String = AppModel.keychainService,
        finderQuery: FinderQuerying = AppleScriptFinderQuery()
    ) {
        let support = FileManager.default.temporaryDirectory
        let favURL = favoritesURL ?? (try? FavoritesStore.defaultFileURL()) ?? support.appendingPathComponent("favorites.json")
        let recURL = recentsURL ?? (try? RecentsStore.defaultFileURL()) ?? support.appendingPathComponent("recents.json")
        let khURL = knownHostsURL ?? (try? KnownHostsStore.defaultFileURL()) ?? support.appendingPathComponent("known_hosts")
        let cacheURL = cacheRoot ?? (try? CachePaths.defaultRoot()) ?? support.appendingPathComponent("FinderDuoCache")

        let prompter = HostKeyPrompter()
        self.prompter = prompter
        let creds = CredentialStore(service: keychainService)
        self.credentials = creds
        self.favoritesStore = FavoritesStore(fileURL: favURL)
        let recents = RecentsStore(fileURL: recURL)
        self.recents = recents

        // Sweep any leftover drag-out temp files from a previous run (R14-1).
        FerryDragTemp.sweep()

        let knownHosts = KnownHostsStore(fileURL: khURL)
        let confirmHostKey: @Sendable (_ host: String, _ port: Int, _ fingerprint: String) async -> Bool = {
            host, port, fingerprint in await prompter.ask(host: host, port: port, fingerprint: fingerprint)
        }

        // Favorites are read eagerly so the pool and panes can resolve favorite ids; the
        // holder is read by the closures below and kept current by `favorites.didSet`.
        var loaded: [Favorite] = []
        do { loaded = try favoritesStore.load() } catch { loaded = [] }
        favoritesHolder.value = loaded
        let holder = favoritesHolder

        let pool = ConnectionPool(
            favorites: { holder.value },
            knownHosts: knownHosts,
            credentials: creds,
            confirmHostKey: confirmHostKey)
        self.pool = pool

        let cache = CachePaths(root: cacheURL)
        self.cachePaths = cache

        // R13-1: one shared ConflictPrompter drives both the engine's resolveConflict callback
        // and the dialog the coordinator/DualPaneView observe. Without this the overwrite dialog
        // never appears (the engine would silently skip).
        let conflicts = ConflictPrompter()
        self.conflicts = conflicts
        // Relay engine progress to the coordinator (wired below) so DualPaneView
        // can show a progress bar during a transfer.
        let progressRelay = ProgressRelay()
        let transfer = TransferEngine(
            resolveConflict: { dest in await conflicts.ask(dest) },
            onProgress: { progress in progressRelay.emit(progress) })
        self.transfer = transfer

        self.finder = FinderSync(query: finderQuery, recents: recents)

        let favoritesClosure: () -> [Favorite] = { holder.value }
        let downloads = DownloadMonitor()
        func makePane() -> PaneViewModel {
            PaneViewModel(source: .local, pool: pool, favorites: favoritesClosure,
                          recents: recents, cache: cache, downloads: downloads)
        }
        self.coordinator = BrowserCoordinator(
            left: makePane(), right: makePane(), pool: pool, recents: recents,
            transfer: transfer, conflicts: conflicts, downloads: downloads)
        progressRelay.coordinator = coordinator

        // Publish the loaded favorites (after all stored properties are initialized).
        self.favorites = loaded

        // One-time, idempotent migration: seed pinned recents from each favorite's bookmarks.
        do { _ = try recents.migratePins(from: loaded) } catch { /* non-fatal: recents stays as-is */ }
    }

    /// Lands both panes on the local HOME directory. Called once when the window appears.
    public func landDefaultPanes() async {
        guard !didLandDefaultPanes else { return }
        didLandDefaultPanes = true
        await coordinator.left.open(source: .local, path: nil)
        await coordinator.right.open(source: .local, path: nil)
        // Trim an over-cap cache in the background so a big leftover cache from a
        // previous run doesn't sit around; never blocks the UI.
        let cache = cachePaths
        Task.detached(priority: .utility) { cache.enforceLimit() }
    }

    /// Empties the open-to-view cache (every downloaded copy).
    public func clearCache() {
        cachePaths.clear()
    }

    public func reload() {
        do { favorites = try favoritesStore.load() } catch { errorMessage = "无法读取连接列表：\(error.localizedDescription)" }
    }

    /// Removes the stored host key so the next connect prompts again (TOFU).
    public func forgetHost(host: String, port: Int) {
        do { try pool.forgetHost(host: host, port: port) }
        catch { errorMessage = "无法忘记 host：\(error.localizedDescription)" }
    }

    /// Saves metadata to the favorites file and the password (if any) to Keychain.
    public func save(_ favorite: Favorite, password: String?) -> Bool {
        do {
            if favorite.auth == .password, let password, !password.isEmpty {
                try credentials.setPassword(password, for: favorite.id)
            } else if favorite.auth == .privateKey {
                // Switching away from password auth: don't leave a stale secret in Keychain.
                try? credentials.removePassword(for: favorite.id)
            }
            var list = try favoritesStore.load()
            if let i = list.firstIndex(where: { $0.id == favorite.id }) {
                list[i] = favorite
            } else {
                list.append(favorite)
            }
            try favoritesStore.save(list)
            favorites = list
            return true
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
            return false
        }
    }

    /// Appends the current directory as a second-level bookmark under a connection.
    public func addBookmark(to favoriteID: UUID, name: String, path: String) {
        mutateFavorite(favoriteID) { $0.bookmarks.append(DirBookmark(name: name, path: path)) }
    }

    public func renameBookmark(_ bookmarkID: UUID, in favoriteID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutateFavorite(favoriteID) { fav in
            if let i = fav.bookmarks.firstIndex(where: { $0.id == bookmarkID }) { fav.bookmarks[i].name = trimmed }
        }
    }

    public func removeBookmark(_ bookmarkID: UUID, from favoriteID: UUID) {
        mutateFavorite(favoriteID) { $0.bookmarks.removeAll { $0.id == bookmarkID } }
    }

    /// Loads the list from disk, applies `transform` to one favorite, and saves — so a
    /// bookmark edit never clobbers other fields a concurrent save may have written.
    private func mutateFavorite(_ id: UUID, _ transform: (inout Favorite) -> Void) {
        do {
            var list = try favoritesStore.load()
            guard let i = list.firstIndex(where: { $0.id == id }) else { return }
            transform(&list[i])
            try favoritesStore.save(list)
            favorites = list
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    public func remove(_ favorite: Favorite) {
        do {
            try? credentials.removePassword(for: favorite.id)
            let list = try favoritesStore.load().filter { $0.id != favorite.id }
            try favoritesStore.save(list)
            favorites = list
            Task { await pool.disconnect(favorite.id) }
        } catch {
            errorMessage = "删除失败：\(error.localizedDescription)"
        }
    }
}
