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

    /// The file's inode (system file number). A rename preserves it; a
    /// copy-then-delete allocates a new one, so this distinguishes the two.
    private func inode(of path: String) throws -> UInt64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        return (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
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

    // MARK: - Identical-file merge (silent skip)

    /// Counts how many times the conflict callback fires.
    private final class ConflictCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
        func bump() { lock.lock(); _count += 1; lock.unlock() }
    }

    /// Writes `content` to `path` and stamps it with `date` so two copies can be
    /// made byte-identical (same size) and time-identical (same mtime).
    private func writeStamped(_ content: String, to path: String, mtime: Date) throws {
        try write(content, to: path)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: path)
    }

    @Test func identicalFileMergesWithoutPrompting() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/foo", withIntermediateDirectories: false)
        try fm.createDirectory(atPath: dstDir + "/foo", withIntermediateDirectories: false)
        let when = Date(timeIntervalSince1970: 1_600_000_000)
        try writeStamped("SAME", to: srcDir + "/foo/a.txt", mtime: when)
        try writeStamped("SAME", to: dstDir + "/foo/a.txt", mtime: when)
        // A differing sibling still prompts, proving only identical files are skipped.
        try writeStamped("NEW", to: srcDir + "/foo/b.txt", mtime: when)
        try writeStamped("OLD", to: dstDir + "/foo/b.txt", mtime: when.addingTimeInterval(5))

        let calls = ConflictCounter()
        let engine = TransferEngine { _ in calls.bump(); return .skip }
        try await engine.run(TransferRequest(
            kind: .copy, items: [srcDir + "/foo"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(calls.count == 1)                           // only b.txt asked
        #expect(try read(dstDir + "/foo/a.txt") == "SAME")
        #expect(try read(dstDir + "/foo/b.txt") == "OLD")   // skipped
    }

    @Test func identicalFileMoveDropsRedundantSource() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/foo", withIntermediateDirectories: false)
        try fm.createDirectory(atPath: dstDir + "/foo", withIntermediateDirectories: false)
        let when = Date(timeIntervalSince1970: 1_600_000_000)
        try writeStamped("SAME", to: srcDir + "/foo/a.txt", mtime: when)
        try writeStamped("SAME", to: dstDir + "/foo/a.txt", mtime: when)

        let calls = ConflictCounter()
        let engine = TransferEngine { _ in calls.bump(); return .skip }
        try await engine.run(TransferRequest(
            kind: .move, items: [srcDir + "/foo"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(calls.count == 0)                           // never asked
        #expect(try read(dstDir + "/foo/a.txt") == "SAME")  // destination keeps its copy
        #expect(!exists(srcDir + "/foo/a.txt"))             // redundant source removed
        #expect(!exists(srcDir + "/foo"))                   // emptied source dir removed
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

    @Test func localSameVolumeMoveRenamesInsteadOfCopying() async throws {
        // Two separate LocalFileSource values on the same volume: the move must
        // be one atomic rename, not a byte copy of the whole file then a delete.
        // Proven by the inode surviving (a copy would allocate a new one) — the
        // reason a multi-GB .utm should move in a blink, not a long copy.
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        try write("vm-image", to: srcDir + "/win.utm")
        let before = try inode(of: srcDir + "/win.utm")

        try await engine().run(TransferRequest(
            kind: .move, items: [srcDir + "/win.utm"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(!exists(srcDir + "/win.utm"))                   // source gone
        #expect(try read(dstDir + "/win.utm") == "vm-image")    // target present
        #expect(try inode(of: dstDir + "/win.utm") == before)   // same inode => rename
    }

    @Test func localMoveWithCollisionStillResolvesInsteadOfRenaming() async throws {
        // The rename fast path only applies when the destination name is free.
        // A collision must still fall through to the conflict path (here .replace),
        // not throw and not silently skip.
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        try write("NEW", to: srcDir + "/a.txt")
        try write("OLD", to: dstDir + "/a.txt")

        try await engine(.replace).run(TransferRequest(
            kind: .move, items: [srcDir + "/a.txt"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try read(dstDir + "/a.txt") == "NEW")   // replaced via conflict path
        #expect(!exists(srcDir + "/a.txt"))             // source gone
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

    @Test func directoryMovePreservesChildTheCopySkipped() async throws {
        // A streamed move (copy-then-delete) must never delete more than it
        // copied. The source is listed with hidden files filtered out, so
        // `.secret` is never copied; the move must leave it where it is, not
        // blanket-remove the whole tree. The destination is a non-local source
        // wrapper, so this exercises the streamed path and not the local
        // same-volume atomic-rename fast path (covered separately below).
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/foo", withIntermediateDirectories: false)
        try write("visible", to: srcDir + "/foo/visible.txt")
        try write("secret", to: srcDir + "/foo/.secret")

        try await engine().run(TransferRequest(
            kind: .move, items: [srcDir + "/foo"],
            source: LocalFileSource(showHidden: false),
            destination: LocalPassThroughSource(),
            destinationDir: dstDir))

        // The copied child moved; the un-copied child SURVIVES at the source.
        #expect(try read(dstDir + "/foo/visible.txt") == "visible")
        #expect(!exists(srcDir + "/foo/visible.txt"))
        #expect(try read(srcDir + "/foo/.secret") == "secret")  // not destroyed
        #expect(exists(srcDir + "/foo"))                        // dir preserved (rmdir failed)
    }

    @Test func localSameVolumeDirectoryMoveRelocatesWholeBundle() async throws {
        // A local same-volume move of a directory (e.g. a .utm bundle) is one
        // atomic rename of the whole tree — hidden children included, nothing
        // stranded in a half-emptied source. Proven by the directory keeping its
        // inode and a hidden child riding along, not being left behind.
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/vm.utm", withIntermediateDirectories: false)
        try write("disk", to: srcDir + "/vm.utm/data.img")
        try write("cfg", to: srcDir + "/vm.utm/.config")
        let before = try inode(of: srcDir + "/vm.utm")

        try await engine().run(TransferRequest(
            kind: .move, items: [srcDir + "/vm.utm"],
            source: LocalFileSource(showHidden: false), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(!exists(srcDir + "/vm.utm"))                       // source gone entirely
        #expect(try read(dstDir + "/vm.utm/data.img") == "disk")
        #expect(try read(dstDir + "/vm.utm/.config") == "cfg")     // hidden child came along
        #expect(try inode(of: dstDir + "/vm.utm") == before)       // same inode => rename
    }

    @Test func replaceCopyThrowingPartwayLeavesOriginalIntact() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        // New content needs a 2nd write chunk, which the destination fails.
        try Data((0..<200_000).map { UInt8($0 % 251) })
            .write(to: URL(fileURLWithPath: srcDir + "/a.txt"))
        try write("ORIGINAL", to: dstDir + "/a.txt")

        let failingDest = FailOnSecondWriteSource(backing: dstDir)

        await #expect(throws: (any Error).self) {
            try await self.engine(.replace).run(TransferRequest(
                kind: .copy, items: [srcDir + "/a.txt"],
                source: LocalFileSource(), destination: failingDest,
                destinationDir: dstDir))
        }

        // The replace streamed to a temp and failed before any swap, so the
        // pre-existing destination file is untouched.
        #expect(try read(dstDir + "/a.txt") == "ORIGINAL")
    }

    @Test func symlinkDirectoryCycleTerminates() async throws {
        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: srcDir + "/A", withIntermediateDirectories: false)
        try write("hi", to: srcDir + "/A/real.txt")
        // A/loop -> A : a directory symlink pointing at its own parent.
        try fm.createSymbolicLink(atPath: srcDir + "/A/loop", withDestinationPath: srcDir + "/A")

        // Must terminate (not recurse forever); regular contents still copied.
        try await engine().run(TransferRequest(
            kind: .copy, items: [srcDir + "/A"],
            source: LocalFileSource(), destination: LocalFileSource(),
            destinationDir: dstDir))

        #expect(try read(dstDir + "/A/real.txt") == "hi")
        #expect(!exists(dstDir + "/A/loop"))  // symlinked dir skipped, not followed
    }

    @Test func sameSourceMoveIntoExistingDirMerges() async throws {
        // Same-source move whose destination dir already exists must MERGE, not
        // fail on a bare rename.
        let shared = SharedLocalSource()
        let root = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/foo", withIntermediateDirectories: false)
        try write("src-a", to: root + "/foo/a.txt")
        try fm.createDirectory(atPath: root + "/dest/foo", withIntermediateDirectories: true)
        try write("keep", to: root + "/dest/foo/keep.txt")

        try await engine().run(TransferRequest(
            kind: .move, items: [root + "/foo"],
            source: shared, destination: shared,   // same instance => same source
            destinationDir: root + "/dest"))

        #expect(try read(root + "/dest/foo/keep.txt") == "keep")  // pre-existing survives
        #expect(try read(root + "/dest/foo/a.txt") == "src-a")    // merged in
        #expect(!exists(root + "/foo"))                           // source moved away
    }

    @Test func sameSourceMoveOntoItselfIsNoOp() async throws {
        // Moving an item into the directory it already lives in: target == source.
        // Must be a no-op, never copy-over-self-then-delete (total loss on SFTP).
        let shared = SharedLocalSource()
        let root = try makeTempDir()
        let fm = FileManager.default
        try write("keep-me", to: root + "/file.txt")
        try fm.createDirectory(atPath: root + "/dir", withIntermediateDirectories: false)
        try write("child", to: root + "/dir/c.txt")

        // Resolver would say .replace if it were ever consulted — it must not be.
        let engine = TransferEngine { _ in .replace }

        try await engine.run(TransferRequest(
            kind: .move, items: [root + "/file.txt", root + "/dir"],
            source: shared, destination: shared,
            destinationDir: root))  // its own current parent

        #expect(try read(root + "/file.txt") == "keep-me")   // file intact
        #expect(try read(root + "/dir/c.txt") == "child")     // dir + child intact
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
    func removeEmptyDirectory(_ path: String) async throws {
        try await backing.removeEmptyDirectory(path)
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

/// A `FileSource` that forwards every call to a real local backing directory but
/// is NOT itself a `LocalFileSource`, so the engine's local same-volume
/// atomic-rename fast path (which requires both endpoints to be `LocalFileSource`)
/// does not apply and the streamed copy-then-delete path runs instead.
private final class LocalPassThroughSource: FileSource, @unchecked Sendable {
    private let backing = LocalFileSource()
    func list(_ path: String) async throws -> [RemoteEntry] { try await backing.list(path) }
    func homeDirectory() async throws -> String { try await backing.homeDirectory() }
    func makeDirectory(_ path: String) async throws { try await backing.makeDirectory(path) }
    func remove(_ path: String, isDirectory: Bool) async throws {
        try await backing.remove(path, isDirectory: isDirectory)
    }
    func removeEmptyDirectory(_ path: String) async throws {
        try await backing.removeEmptyDirectory(path)
    }
    func rename(_ from: String, to: String) async throws { try await backing.rename(from, to: to) }
    func fileSize(_ path: String) async throws -> Int64 { try await backing.fileSize(path) }
    func openRead(_ path: String) async throws -> FileReadHandle { try await backing.openRead(path) }
    func openWrite(_ path: String) async throws -> FileWriteHandle { try await backing.openWrite(path) }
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
    func removeEmptyDirectory(_ path: String) async throws {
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

/// A reference-type `FileSource` over the local file system, used as BOTH source
/// and destination so the engine recognises one identical instance (same
/// source) — `LocalFileSource` is a struct and never would.
private final class SharedLocalSource: FileSource, @unchecked Sendable {
    private let backing = LocalFileSource()

    func list(_ path: String) async throws -> [RemoteEntry] { try await backing.list(path) }
    func homeDirectory() async throws -> String { try await backing.homeDirectory() }
    func makeDirectory(_ path: String) async throws { try await backing.makeDirectory(path) }
    func remove(_ path: String, isDirectory: Bool) async throws {
        try await backing.remove(path, isDirectory: isDirectory)
    }
    func removeEmptyDirectory(_ path: String) async throws {
        try await backing.removeEmptyDirectory(path)
    }
    func rename(_ from: String, to: String) async throws { try await backing.rename(from, to: to) }
    func fileSize(_ path: String) async throws -> Int64 { try await backing.fileSize(path) }
    func openRead(_ path: String) async throws -> FileReadHandle { try await backing.openRead(path) }
    func openWrite(_ path: String) async throws -> FileWriteHandle { try await backing.openWrite(path) }
}
