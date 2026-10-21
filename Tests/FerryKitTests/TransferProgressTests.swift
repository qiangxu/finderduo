import Foundation
import Testing
@testable import FerryKit

/// Thread-safe collector for progress callbacks.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TransferProgress] = []
    func add(_ p: TransferProgress) { lock.lock(); items.append(p); lock.unlock() }
    var all: [TransferProgress] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Wraps a `FileSource`, counting reads and optionally slowing each one so a
/// test can cancel mid-copy.
struct ObservedSource: FileSource {
    let base: FileSource
    let stats: Stats
    var readDelay: Duration = .zero

    final class Stats: @unchecked Sendable {
        private let lock = NSLock()
        private var _reads = 0
        private var _maxChunk = 0
        var reads: Int { lock.lock(); defer { lock.unlock() }; return _reads }
        var maxChunk: Int { lock.lock(); defer { lock.unlock() }; return _maxChunk }
        func record(_ n: Int) { lock.lock(); _reads += 1; _maxChunk = max(_maxChunk, n); lock.unlock() }
    }

    struct Handle: FileReadHandle {
        let base: FileReadHandle
        let stats: Stats
        let delay: Duration
        func read(offset: UInt64, length: Int) async throws -> Data {
            if delay != .zero { try await Task.sleep(for: delay) }
            let d = try await base.read(offset: offset, length: length)
            stats.record(d.count)
            return d
        }
        func close() async throws { try await base.close() }
    }

    func list(_ path: String) async throws -> [RemoteEntry] { try await base.list(path) }
    func homeDirectory() async throws -> String { try await base.homeDirectory() }
    func makeDirectory(_ path: String) async throws { try await base.makeDirectory(path) }
    func remove(_ path: String, isDirectory: Bool) async throws { try await base.remove(path, isDirectory: isDirectory) }
    func removeEmptyDirectory(_ path: String) async throws { try await base.removeEmptyDirectory(path) }
    func rename(_ from: String, to: String) async throws { try await base.rename(from, to: to) }
    func fileSize(_ path: String) async throws -> Int64 { try await base.fileSize(path) }
    func openRead(_ path: String) async throws -> FileReadHandle {
        Handle(base: try await base.openRead(path), stats: stats, delay: readDelay)
    }
    func openWrite(_ path: String) async throws -> FileWriteHandle { try await base.openWrite(path) }
}

@Suite struct TransferProgressTests {
    private func makeTempDir() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-tp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath().path
    }

    private func blob(_ n: Int) -> Data { Data((0..<n).map { UInt8($0 % 251) }) }

    private func contents(_ dir: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    }

    private func copy(_ items: [String], from: FileSource = LocalFileSource(),
                      to dir: String, dest: FileSource = LocalFileSource()) -> TransferRequest {
        TransferRequest(kind: .copy, items: items, source: from, destination: dest, destinationDir: dir)
    }

    @Test func progressIsMonotonicAndEndsAtTotal() async throws {
        let src = try makeTempDir(), dst = try makeTempDir()
        try blob(200_000).write(to: URL(fileURLWithPath: src + "/a.bin"))
        try FileManager.default.createDirectory(atPath: src + "/d", withIntermediateDirectories: false)
        try blob(70_000).write(to: URL(fileURLWithPath: src + "/d/b.bin"))
        let log = ProgressLog()
        let engine = TransferEngine(resolveConflict: { _ in .skip }, onProgress: { log.add($0) })

        try await engine.run(copy([src + "/a.bin", src + "/d"], to: dst))

        let events = log.all
        #expect(events.count > 2)
        #expect(zip(events, events.dropFirst()).allSatisfy { $0.completedBytes <= $1.completedBytes })
        #expect(events.allSatisfy { $0.totalBytes == 270_000 })
        #expect(events.last?.completedBytes == 270_000)
        #expect(events.last?.totalBytes == 270_000)
        #expect(events.contains { $0.currentItem.hasSuffix("b.bin") })
    }

    @Test func skippedConflictStillReachesTotal() async throws {
        let src = try makeTempDir(), dst = try makeTempDir()
        try blob(1000).write(to: URL(fileURLWithPath: src + "/a.bin"))
        try Data("old".utf8).write(to: URL(fileURLWithPath: dst + "/a.bin"))
        let log = ProgressLog()
        let engine = TransferEngine(resolveConflict: { _ in .skip }, onProgress: { log.add($0) })
        try await engine.run(copy([src + "/a.bin"], to: dst))
        #expect(log.all.last?.completedBytes == 1000)
        #expect(log.all.last?.totalBytes == 1000)
    }

    @Test func queuedRequestsRunSeriallyInOrder() async throws {
        let src = try makeTempDir(), dst1 = try makeTempDir(), dst2 = try makeTempDir()
        try blob(300_000).write(to: URL(fileURLWithPath: src + "/one.bin"))
        try blob(10).write(to: URL(fileURLWithPath: src + "/two.bin"))
        let log = ProgressLog()
        let engine = TransferEngine(resolveConflict: { _ in .skip }, onProgress: { log.add($0) })

        let j1 = await engine.enqueue(copy([src + "/one.bin"], to: dst1))
        let j2 = await engine.enqueue(copy([src + "/two.bin"], to: dst2))
        try await j2.wait()
        try await j1.wait()

        // No interleaving: every one.bin event precedes every two.bin event.
        let names = log.all.map { ($0.currentItem as NSString).lastPathComponent }
        let firstTwo = try #require(names.firstIndex(of: "two.bin"))
        #expect(!names[firstTwo...].contains("one.bin"))
        #expect(names.contains("one.bin"))
        #expect(contents(dst1) == ["one.bin"] && contents(dst2) == ["two.bin"])
    }

    @Test func cancelMidTransferLeavesNoPartialFile() async throws {
        let src = try makeTempDir(), dst = try makeTempDir()
        try blob(4_000_000).write(to: URL(fileURLWithPath: src + "/big.bin"))
        let stats = ObservedSource.Stats()
        let slow = ObservedSource(base: LocalFileSource(), stats: stats, readDelay: .milliseconds(10))
        let engine = TransferEngine(resolveConflict: { _ in .skip })

        let job = await engine.enqueue(copy([src + "/big.bin"], from: slow, to: dst))
        while stats.reads < 3 { try await Task.sleep(for: .milliseconds(5)) }
        // Mid-copy: the temp sibling exists.
        #expect(!contents(dst).isEmpty)
        await engine.cancel()

        await #expect(throws: (any Error).self) { try await job.wait() }
        #expect(contents(dst).isEmpty, "left behind: \(contents(dst))")
        #expect(stats.reads < 60)  // stopped well before the 62 chunks
    }

    @Test func cancelKeepsPreexistingReplacedFileIntact() async throws {
        let src = try makeTempDir(), dst = try makeTempDir()
        try blob(4_000_000).write(to: URL(fileURLWithPath: src + "/big.bin"))
        try Data("precious".utf8).write(to: URL(fileURLWithPath: dst + "/big.bin"))
        let stats = ObservedSource.Stats()
        let slow = ObservedSource(base: LocalFileSource(), stats: stats, readDelay: .milliseconds(10))
        let engine = TransferEngine(resolveConflict: { _ in .replace })

        let job = await engine.enqueue(copy([src + "/big.bin"], from: slow, to: dst))
        while stats.reads < 3 { try await Task.sleep(for: .milliseconds(5)) }
        await engine.cancel()
        await #expect(throws: (any Error).self) { try await job.wait() }

        #expect(contents(dst) == ["big.bin"])
        #expect(try String(contentsOfFile: dst + "/big.bin", encoding: .utf8) == "precious")
    }

    @Test func cancelRemovesPartiallyCreatedTree() async throws {
        let src = try makeTempDir(), dst = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: src + "/tree/sub", withIntermediateDirectories: true)
        try blob(4_000_000).write(to: URL(fileURLWithPath: src + "/tree/sub/big.bin"))
        let stats = ObservedSource.Stats()
        let slow = ObservedSource(base: LocalFileSource(), stats: stats, readDelay: .milliseconds(10))
        let engine = TransferEngine(resolveConflict: { _ in .skip })

        let job = await engine.enqueue(copy([src + "/tree"], from: slow, to: dst))
        while stats.reads < 3 { try await Task.sleep(for: .milliseconds(5)) }
        await engine.cancel()
        await #expect(throws: (any Error).self) { try await job.wait() }

        #expect(contents(dst).isEmpty, "left behind: \(contents(dst))")
        #expect(fm.fileExists(atPath: src + "/tree/sub/big.bin"))  // source untouched
    }

    @Test func engineIsReusableAfterCancel() async throws {
        let src = try makeTempDir(), dst = try makeTempDir()
        try blob(4_000_000).write(to: URL(fileURLWithPath: src + "/big.bin"))
        try blob(5).write(to: URL(fileURLWithPath: src + "/small.bin"))
        let stats = ObservedSource.Stats()
        let slow = ObservedSource(base: LocalFileSource(), stats: stats, readDelay: .milliseconds(10))
        let engine = TransferEngine(resolveConflict: { _ in .skip })
        let job = await engine.enqueue(copy([src + "/big.bin"], from: slow, to: dst))
        while stats.reads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await engine.cancel()
        _ = try? await job.wait()

        try await engine.run(copy([src + "/small.bin"], to: dst))
        #expect(contents(dst) == ["small.bin"])
    }
}
