import FerryKit
import Foundation
import Testing

@Suite struct SFTPSymlinkTests {
    @Test func list_resolvesSymlinkTargets() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-symlink-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("realdir"), withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: root.appendingPathComponent("a.txt"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("dirlink").path, withDestinationPath: "realdir")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("filelink").path, withDestinationPath: "a.txt")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("broken").path, withDestinationPath: "nowhere")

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

        let entries: [RemoteEntry]
        do { entries = try await session.list("/") } catch {
            await session.disconnect(); await server.stop(); throw error
        }
        await session.disconnect()
        await server.stop()

        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        let dirlink = try #require(byName["dirlink"])
        #expect(dirlink.isSymlink)
        #expect(dirlink.resolvedIsDirectory)
        let filelink = try #require(byName["filelink"])
        #expect(filelink.isSymlink)
        #expect(!filelink.resolvedIsDirectory)
        let broken = try #require(byName["broken"])
        #expect(broken.isSymlink)
        #expect(!broken.resolvedIsDirectory)
        let realdir = try #require(byName["realdir"])
        #expect(!realdir.isSymlink)
        #expect(realdir.resolvedIsDirectory)
    }
}
