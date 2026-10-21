import Foundation
import Testing
@testable import FerryKit

@Suite struct TransferEngineTests {
    // MARK: - Helpers

    private func makeTempDir() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-te-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath().path
    }

    private func write(_ string: String, to path: String) throws {
        try Data(string.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func read(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    /// An engine whose conflict callback always answers the same way.
    private func engine(_ resolution: ConflictResolution = .skip) -> TransferEngine {
        TransferEngine { _ in resolution }
    }

    // MARK: - Copy a single file

    @Test func copySingleFileIntoEmptyTarget() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        try write("hello world", to: srcDir + "/a.txt")

        try await engine().run(TransferRequest(
            kind: .copy, items: [srcDir + "/a.txt"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try read(dstDir + "/a.txt") == "hello world")
        #expect(exists(srcDir + "/a.txt"))  // copy leaves source
    }

    @Test func copyLargeFileStreamsAllBytes() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        // Larger than one 64 KiB chunk, so streaming across chunks is exercised.
        let blob = Data((0..<200_000).map { UInt8($0 % 251) })
        try blob.write(to: URL(fileURLWithPath: srcDir + "/big.bin"))

        try await engine().run(TransferRequest(
            kind: .copy, items: [srcDir + "/big.bin"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try Data(contentsOf: URL(fileURLWithPath: dstDir + "/big.bin")) == blob)
    }

    // MARK: - Directory copy = recursive merge

    @Test func copyDirectoryMergesIntoExistingSameNameDir() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        // source: foo/shared.txt
        try fm.createDirectory(atPath: srcDir + "/foo", withIntermediateDirectories: false)
        try write("from-source", to: srcDir + "/foo/shared.txt")
        // destination already has foo/keep.txt (source does NOT have it)
        try fm.createDirectory(atPath: dstDir + "/foo", withIntermediateDirectories: false)
        try write("pre-existing", to: dstDir + "/foo/keep.txt")

        try await engine().run(TransferRequest(
            kind: .copy, items: [srcDir + "/foo"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        // Merge, not replace: the pre-existing file SURVIVES.
        #expect(try read(dstDir + "/foo/keep.txt") == "pre-existing")
        #expect(try read(dstDir + "/foo/shared.txt") == "from-source")
    }

    @Test func copyNestedDirectoryTree() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/tree/sub", withIntermediateDirectories: true)
        try write("1", to: srcDir + "/tree/top.txt")
        try write("2", to: srcDir + "/tree/sub/deep.txt")

        try await engine().run(TransferRequest(
            kind: .copy, items: [srcDir + "/tree"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try read(dstDir + "/tree/top.txt") == "1")
        #expect(try read(dstDir + "/tree/sub/deep.txt") == "2")
    }

    // MARK: - Leaf-file collision

    @Test func collisionReplaceOverwritesOnlyNamedFile() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/foo", withIntermediateDirectories: false)
        try write("NEW", to: srcDir + "/foo/a.txt")
        try fm.createDirectory(atPath: dstDir + "/foo", withIntermediateDirectories: false)
        try write("OLD", to: dstDir + "/foo/a.txt")
        try write("sibling", to: dstDir + "/foo/b.txt")

        try await engine(.replace).run(TransferRequest(
            kind: .copy, items: [srcDir + "/foo"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try read(dstDir + "/foo/a.txt") == "NEW")       // replaced
        #expect(try read(dstDir + "/foo/b.txt") == "sibling")   // untouched
    }

    @Test func collisionSkipLeavesTargetUnchanged() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/foo", withIntermediateDirectories: false)
        try write("NEW", to: srcDir + "/foo/a.txt")
        try fm.createDirectory(atPath: dstDir + "/foo", withIntermediateDirectories: false)
        try write("OLD", to: dstDir + "/foo/a.txt")

        try await engine(.skip).run(TransferRequest(
            kind: .copy, items: [srcDir + "/foo"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try read(dstDir + "/foo/a.txt") == "OLD")  // unchanged
    }

    @Test func collisionKeepBothWritesUnderNewName() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        try write("NEW", to: srcDir + "/a.txt")
        try write("OLD", to: dstDir + "/a.txt")

        try await engine(.keepBoth).run(TransferRequest(
            kind: .copy, items: [srcDir + "/a.txt"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try read(dstDir + "/a.txt") == "OLD")           // original kept
        #expect(try read(dstDir + "/a copy.txt") == "NEW")      // new copy added
    }

    // MARK: - Move

    @Test func crossSourceMoveDeletesSourceOnlyAfterSuccess() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        try write("payload", to: srcDir + "/m.txt")

        try await engine().run(TransferRequest(
            kind: .move, items: [srcDir + "/m.txt"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(!exists(srcDir + "/m.txt"))                     // source gone
        #expect(try read(dstDir + "/m.txt") == "payload")       // target present
    }

    @Test func crossSourceMoveKeepsSourceWhenCopyThrowsPartway() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        // Large enough to need a 2nd write chunk, which the destination fails.
        let blob = Data((0..<200_000).map { UInt8($0 % 251) })
        try blob.write(to: URL(fileURLWithPath: srcDir + "/m.bin"))

        let failingDest = FailOnSecondWriteSource(backing: dstDir)

        await #expect(throws: (any Error).self) {
            try await self.engine().run(TransferRequest(
                kind: .move, items: [srcDir + "/m.bin"],
                source: LocalFileSource(), destination: failingDest,
                destinationDir: dstDir))
        }

        // The copy threw, so the source must NOT have been deleted.
        #expect(exists(srcDir + "/m.bin"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: srcDir + "/m.bin")) == blob)
        #expect(failingDest.writeCount >= 2)  // we really reached the 2nd write
    }

    @Test func sameSourceMoveUsesRenameWithoutByteCopy() async throws {
        let spy = RenameSpy()
        try await engine().run(TransferRequest(
            kind: .move, items: ["/pane/a.txt"],
            source: spy, destination: spy,   // same instance => same source
            destinationDir: "/other"))

        #expect(spy.renameCalls == [RenameSpy.Call(from: "/pane/a.txt", to: "/other/a.txt")])
        #expect(spy.openReadCount == 0)   // no byte copy
        #expect(spy.openWriteCount == 0)
        #expect(spy.removeCount == 0)     // rename IS the move; nothing deleted after
    }

    // MARK: - delete / makeDirectory / rename

    @Test func deleteRemovesMultiplePaths() async throws {
        let dir = try makeTempDir()
        let fm = FileManager.default
        try write("1", to: dir + "/f1.txt")
        try write("2", to: dir + "/f2.txt")
        try fm.createDirectory(atPath: dir + "/d1/inner", withIntermediateDirectories: true)

        try await engine().delete(
            paths: [dir + "/f1.txt", dir + "/f2.txt", dir + "/d1"],
            on: LocalFileSource())

        #expect(!exists(dir + "/f1.txt"))
        #expect(!exists(dir + "/f2.txt"))
        #expect(!exists(dir + "/d1"))
    }

    @Test func makeDirectoryCreatesFolder() async throws {
        let dir = try makeTempDir()
        try await engine().makeDirectory(dir + "/created", on: LocalFileSource())
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: dir + "/created", isDirectory: &isDir))
        #expect(isDir.boolValue)
    }

    @Test func renameMovesWithinSource() async throws {
        let dir = try makeTempDir()
        try write("x", to: dir + "/old.txt")
        try await engine().rename(dir + "/old.txt", to: dir + "/new.txt", on: LocalFileSource())
        #expect(!exists(dir + "/old.txt"))
        #expect(try read(dir + "/new.txt") == "x")
    }
}

// MARK: - Test doubles

/// A destination `FileSource` that delegates everything to a real local backing
/// directory, except that every write handle it hands out throws on its 2nd
/// `write` call. Used to prove a move does not delete the source when the copy
/// fails partway.
private final class FailOnSecondWriteSource: FileSource, @unchecked Sendable {
    private let backing = LocalFileSource()
    private let lock = NSLock()
    private var _writeCount = 0

    let root: String
    init(backing root: String) { self.root = root }

    var writeCount: Int { lock.lock(); defer { lock.unlock() }; return _writeCount }
    // noteWrite() is synchronous, so its unlock() is not in an async context.

    func list(_ path: String) async throws -> [RemoteEntry] { try await backing.list(path) }
    func homeDirectory() async throws -> String { try await backing.homeDirectory() }
    func makeDirectory(_ path: String) async throws { try await backing.makeDirectory(path) }
    func remove(_ path: String, isDirectory: Bool) async throws {
        try await backing.remove(path, isDirectory: isDirectory)
    }
    func rename(_ from: String, to: String) async throws { try await backing.rename(from, to: to) }
    func fileSize(_ path: String) async throws -> Int64 { try await backing.fileSize(path) }
    func openRead(_ path: String) async throws -> FileReadHandle { try await backing.openRead(path) }

    func openWrite(_ path: String) async throws -> FileWriteHandle {
        FailingHandle(parent: self)
    }

    fileprivate func noteWrite() throws {
        lock.lock(); defer { lock.unlock() }
        _writeCount += 1
        if _writeCount >= 2 {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private final class FailingHandle: FileWriteHandle, @unchecked Sendable {
        let parent: FailOnSecondWriteSource
        init(parent: FailOnSecondWriteSource) { self.parent = parent }
        func write(_ data: Data, at offset: UInt64) async throws { try parent.noteWrite() }
        func close() async throws {}
    }
}

/// A `FileSource` that records calls, used as BOTH source and destination so the
/// engine sees one identical instance (same source) and must `rename`.
private final class RenameSpy: FileSource, @unchecked Sendable {
    struct Call: Equatable { let from: String; let to: String }

    private let lock = NSLock()
    private var _renameCalls: [Call] = []
    private var _openReadCount = 0
    private var _openWriteCount = 0
    private var _removeCount = 0

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }; return body()
    }

    var renameCalls: [Call] { withLock { _renameCalls } }
    var openReadCount: Int { withLock { _openReadCount } }
    var openWriteCount: Int { withLock { _openWriteCount } }
    var removeCount: Int { withLock { _removeCount } }

    func list(_ path: String) async throws -> [RemoteEntry] { [] }
    func homeDirectory() async throws -> String { "/" }
    func makeDirectory(_ path: String) async throws {}
    func remove(_ path: String, isDirectory: Bool) async throws {
        withLock { _removeCount += 1 }
    }
    func rename(_ from: String, to: String) async throws {
        withLock { _renameCalls.append(Call(from: from, to: to)) }
    }
    func fileSize(_ path: String) async throws -> Int64 { 0 }
    func openRead(_ path: String) async throws -> FileReadHandle {
        withLock { _openReadCount += 1 }
        return NullHandle()
    }
    func openWrite(_ path: String) async throws -> FileWriteHandle {
        withLock { _openWriteCount += 1 }
        return NullHandle()
    }

    private final class NullHandle: FileReadHandle, FileWriteHandle, @unchecked Sendable {
        func read(offset: UInt64, length: Int) async throws -> Data { Data() }
        func write(_ data: Data, at offset: UInt64) async throws {}
        func close() async throws {}
    }
}
