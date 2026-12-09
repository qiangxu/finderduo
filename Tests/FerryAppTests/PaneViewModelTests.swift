import FerryKit
import Foundation
import Testing
@testable import FerryApp

@MainActor
@Suite struct PaneViewModelTests {
    private final class Opened: @unchecked Sendable, FileOpening {
        private let lock = NSLock()
        private var _urls: [URL] = []
        private var _revealed: [String] = []
        var urls: [URL] { lock.lock(); defer { lock.unlock() }; return _urls }
        var revealed: [String] { lock.lock(); defer { lock.unlock() }; return _revealed }
        func open(url: URL) { lock.lock(); _urls.append(url); lock.unlock() }
        func revealInFinder(path: String) { lock.lock(); _revealed.append(path); lock.unlock() }
    }

    private struct Fixture {
        let server: LoopbackSSHServer
        let favorite: Favorite
        let pane: PaneViewModel
        let recents: RecentsStore
        let opened: Opened
        let pool: ConnectionPool
        let root: URL
    }

    private func makeFixture(initialPath: String = "/") async throws -> Fixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ferry-pane-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("sub/deep"), withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("yo".utf8).write(to: root.appendingPathComponent("sub/b.txt"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "sub")
        let server = LoopbackSSHServer(
            username: "u", password: "p", authorizedEd25519PublicKey: nil,
            sftpDelegate: TempDirSFTPDelegate(root: root, home: "/")
        )
        let port = try await server.start()
        let fav = Favorite(id: UUID(), name: "t", host: "127.0.0.1", port: port, username: "u",
                           auth: .password, privateKeyPath: nil, initialPath: initialPath,
                           colorLabel: nil, note: "")
        let creds = CredentialStore(service: "ferry-pane-test-\(UUID().uuidString)")
        try creds.setPassword("p", for: fav.id)
        let hosts = fm.temporaryDirectory.appendingPathComponent("ferry-pane-kh-\(UUID().uuidString)/known_hosts")
        let pool = ConnectionPool(
            favorites: { [fav] }, knownHosts: KnownHostsStore(fileURL: hosts), credentials: creds,
            confirmHostKey: { _, _, _ in true },
            connector: { host, port, user, auth, validator, jh, jp in
                try await SFTPSession.connect(host: host, port: port, username: user, auth: auth,
                                              validator: validator, jumpHost: jh, jumpPort: jp)
            }
        )
        let recents = RecentsStore(fileURL: fm.temporaryDirectory
            .appendingPathComponent("ferry-pane-rec-\(UUID().uuidString)/recents.json"))
        let cache = CachePaths(root: fm.temporaryDirectory.appendingPathComponent("ferry-pane-cache-\(UUID().uuidString)"))
        let opened = Opened()
        let pane = PaneViewModel(pool: pool, favorites: { [fav] }, recents: recents, cache: cache, opener: opened)
        return Fixture(server: server, favorite: fav, pane: pane, recents: recents, opened: opened, pool: pool, root: root)
    }

    @Test func openRemoteSourceListsLanding() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        #expect(f.pane.state == .connected)
        #expect(f.pane.currentPath == "/")
        #expect(f.pane.entries.contains { $0.name == "a.txt" })
        await f.server.stop()
    }

    @Test func navigateUpdatesAndRecordsFerryRecent() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        await f.pane.navigate(to: "/sub")
        #expect(f.pane.currentPath == "/sub")
        #expect(f.pane.entries.map(\.name).contains("b.txt"))
        let rec = try f.recents.load()
        #expect(rec.contains { $0.path == "/sub" && $0.origin == .ferry && $0.source == .favorite(f.favorite.id) })
        await f.server.stop()
    }

    @Test func goUpReturnsToParent() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: "/sub")
        #expect(f.pane.currentPath == "/sub")
        await f.pane.goUp()
        #expect(f.pane.currentPath == "/")
        await f.server.stop()
    }

    @Test func openEntryEntersSymlinkDirectoryWithoutDownload() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        let link = try #require(f.pane.entries.first { $0.name == "link" })
        #expect(link.isSymlink && link.resolvedIsDirectory)
        await f.pane.openEntry(link)
        #expect(f.pane.currentPath == "/link")
        #expect(f.opened.urls.isEmpty)
        await f.server.stop()
    }

    @Test func openRemoteFileDownloadsToCacheAndOpens() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        let file = try #require(f.pane.entries.first { $0.name == "a.txt" })
        await f.pane.openEntry(file)
        let url = try #require(f.opened.urls.first)
        #expect(try Data(contentsOf: url) == Data("hi".utf8))
        await f.server.stop()
    }

    @Test func failedNavigateKeepsConnectedAndSetsError() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        // Kill the link so the next list fails while the pane still thinks it is connected.
        let live = try await f.pool.source(for: .favorite(f.favorite.id)) as? SFTPSession
        await live?.disconnect()
        await f.pane.navigate(to: "/sub")
        #expect(f.pane.state == .connected)
        #expect(f.pane.errorMessage != nil)
        #expect(f.pane.currentPath == "/")
        await f.server.stop()
    }

    @Test func cachedLocalURLGivenOnlyAfterRemoteFileIsOpened() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        let file = try #require(f.pane.entries.first { $0.name == "a.txt" })
        // Not opened yet: nothing cached, so there is no local copy to drag out.
        #expect(f.pane.cachedLocalURL(for: file) == nil)
        // A directory is never a draggable file.
        let link = try #require(f.pane.entries.first { $0.name == "link" })
        #expect(f.pane.cachedLocalURL(for: link) == nil)
        // Opening downloads it into the cache; now the drag hands over that copy.
        await f.pane.openEntry(file)
        let opened = try #require(f.opened.urls.first)
        #expect(f.pane.cachedLocalURL(for: file) == opened)
        await f.server.stop()
    }

    @Test func cachedLocalURLNilForLocalPane() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .local, path: f.root.path)
        let file = try #require(f.pane.entries.first { $0.name == "a.txt" })
        // A local row drags out via its own path, not the cache.
        #expect(f.pane.cachedLocalURL(for: file) == nil)
        await f.server.stop()
    }

    @Test func goToPathOpensLocalDirectory() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .local, path: f.root.path)
        await f.pane.goToPath(f.root.appendingPathComponent("sub").path)
        #expect(f.pane.currentPath == f.root.appendingPathComponent("sub").path)
        #expect(f.pane.entries.map(\.name).contains("b.txt"))
        await f.server.stop()
    }

    @Test func goToPathRevealsLocalFileInItsFolder() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .local, path: f.root.appendingPathComponent("sub").path)
        let file = f.root.appendingPathComponent("a.txt").path
        await f.pane.goToPath(file)
        // The file's folder opens and the file row is selected (revealed, not opened).
        #expect(f.pane.currentPath == f.root.path)
        #expect(f.pane.selection == [file])
        #expect(f.opened.urls.isEmpty)
        await f.server.stop()
    }

    @Test func goToPathSetsErrorForMissingPathAndStaysPut() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .local, path: f.root.path)
        await f.pane.goToPath(f.root.appendingPathComponent("nope.txt").path)
        #expect(f.pane.currentPath == f.root.path)
        #expect(f.pane.errorMessage != nil)
        await f.server.stop()
    }

    @Test func goToPathWorksOnRemoteSource() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        // A remote directory opens.
        await f.pane.goToPath("/sub")
        #expect(f.pane.currentPath == "/sub")
        // A remote file is revealed in its folder.
        await f.pane.goToPath("/a.txt")
        #expect(f.pane.currentPath == "/")
        #expect(f.pane.selection == ["/a.txt"])
        await f.server.stop()
    }

    @Test func revealCurrentDirectoryOpensLocalPathInFinder() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .local, path: f.root.path)
        f.pane.revealCurrentDirectoryInFinder()
        #expect(f.opened.revealed == [f.root.path])
        await f.server.stop()
    }

    @Test func revealCurrentDirectoryIsNoOpForRemoteSource() async throws {
        let f = try await makeFixture()
        await f.pane.open(source: .favorite(f.favorite.id), path: nil)
        f.pane.revealCurrentDirectoryInFinder()
        #expect(f.opened.revealed.isEmpty)
        await f.server.stop()
    }

    @Test func localSourceOpensFileInPlace() async throws {
        let f = try await makeFixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-pane-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("z".utf8).write(to: dir.appendingPathComponent("z.txt"))
        await f.pane.open(source: .local, path: dir.path)
        #expect(f.pane.state == .connected)
        let file = try #require(f.pane.entries.first { $0.name == "z.txt" })
        await f.pane.openEntry(file)
        #expect(f.opened.urls.map(\.path) == [file.path])
        await f.server.stop()
    }
}
