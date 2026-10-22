import Foundation
import Testing
@testable import FerryKit

/// Data-safety regressions for symbolic links over SFTP (loopback).
///
/// A symlink that points at a directory must be treated as a *link* for any
/// removal decision: removing or moving the link must unlink only the link
/// itself, never recurse into and destroy the link target's contents. The
/// remote has no Trash, so a dereferenced recursive delete is unrecoverable.
@Suite struct TransferSymlinkSafetyTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-symsafe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs `body` against an in-process SFTP server rooted at `root`.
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

    /// Sets up `root/target/important.txt` and a `root/link -> target` symlink.
    private func makeLinkToDir(in root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("target"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: root.appendingPathComponent("target/important.txt"))
        try fm.createSymbolicLink(
            atPath: root.appendingPathComponent("link").path, withDestinationPath: "target")
    }

    private func targetSurvives(_ root: URL) -> Bool {
        let fm = FileManager.default
        let file = root.appendingPathComponent("target/important.txt")
        guard fm.fileExists(atPath: root.appendingPathComponent("target").path),
              let data = try? Data(contentsOf: file) else { return false }
        return String(decoding: data, as: UTF8.self) == "keep"
    }

    /// Deleting a symlink-to-directory must remove ONLY the link; the target
    /// directory and its files survive. (Was: `removeTree` followed the link and
    /// deleted the target's children — unrecoverable on a remote with no Trash.)
    @Test func deleteSymlinkToDirectoryUnlinksOnlyTheLink() async throws {
        let root = try makeTempDir()
        try makeLinkToDir(in: root)

        try await withSession(root: root) { session in
            let engine = TransferEngine { _ in .skip }
            try await engine.delete(paths: ["/link"], on: session)
        }

        #expect(targetSurvives(root), "the link's target directory must not be destroyed")
        // The link itself was unlinked.
        let top = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        #expect(!top.contains("link"))
        #expect(top.contains("target"))
    }

    /// Moving a symlink-to-directory must never recurse into and delete the
    /// target's children. The move may legitimately fail (a directory symlink
    /// cannot be streamed as a leaf file), but the target must stay intact.
    @Test func moveSymlinkToDirectoryPreservesTargetContents() async throws {
        let root = try makeTempDir()
        try makeLinkToDir(in: root)
        let destDir = try makeTempDir()

        try await withSession(root: root) { session in
            let engine = TransferEngine { _ in .skip }
            // Cross-source move (SFTP -> local). Tolerate a thrown error; the
            // invariant under test is only that the target is not destroyed.
            _ = try? await engine.run(TransferRequest(
                kind: .move, items: ["/link"],
                source: session, destination: LocalFileSource(showHidden: true),
                destinationDir: destDir.path))
        }

        #expect(targetSurvives(root), "a move of a dir-symlink must not destroy the target's contents")
    }

    /// A SAME-SOURCE move of a symlink-to-directory renames the link entry
    /// itself — it is moved, not followed and not silently dropped — and must
    /// not hang (opening a directory as a file). The target is untouched.
    @Test func sameSourceMoveOfDirSymlinkRenamesTheLink() async throws {
        let root = try makeTempDir()
        try makeLinkToDir(in: root)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("dest"), withIntermediateDirectories: true)

        try await withSession(root: root) { session in
            let engine = TransferEngine { _ in .skip }
            try await engine.run(TransferRequest(
                kind: .move, items: ["/link"],
                source: session, destination: session,  // same instance => same source
                destinationDir: "/dest"))
        }

        #expect(targetSurvives(root))
        let top = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        #expect(!top.contains("link"))  // the link moved out of root
        let destEntries = (try? FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("dest").path)) ?? []
        #expect(destEntries.contains("link"))  // and now lives under dest
    }

    /// Copying a symlink-to-directory does not follow it: the link target's
    /// contents are never duplicated into the destination. (Ferry does not
    /// follow directory symlinks during a transfer.)
    @Test func copyOfDirSymlinkDoesNotFollowIntoTarget() async throws {
        let root = try makeTempDir()
        try makeLinkToDir(in: root)
        let destDir = try makeTempDir()

        try await withSession(root: root) { session in
            let engine = TransferEngine { _ in .skip }
            try await engine.run(TransferRequest(
                kind: .copy, items: ["/link"],
                source: session, destination: LocalFileSource(showHidden: true),
                destinationDir: destDir.path))
        }

        #expect(targetSurvives(root))
        let destEntries = (try? FileManager.default.contentsOfDirectory(atPath: destDir.path)) ?? []
        #expect(destEntries.isEmpty, "a dir-symlink copy must not duplicate the target's contents")
    }

    /// A same-source move of a dir-symlink onto a name that is already taken
    /// leaves the link in place (a symlink is neither merged nor streamed): no
    /// hang, the target survives, and the colliding entry is untouched.
    @Test func sameSourceMoveOfDirSymlinkOntoTakenNameLeavesLink() async throws {
        let root = try makeTempDir()
        try makeLinkToDir(in: root)
        let dest = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: dest.appendingPathComponent("link"))  // name collision

        try await withSession(root: root) { session in
            let engine = TransferEngine { _ in .skip }
            try await engine.run(TransferRequest(
                kind: .move, items: ["/link"],
                source: session, destination: session,
                destinationDir: "/dest"))
        }

        #expect(targetSurvives(root))
        let top = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        #expect(top.contains("link"))  // left in place; the collision was not streamed
        let collided = try? Data(contentsOf: dest.appendingPathComponent("link"))
        #expect(collided.map { String(decoding: $0, as: UTF8.self) } == "other")  // untouched
    }
}
