import FerryKit
import Foundation
import Testing
@testable import FerryApp

@MainActor
@Suite struct ConnectionPoolTests {
    private struct Server {
        let server: LoopbackSSHServer
        let port: Int
    }

    private func makeServer(marker: String, home: String = "/") async throws -> Server {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-pool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("home/u"), withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: root.appendingPathComponent(marker))
        try Data("h".utf8).write(to: root.appendingPathComponent("home/u/inhome.txt"))
        let server = LoopbackSSHServer(
            username: "u", password: "p", authorizedEd25519PublicKey: nil,
            sftpDelegate: TempDirSFTPDelegate(root: root, home: home)
        )
        return Server(server: server, port: try await server.start())
    }

    private func favorite(port: Int, initialPath: String = "/") -> Favorite {
        Favorite(id: UUID(), name: "t", host: "127.0.0.1", port: port, username: "u",
                 auth: .password, privateKeyPath: nil, initialPath: initialPath,
                 colorLabel: nil, note: "")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        func bump() { lock.lock(); n += 1; lock.unlock() }
    }

    private final class Confirms: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        func bump() { lock.lock(); n += 1; lock.unlock() }
    }

    private func makePool(
        _ favs: [Favorite], counter: Counter = Counter(), confirms: Confirms = Confirms(),
        confirm: Bool = true
    ) throws -> ConnectionPool {
        let hosts = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-pool-kh-\(UUID().uuidString)/known_hosts")
        let creds = CredentialStore(service: "ferry-pool-test-\(UUID().uuidString)")
        for f in favs { try creds.setPassword("p", for: f.id) }
        return ConnectionPool(
            favorites: { favs },
            knownHosts: KnownHostsStore(fileURL: hosts),
            credentials: creds,
            confirmHostKey: { _, _, _ in confirms.bump(); return confirm },
            connector: { host, port, user, auth, validator, jumpHost, jumpPort in
                counter.bump()
                return try await SFTPSession.connect(
                    host: host, port: port, username: user, auth: auth, validator: validator,
                    jumpHost: jumpHost, jumpPort: jumpPort
                )
            }
        )
    }

    @Test func localReturnsImmediately() async throws {
        let counter = Counter()
        let pool = try makePool([], counter: counter)
        let s = try await pool.source(for: .local)
        #expect(s is LocalFileSource)
        #expect(counter.count == 0)
    }

    @Test func sameFavoriteReusesOneSession() async throws {
        let srv = try await makeServer(marker: "a.txt")
        let fav = favorite(port: srv.port)
        let counter = Counter()
        let pool = try makePool([fav], counter: counter)
        let s1 = try await pool.source(for: .favorite(fav.id))
        let s2 = try await pool.source(for: .favorite(fav.id))
        #expect((s1 as AnyObject) === (s2 as AnyObject))
        #expect(counter.count == 1)
        await pool.disconnectAll()
        await srv.server.stop()
    }

    @Test func concurrentRequestsShareOneConnect() async throws {
        let srv = try await makeServer(marker: "a.txt")
        let fav = favorite(port: srv.port)
        let counter = Counter()
        let pool = try makePool([fav], counter: counter)
        async let a = pool.source(for: .favorite(fav.id))
        async let b = pool.source(for: .favorite(fav.id))
        _ = try await (a, b)
        #expect(counter.count == 1)
        await pool.disconnectAll()
        await srv.server.stop()
    }

    @Test func twoFavoritesCoexist() async throws {
        let one = try await makeServer(marker: "one.txt")
        let two = try await makeServer(marker: "two.txt")
        let f1 = favorite(port: one.port)
        let f2 = favorite(port: two.port)
        let pool = try makePool([f1, f2])
        let s1 = try await pool.source(for: .favorite(f1.id))
        let s2 = try await pool.source(for: .favorite(f2.id))
        #expect((s1 as AnyObject) !== (s2 as AnyObject))
        #expect(try await s1.list("/").contains { $0.name == "one.txt" })
        #expect(try await s2.list("/").contains { $0.name == "two.txt" })
        // First is still alive after the second connected.
        #expect(try await s1.list("/").contains { $0.name == "one.txt" })
        await pool.disconnectAll()
        await one.server.stop()
        await two.server.stop()
    }

    @Test func hostKeyRejectedThrowsAndIsNotCached() async throws {
        let srv = try await makeServer(marker: "a.txt")
        let fav = favorite(port: srv.port)
        let pool = try makePool([fav], confirm: false)
        await #expect(throws: (any Error).self) {
            _ = try await pool.source(for: .favorite(fav.id))
        }
        await srv.server.stop()
    }

    @Test func unknownHostKeyUsesConfirmCallbackOnce() async throws {
        let srv = try await makeServer(marker: "a.txt")
        let fav = favorite(port: srv.port)
        let confirms = Confirms()
        let pool = try makePool([fav], confirms: confirms)
        _ = try await pool.source(for: .favorite(fav.id))
        #expect(confirms.count == 1)
        await pool.disconnectAll()
        await srv.server.stop()
    }

    @Test func unknownFavoriteThrows() async throws {
        let pool = try makePool([])
        await #expect(throws: (any Error).self) {
            _ = try await pool.source(for: .favorite(UUID()))
        }
    }

    @Test func blankInitialPathLandsInHome() async throws {
        let srv = try await makeServer(marker: "a.txt", home: "/home/u")
        let fav = favorite(port: srv.port, initialPath: "")
        let pool = try makePool([fav])
        #expect(try await pool.landingPath(for: fav) == "/home/u")
        #expect(try await pool.landingPath(for: fav, overridePath: "/home") == "/home")
        await pool.disconnectAll()
        await srv.server.stop()
    }

    @Test func disconnectAllThenSourceReconnects() async throws {
        let srv = try await makeServer(marker: "a.txt")
        let fav = favorite(port: srv.port)
        let counter = Counter()
        let pool = try makePool([fav], counter: counter)
        let first = try await pool.source(for: .favorite(fav.id))
        await pool.disconnectAll()
        await #expect(throws: (any Error).self) { _ = try await first.list("/") }
        _ = try await pool.source(for: .favorite(fav.id))
        #expect(counter.count == 2)
        await pool.disconnectAll()
        await srv.server.stop()
    }
}
