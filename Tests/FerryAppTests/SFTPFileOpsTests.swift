import FerryKit
import Foundation
import Testing

@Suite struct SFTPFileOpsTests {
    private func withSession(
        root: URL, _ body: (SFTPSession) async throws -> Void
    ) async throws {
        let fm = FileManager.default
        let server = LoopbackSSHServer(
            username: "u", password: "p", authorizedEd25519PublicKey: nil,
            sftpDelegate: TempDirSFTPDelegate(root: root)
        )
        let port = try await server.start()
        let validator = TOFUHostKeyValidator(
            store: KnownHostsStore(fileURL: fm.temporaryDirectory
                .appendingPathComponent("ferry-kh-\(UUID().uuidString)/known_hosts")),
            confirm: { _, _, _ in true }
        )
        let session: SFTPSession
        do {
            session = try await SFTPSession.connect(
                host: "127.0.0.1", port: port, username: "u", auth: .password("p"), validator: validator
            )
        } catch { await server.stop(); throw error }
        do { try await body(session) } catch {
            await session.disconnect(); await server.stop(); throw error
        }
        await session.disconnect()
        await server.stop()
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-ops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func makeDirectory_thenListShowsIt() async throws {
        let root = try makeRoot()
        try await withSession(root: root) { s in
            try await s.makeDirectory("/newdir")
            let entries = try await s.list("/")
            #expect(entries.contains { $0.name == "newdir" && $0.isDirectory })
        }
    }

    @Test func rename_moves() async throws {
        let root = try makeRoot()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        try await withSession(root: root) { s in
            try await s.rename("/a.txt", to: "/b.txt")
            let names = try await s.list("/").map(\.name)
            #expect(names.contains("b.txt") && !names.contains("a.txt"))
        }
    }

    @Test func remove_file() async throws {
        let root = try makeRoot()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        try await withSession(root: root) { s in
            try await s.remove("/a.txt", isDirectory: false)
            #expect(try await s.list("/").isEmpty)
        }
    }

    @Test func remove_directoryRecursive() async throws {
        let root = try makeRoot()
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("d/sub/deep"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("d/f.txt"))
        try Data("y".utf8).write(to: root.appendingPathComponent("d/sub/deep/g.txt"))
        try await withSession(root: root) { s in
            try await s.remove("/d", isDirectory: true)
            #expect(try await s.list("/").isEmpty)
        }
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("d").path))
    }

    @Test func chunkedRead_largeFileReassembles() async throws {
        let root = try makeRoot()
        let payload = Data((0 ..< 1_000_000).map { _ in UInt8.random(in: 0 ... 255) })
        try payload.write(to: root.appendingPathComponent("big.bin"))
        try await withSession(root: root) { s in
            #expect(try await s.fileSize("/big.bin") == 1_000_000)
            let h = try await s.openRead("/big.bin")
            var out = Data()
            var chunks = 0
            while true {
                let chunk = try await h.read(offset: UInt64(out.count), length: 64 * 1024)
                if chunk.isEmpty { break }
                out.append(chunk)
                chunks += 1
            }
            try await h.close()
            try await h.close()  // idempotent
            #expect(out == payload)
            #expect(chunks > 1)
        }
    }

    @Test func chunkedWrite_readsBackAndTruncates() async throws {
        let root = try makeRoot()
        try Data(repeating: 7, count: 500).write(to: root.appendingPathComponent("w.bin"))
        try await withSession(root: root) { s in
            let h = try await s.openWrite("/w.bin")
            try await h.write(Data("hello ".utf8), at: 0)
            try await h.write(Data("world".utf8), at: 6)
            try await h.close()
            try await h.close()  // idempotent
        }
        #expect(try Data(contentsOf: root.appendingPathComponent("w.bin")) == Data("hello world".utf8))
    }

    @Test func downloadUpload_streamRoundTrip() async throws {
        let root = try makeRoot()
        let payload = Data((0 ..< 1_500_000).map { _ in UInt8.random(in: 0 ... 255) })
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("up-\(UUID().uuidString)")
        try payload.write(to: local)
        let back = FileManager.default.temporaryDirectory.appendingPathComponent("back-\(UUID().uuidString)")
        try await withSession(root: root) { s in
            try await s.upload(local, to: "/u.bin")
            try await s.download("/u.bin", to: back)
        }
        #expect(try Data(contentsOf: back) == payload)
    }
}
