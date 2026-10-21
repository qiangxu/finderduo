import Citadel
import Foundation
import Testing
@testable import FerryKit

@Suite struct TransferRelayTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func connect(root: URL) async throws -> (LoopbackSSHServer, SFTPSession) {
        let server = LoopbackSSHServer(
            username: "u", password: "p", authorizedEd25519PublicKey: nil,
            sftpDelegate: TempDirSFTPDelegate(root: root))
        let port = try await server.start()
        let validator = TOFUHostKeyValidator(
            store: KnownHostsStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("ferry-kh-\(UUID().uuidString)/known_hosts")),
            confirm: { _, _, _ in true })
        let session = try await SFTPSession.connect(
            host: "127.0.0.1", port: port, username: "u",
            auth: .password("p"), validator: validator)
        return (server, session)
    }

    @Test func remoteToRemoteRelaysInChunksThroughLocalMachine() async throws {
        let srcRoot = try makeTempDir(), dstRoot = try makeTempDir()
        let blob = Data((0..<300_000).map { UInt8($0 % 241) })
        try blob.write(to: srcRoot.appendingPathComponent("big.bin"))

        let (srcServer, srcSession) = try await connect(root: srcRoot)
        let (dstServer, dstSession) = try await connect(root: dstRoot)

        let stats = ObservedSource.Stats()
        let observedSrc = ObservedSource(base: srcSession, stats: stats)
        let log = ProgressLog()
        let engine = TransferEngine(resolveConflict: { _ in .skip }, onProgress: { log.add($0) })

        var failure: Error?
        do {
            try await engine.run(TransferRequest(
                kind: .copy, items: ["/big.bin"], source: observedSrc,
                destination: dstSession, destinationDir: "/"))
        } catch { failure = error }
        await srcSession.disconnect()
        await dstSession.disconnect()
        await srcServer.stop()
        await dstServer.stop()
        if let failure { throw failure }

        let copied = try Data(contentsOf: dstRoot.appendingPathComponent("big.bin"))
        #expect(copied == blob)
        #expect(stats.reads > 1)                 // chunked, not one whole-file read
        #expect(stats.maxChunk <= 64 * 1024)     // no read ever exceeded one chunk
        #expect(log.all.last?.completedBytes == 300_000)
        #expect(log.all.last?.totalBytes == 300_000)
        // The source host is untouched by a copy.
        #expect(FileManager.default.fileExists(atPath: srcRoot.appendingPathComponent("big.bin").path))
    }
}
