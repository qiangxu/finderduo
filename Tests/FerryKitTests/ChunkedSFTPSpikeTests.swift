import Citadel
import Foundation
import NIO
import Testing

/// Spike: does Citadel's `SFTPFile` support offset-addressed chunked read/write?
@Suite struct ChunkedSFTPSpikeTests {
    private func withSFTP(
        root: URL,
        _ body: (SFTPClient) async throws -> Void
    ) async throws {
        let server = LoopbackSSHServer(
            username: "u", password: "p", authorizedEd25519PublicKey: nil,
            sftpDelegate: TempDirSFTPDelegate(root: root)
        )
        let port = try await server.start()
        do {
            let client = try await connectCapturingHostKey(
                host: "127.0.0.1", port: port,
                authenticationMethod: .passwordBased(username: "u", password: "p")
            ) { _ in }
            let sftp = try await client.openSFTP()
            do { try await body(sftp) } catch {
                try? await sftp.close(); try? await client.close(); await server.stop(); throw error
            }
            try await sftp.close()
            try await client.close()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-chunk-spike-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func spike_chunkedRead_offsetSegmentsReassemble() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Data((0 ..< 1000).map { UInt8($0 % 251) })
        try original.write(to: root.appendingPathComponent("src.bin"))
        let half = original.count / 2

        try await withSFTP(root: root) { sftp in
            // One handle held across chunks.
            let file = try await sftp.openFile(filePath: "/src.bin", flags: .read)
            let first = try await file.read(from: 0, length: UInt32(half))
            let second = try await file.read(from: UInt64(half), length: UInt32(original.count - half))
            // Read at/after the end expresses EOF as an empty buffer (no throw).
            let atEOF = try await file.read(from: UInt64(original.count), length: 100)
            try await file.close()

            #expect(first.readableBytes == half)
            #expect(Data(first.readableBytesView) + Data(second.readableBytesView) == original)
            #expect(atEOF.readableBytes == 0)
        }
    }

    @Test func spike_chunkedWrite_offsetSegmentsPersist() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let part1 = Data("hello, ".utf8)
        let part2 = Data("chunked world".utf8)
        // Pre-existing longer content to prove .truncate clears it.
        try Data(repeating: 0x58, count: 200).write(to: root.appendingPathComponent("out.txt"))

        try await withSFTP(root: root) { sftp in
            let file = try await sftp.openFile(filePath: "/out.txt", flags: [.write, .create, .truncate])
            try await file.write(ByteBuffer(bytes: part1), at: 0)
            try await file.write(ByteBuffer(bytes: part2), at: UInt64(part1.count))
            try await file.close()

            let back = try await sftp.openFile(filePath: "/out.txt", flags: .read)
            let all = try await back.readAll()
            try await back.close()
            #expect(Data(all.readableBytesView) == part1 + part2)
        }
        let onDisk = try Data(contentsOf: root.appendingPathComponent("out.txt"))
        #expect(onDisk == part1 + part2)
    }
}
