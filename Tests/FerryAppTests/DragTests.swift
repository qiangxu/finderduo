import AppKit
import FerryKit
import Foundation
import Testing
@testable import FerryApp

/// Counts reads and records the largest requested chunk so the test can prove streaming.
private final class SpySource: FileSource, @unchecked Sendable {
    let inner: FileSource
    private let lock = NSLock()
    private var _reads = 0
    private var _maxLength = 0
    private var _opens = 0
    var reads: Int { lock.lock(); defer { lock.unlock() }; return _reads }
    var maxLength: Int { lock.lock(); defer { lock.unlock() }; return _maxLength }
    var opens: Int { lock.lock(); defer { lock.unlock() }; return _opens }
    var failAfterReads: Int?
    init(_ inner: FileSource) { self.inner = inner }

    func note(_ length: Int) { lock.lock(); _reads += 1; _maxLength = max(_maxLength, length); lock.unlock() }
    func noteOpen() { lock.lock(); _opens += 1; lock.unlock() }

    func list(_ path: String) async throws -> [RemoteEntry] { try await inner.list(path) }
    func homeDirectory() async throws -> String { try await inner.homeDirectory() }
    func makeDirectory(_ path: String) async throws { try await inner.makeDirectory(path) }
    func remove(_ path: String, isDirectory: Bool) async throws { try await inner.remove(path, isDirectory: isDirectory) }
    func removeEmptyDirectory(_ path: String) async throws { try await inner.removeEmptyDirectory(path) }
    func rename(_ from: String, to: String) async throws { try await inner.rename(from, to: to) }
    func fileSize(_ path: String) async throws -> Int64 { try await inner.fileSize(path) }
    func openWrite(_ path: String) async throws -> FileWriteHandle { try await inner.openWrite(path) }
    func openRead(_ path: String) async throws -> FileReadHandle {
        noteOpen()
        return SpyHandle(inner: try await inner.openRead(path), spy: self)
    }
}

private struct SpyHandle: FileReadHandle {
    let inner: FileReadHandle
    let spy: SpySource
    func read(offset: UInt64, length: Int) async throws -> Data {
        spy.note(length)
        if let n = spy.failAfterReads, spy.reads > n { throw CocoaError(.fileReadUnknown) }
        return try await inner.read(offset: offset, length: length)
    }
    func close() async throws { try await inner.close() }
}

@Suite struct DragTests {
    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-drag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func withSession(root: URL, _ body: (SFTPSession) async throws -> Void) async throws {
        let server = LoopbackSSHServer(
            username: "u", password: "p", authorizedEd25519PublicKey: nil,
            sftpDelegate: TempDirSFTPDelegate(root: root)
        )
        let port = try await server.start()
        let validator = TOFUHostKeyValidator(
            store: KnownHostsStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("ferry-kh-\(UUID().uuidString)/known_hosts")),
            confirm: { _, _, _ in true }
        )
        let session: SFTPSession
        do {
            session = try await SFTPSession.connect(
                host: "127.0.0.1", port: port, username: "u", auth: .password("p"), validator: validator)
        } catch { await server.stop(); throw error }
        do { try await body(session) } catch {
            await session.disconnect(); await server.stop(); throw error
        }
        await session.disconnect()
        await server.stop()
    }

    @Test func writeStreamsRemoteFileToDestinationInChunks() async throws {
        let root = try tempDir()
        let dest = try tempDir().appendingPathComponent("out.bin")
        // 600 KB: many 32 KB chunks.
        let payload = Data((0..<600_000).map { UInt8($0 % 251) })
        try payload.write(to: root.appendingPathComponent("big.bin"))
        try await withSession(root: root) { session in
            let spy = SpySource(session)
            try await RemoteFilePromiseDelegate.write(path: "/big.bin", from: spy, to: dest)
            let got = try Data(contentsOf: dest)
            #expect(got == payload)
            #expect(spy.reads >= 18)
            #expect(spy.maxLength <= RemoteFilePromiseDelegate.chunkSize)
        }
    }

    @Test func delegateWritePromiseTo_fulfillsLazilyAndCompletes() async throws {
        let root = try tempDir()
        try Data("hello".utf8).write(to: root.appendingPathComponent("a.txt"))
        let dest = try tempDir().appendingPathComponent("a.txt")
        try await withSession(root: root) { session in
            let spy = SpySource(session)
            let delegate = RemoteFilePromiseDelegate(name: "a.txt", path: "/a.txt", sourceProvider: { spy })
            // Constructing the delegate must not touch the source (no download on drag start).
            #expect(spy.opens == 0)
            let provider = NSFilePromiseProvider(fileType: "public.data", delegate: delegate)
            #expect(delegate.filePromiseProvider(provider, fileNameForType: "public.data") == "a.txt")
            #expect(spy.opens == 0)
            let error: Error? = await withCheckedContinuation { cont in
                delegate.filePromiseProvider(provider, writePromiseTo: dest) { cont.resume(returning: $0) }
            }
            if let error { Issue.record(error) }
            let got = try String(contentsOf: dest, encoding: .utf8)
            #expect(got == "hello")
            #expect(spy.opens == 1)
        }
    }

    @Test func writeFailureMidStreamLeavesNoPartialFile() async throws {
        let root = try tempDir()
        let dest = try tempDir().appendingPathComponent("nope.bin")
        try Data(repeating: 7, count: 300_000).write(to: root.appendingPathComponent("f.bin"))
        try await withSession(root: root) { session in
            let spy = SpySource(session)
            spy.failAfterReads = 2
            await #expect(throws: (any Error).self) {
                try await RemoteFilePromiseDelegate.write(path: "/f.bin", from: spy, to: dest)
            }
            #expect(!FileManager.default.fileExists(atPath: dest.path))
        }
    }
}
