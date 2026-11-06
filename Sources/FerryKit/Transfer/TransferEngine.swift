import Foundation

/// Carries out copy / move / delete / makeDirectory / rename across one or two
/// `FileSource`s.
///
/// Safety-critical semantics (never lose data):
/// - Directory copy/move into an existing same-name directory is a **recursive
///   merge**: the target directory is created only if absent, then entries are
///   copied in; a pre-existing target file the source lacks is left untouched.
///   The target directory is never deleted to "replace" it.
/// - A leaf-file name collision asks `resolveConflict`: `.skip` leaves the
///   target file as-is, `.replace` overwrites just that file, `.keepBoth`
///   writes under a non-colliding name. Only leaf files prompt; directories
///   merge.
/// - A directory **move** deletes the source one child at a time, and only
///   *after* that child has been copied (copy-set == delete-set). The emptied
///   source directory is then removed with a non-recursive `removeEmptyDirectory`,
///   so a child the copy step did not visit (e.g. a listing-filtered dotfile)
///   is never destroyed — the `rmdir` simply fails and the directory survives.
/// - A leaf **move** deletes the source only after its copy fully succeeds. If
///   any part of a copy throws, nothing is deleted and the source stays intact.
/// - A move whose source and destination are the *same* `FileSource` is a
///   `rename` when the destination name is free; when the destination already
///   exists it falls back to the merge/conflict path (so a same-source move
///   into an existing same-name directory still merges).
/// - A move between two *local* `FileSource`s on the same mounted volume is
///   likewise one atomic `rename` when the destination path is free (no byte
///   copy, inode preserved); a cross-volume local move, or a taken name, keeps
///   the streamed copy-then-delete path.
///
/// Byte copies are streamed chunk-by-chunk to a temp sibling and atomically
/// swapped into place, so a mid-copy failure never damages a pre-existing
/// destination file. A whole file is never read into memory.
public actor TransferEngine {
    /// Chunk size for streaming copies (64 KiB).
    private static let chunkSize = 64 * 1024
    /// Hard cap on directory-recursion depth; a backstop against pathological
    /// nesting. Symlinked directories are not followed (see `transferDirectory`),
    /// so symlink cycles terminate well before this.
    private static let maxDepth = 256

    private let resolveConflict: (String) async -> ConflictResolution
    private let onProgress: (@Sendable (TransferProgress) -> Void)?

    // Serial queue: every job awaits the previous one, so requests run one at
    // a time, in enqueue order.
    private var tail: Task<Void, Never>?
    private var jobs: [UUID: Task<Void, Error>] = [:]

    // Per-request state (valid only while a job runs; jobs are serial).
    private var completedBytes = 0
    private var totalBytes = 0
    private var createdDirs: [(path: String, source: FileSource)] = []

    public init(
        resolveConflict: @escaping (String) async -> ConflictResolution,
        onProgress: (@Sendable (TransferProgress) -> Void)? = nil
    ) {
        self.resolveConflict = resolveConflict
        self.onProgress = onProgress
    }

    // MARK: - Queue and cancellation

    /// Queues `req` behind any earlier requests and returns immediately.
    /// Requests run strictly one at a time, in the order they were enqueued.
    public func enqueue(_ req: TransferRequest) -> TransferJob {
        let prev = tail
        let id = UUID()
        let job = Task<Void, Error> {
            await prev?.value
            defer { Task { await self.jobFinished(id) } }
            try Task.checkCancellation()
            try await self.perform(req)
        }
        jobs[id] = job
        tail = Task { _ = await job.result }
        return TransferJob(task: job)
    }

    private func jobFinished(_ id: UUID) {
        jobs[id] = nil
    }

    /// Cancels the in-flight request and every request still queued. The
    /// in-flight copy stops at its next chunk boundary, removes the partial
    /// temp file it was writing (a pre-existing destination file is never
    /// touched), and removes directories it created that are still empty.
    public func cancel() {
        for job in jobs.values { job.cancel() }
    }

    // MARK: - Public operations

    /// Runs `req` through the serial queue and waits for it to finish.
    public func run(_ req: TransferRequest) async throws {
        try await enqueue(req).wait()
    }

    private func perform(_ req: TransferRequest) async throws {
        completedBytes = 0
        totalBytes = 0
        createdDirs = []
        do {
            totalBytes = try await scanTotal(req)
            try await execute(req)
        } catch {
            if Task.isCancelled {
                await cleanUpCreatedDirectories()
            }
            throw error
        }
        report(currentItem: req.items.last ?? "")
    }

    private func execute(_ req: TransferRequest) async throws {
        let sameSource = Self.isSameSource(req.source, req.destination)

        for item in req.items {
            try Task.checkCancellation()
            let name = Self.baseName(item)
            let destPath = Self.join(req.destinationDir, name)

            // A symlink that resolves to a directory is not followed by a
            // top-level copy or cross-source move, exactly as `transferDirectory`
            // leaves such links when it meets them in recursion. Streaming one as
            // a leaf opens a directory as a file (which never returns a usable
            // read), and following it would copy — or, on a move, recurse-delete
            // — the link target's contents (unrecoverable on a remote with no
            // Trash); skipping leaves both the link and its target intact.
            // A SAME-SOURCE move is exempt: it renames the link entry itself
            // (`moveSameSource`), which moves the link without following it and
            // must not be turned into a silent no-op. Tolerate a lookup that
            // can't resolve the item (e.g. a source whose listing doesn't
            // enumerate it): treat it as not-a-dir-symlink and let the normal
            // path handle — or surface — it.
            if !(req.kind == .move && sameSource),
               (try? await isSymlinkToDirectory(item, on: req.source)) == true { continue }

            // Refuse to copy/move a directory into itself or one of its own
            // descendants (same filesystem only) — that recurses into the
            // growing destination until the depth cap. A clean error beats a
            // `maxDepthExceeded` backstop. Cross-source (e.g. two hosts) with an
            // identical path is unrelated and allowed.
            if Self.sameFilesystem(req.source, req.destination),
               Self.isDescendantOrEqual(req.destinationDir, of: item),
               try await isDirectory(item, on: req.source) {
                throw TransferError.destinationInsideSource(item)
            }

            switch req.kind {
            case .copy:
                if try await isDirectory(item, on: req.source) {
                    try await transferDirectory(
                        from: item, on: req.source, to: destPath, on: req.destination,
                        deletingSource: false, depth: 0)
                } else {
                    _ = try await copyLeafFile(
                        name: name, from: item, on: req.source,
                        intoDir: req.destinationDir, on: req.destination)
                }

            case .move where sameSource:
                try await moveSameSource(
                    item, named: name, to: destPath,
                    inDir: req.destinationDir, on: req.source)

            case .move:
                // A local move to the SAME volume is one atomic rename: no byte
                // copy, no transient doubling of disk use, and the item keeps its
                // inode. This is the fast path a value-type `LocalFileSource` never
                // reached through `isSameSource` (reference identity), so a local
                // move used to byte-copy then delete the source to Trash — slow and
                // wasteful for a multi-GB file. Gated on the same mounted volume (a
                // cross-volume local move keeps the streamed path below, which stays
                // cancellable, reports progress, and Trashes the source) and a free
                // destination path (`rename(2)` must not clobber; a taken name falls
                // through to the conflict/merge path). A move onto the item's own
                // location is a no-op.
                if Self.localSameVolume(
                    req.source, req.destination, itemPath: item, destDir: req.destinationDir) {
                    if Self.samePath(item, destPath) { continue }
                    if !FileManager.default.fileExists(atPath: destPath) {
                        try await req.destination.rename(item, to: destPath)
                        continue
                    }
                }
                // Removal semantics: a symlink is treated as a non-directory so a
                // move unlinks only the link, never recurse-deletes its target.
                if try await removalIsDirectory(item, on: req.source) {
                    // Deletes each copied child, then rmdirs the empty source.
                    try await transferDirectory(
                        from: item, on: req.source, to: destPath, on: req.destination,
                        deletingSource: true, depth: 0)
                } else {
                    let copied = try await copyLeafFile(
                        name: name, from: item, on: req.source,
                        intoDir: req.destinationDir, on: req.destination)
                    // Delete the source only after the copy fully succeeded.
                    if copied {
                        try await req.source.remove(item, isDirectory: false)
                    }
                }
            }
        }
    }

    // MARK: - Progress

    private func report(currentItem: String) {
        if completedBytes > totalBytes { totalBytes = completedBytes }
        onProgress?(TransferProgress(
            completedBytes: completedBytes, totalBytes: totalBytes, currentItem: currentItem))
    }

    /// Sums the bytes `execute` will move, so progress has a denominator up
    /// front. Items handled by a bare rename (or a same-path no-op) move no
    /// bytes and count as zero.
    private func scanTotal(_ req: TransferRequest) async throws -> Int {
        let sameSource = Self.isSameSource(req.source, req.destination)
        var total = 0
        for item in req.items {
            // `execute` skips a top-level dir-symlink (except on a same-source
            // move, which renames the link), so it moves no bytes: don't scan
            // through the link and count the target's contents.
            if !(req.kind == .move && sameSource),
               (try? await isSymlinkToDirectory(item, on: req.source)) == true { continue }
            if req.kind == .move && sameSource {
                let name = Self.baseName(item)
                if Self.samePath(item, Self.join(req.destinationDir, name)) { continue }
                let existing = try await req.source.list(req.destinationDir)
                if !existing.contains(where: { $0.name == name }) { continue }
                // Name is taken: moveSameSource leaves a dir-symlink in place
                // (neither merged nor streamed), so it moves no bytes — don't
                // scan through the link and overstate the total.
                if (try? await isSymlinkToDirectory(item, on: req.source)) == true { continue }
            }
            total += try await scanSize(item, on: req.source, depth: 0)
        }
        return total
    }

    private func scanSize(_ path: String, on source: FileSource, depth: Int) async throws -> Int {
        guard depth <= Self.maxDepth else { throw TransferError.maxDepthExceeded(path) }
        try Task.checkCancellation()
        if !(try await isDirectory(path, on: source)) {
            return Int(try await source.fileSize(path))
        }
        var total = 0
        for entry in try await source.list(path) {
            if entry.isSymlink && entry.resolvedIsDirectory { continue }
            if entry.resolvedIsDirectory {
                total += try await scanSize(entry.path, on: source, depth: depth + 1)
            } else if entry.isSymlink {
                total += Int(try await source.fileSize(entry.path))
            } else {
                total += Int(entry.size)
            }
        }
        return total
    }

    /// After a cancel, removes directories this request created, deepest
    /// first, with the non-recursive `removeEmptyDirectory`: one that already
    /// holds copied files simply fails to go and is kept.
    private func cleanUpCreatedDirectories() async {
        for dir in createdDirs.reversed() {
            try? await dir.source.removeEmptyDirectory(dir.path)
        }
        createdDirs = []
    }

    public func delete(paths: [String], on src: FileSource) async throws {
        for path in paths {
            // Removal semantics: a symlink-to-directory must be unlinked as a
            // link, never recurse-deleted (which would follow the link and
            // destroy the target's contents — unrecoverable on a remote).
            let isDir = try await removalIsDirectory(path, on: src)
            try await src.remove(path, isDirectory: isDir)
        }
    }

    public func makeDirectory(_ path: String, on source: FileSource) async throws {
        try await source.makeDirectory(path)
    }

    public func rename(_ from: String, to: String, on source: FileSource) async throws {
        try await source.rename(from, to: to)
    }

    // MARK: - Same-source move

    /// A same-source move: a bare `rename` when the destination name is free,
    /// otherwise the merge/conflict path (copy-then-delete). This keeps
    /// "move into an existing same-name directory = recursive merge" true even
    /// when source and destination are the same file source, where a bare
    /// `rename` onto an existing name would fail.
    private func moveSameSource(
        _ item: String, named name: String, to destPath: String,
        inDir destDir: String, on source: FileSource
    ) async throws {
        // Moving an item into the directory it already lives in: the target IS
        // the source. A no-op — anything else would copy the item over itself
        // and then delete it (on SFTP, with no Trash, that is total loss).
        if Self.samePath(item, destPath) { return }

        let existing = try await source.list(destDir)
        guard existing.contains(where: { $0.name == name }) else {
            try await source.rename(item, to: destPath)
            return
        }
        // The destination name is taken. A symlink-to-directory can be neither
        // merged (it is not a real directory) nor streamed as a leaf (that opens
        // a directory as a file, which never returns), so leave the link in
        // place rather than hang or recurse into its target.
        if try await isSymlinkToDirectory(item, on: source) { return }
        // Removal semantics: a symlink is a non-directory here, so the
        // copy-then-delete path unlinks only the link, never its target.
        if try await removalIsDirectory(item, on: source) {
            try await transferDirectory(
                from: item, on: source, to: destPath, on: source,
                deletingSource: true, depth: 0)
        } else {
            let copied = try await copyLeafFile(
                name: name, from: item, on: source, intoDir: destDir, on: source)
            if copied {
                try await source.remove(item, isDirectory: false)
            }
        }
    }

    // MARK: - Directory transfer (recursive merge; optional per-child delete)

    /// Copies a directory into `destPath`, merging into it if it already exists
    /// (never deleting the existing target directory). When `deletingSource` is
    /// true (a move) each child is deleted from the source immediately after it
    /// is copied, and the emptied source directory is then removed with a
    /// non-recursive `removeEmptyDirectory` — which fails (and so preserves the
    /// directory) if any un-copied child remains.
    private func transferDirectory(
        from srcPath: String, on srcSource: FileSource,
        to destPath: String, on destSource: FileSource,
        deletingSource: Bool, depth: Int
    ) async throws {
        guard depth <= Self.maxDepth else {
            throw TransferError.maxDepthExceeded(srcPath)
        }

        try await ensureDirectory(destPath, on: destSource)

        let entries = try await srcSource.list(srcPath)
        for entry in entries {
            // Never follow a symbolic link that resolves to a directory: doing
            // so would copy the link target's contents and, for a link that
            // points at an ancestor, recurse forever. Skipping it also means a
            // move leaves it in place (not deleted), which the final rmdir then
            // preserves.
            if entry.isSymlink && entry.resolvedIsDirectory { continue }

            let childDest = Self.join(destPath, entry.name)
            if entry.resolvedIsDirectory {
                try await transferDirectory(
                    from: entry.path, on: srcSource, to: childDest, on: destSource,
                    deletingSource: deletingSource, depth: depth + 1)
            } else {
                let copied = try await copyLeafFile(
                    name: entry.name, from: entry.path, on: srcSource,
                    intoDir: destPath, on: destSource, sourceEntry: entry)
                if deletingSource && copied {
                    try await srcSource.remove(entry.path, isDirectory: false)
                }
            }
        }

        if deletingSource {
            // Non-recursive: removes the source dir only if now empty. If an
            // un-copied (e.g. filtered) child remains, this fails and the
            // directory — with that child — survives. Failure is not fatal to
            // the move of the children that did succeed.
            try? await srcSource.removeEmptyDirectory(srcPath)
        }
    }

    /// Ensures a directory exists at `path`, merging if it is already a
    /// directory. Throws rather than clobber a file of the same name (that
    /// would lose data).
    private func ensureDirectory(_ path: String, on source: FileSource) async throws {
        let parent = Self.parentDir(path)
        let name = Self.baseName(path)
        let existing = try await source.list(parent)
        if let match = existing.first(where: { $0.name == name }) {
            if match.resolvedIsDirectory {
                return  // merge into existing directory
            }
            throw TransferError.directoryOverFileConflict(path)
        }
        try await source.makeDirectory(path)
        createdDirs.append((path, source))
    }

    // MARK: - Leaf-file copy (collision handling)

    /// Copies one leaf file into `destDir`, resolving a name collision via
    /// `resolveConflict`. Returns whether the source may be deleted by a move:
    /// true when the bytes are now at the destination (copied, or already there
    /// as an identical copy), false only for `.skip`.
    ///
    /// `sourceEntry`, when known (the recursive directory-merge path), lets an
    /// already-identical collision — same size and same modification time — skip
    /// silently with no prompt. Merging a folder into another copy of itself is
    /// mostly identical files, so this removes the bulk of the conflict dialogs;
    /// on a move the redundant source is still dropped, completing the merge.
    @discardableResult
    private func copyLeafFile(
        name: String, from srcPath: String, on srcSource: FileSource,
        intoDir destDir: String, on destSource: FileSource,
        sourceEntry: RemoteEntry? = nil
    ) async throws -> Bool {
        let existing = try await destSource.list(destDir)
        guard let match = existing.first(where: { $0.name == name }) else {
            // No collision: copy straight in.
            try await streamCopyAtomic(
                from: srcPath, on: srcSource, to: Self.join(destDir, name),
                replacing: nil, on: destSource)
            return true
        }

        // Identical file already at the destination: no prompt, no copy. The
        // destination holds the same bytes, so a move may still drop the source.
        if let sourceEntry, !match.resolvedIsDirectory,
           sourceEntry.size == match.size, sourceEntry.modified == match.modified {
            completedBytes += Int(match.size)
            report(currentItem: srcPath)
            return true
        }

        let destPath = Self.join(destDir, name)
        switch await resolveConflict(destPath) {
        case .skip:
            // Nothing is copied, but the file was counted in the total.
            completedBytes += Int(try await srcSource.fileSize(srcPath))
            report(currentItem: srcPath)
            return false  // leave the target as-is; nothing copied
        case .replace:
            try await streamCopyAtomic(
                from: srcPath, on: srcSource, to: destPath,
                replacing: match.resolvedIsDirectory, on: destSource)
            return true
        case .keepBoth:
            let unique = Self.nonCollidingName(name, existing: Set(existing.map(\.name)))
            try await streamCopyAtomic(
                from: srcPath, on: srcSource, to: Self.join(destDir, unique),
                replacing: nil, on: destSource)
            return true
        }
    }

    /// Streams one file's bytes to a temp sibling, then atomically swaps it onto
    /// `destPath`. Because the destination file is only touched *after* the full
    /// stream and `close()` succeed, a mid-copy failure leaves any pre-existing
    /// destination file intact; the partial temp is cleaned up.
    ///
    /// - Parameter replacing: `nil` when `destPath` must not already exist;
    ///   otherwise whether the existing entry being replaced is a directory.
    private func streamCopyAtomic(
        from srcPath: String, on srcSource: FileSource,
        to destPath: String, replacing existingIsDir: Bool?,
        on destSource: FileSource
    ) async throws {
        let destDir = Self.parentDir(destPath)
        let tempPath = Self.join(destDir, ".ferry-tmp." + UUID().uuidString)

        let reader = try await srcSource.openRead(srcPath)
        let writer: FileWriteHandle
        do {
            writer = try await destSource.openWrite(tempPath)
        } catch {
            try? await reader.close()
            throw error
        }

        do {
            var offset: UInt64 = 0
            report(currentItem: srcPath)
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(offset: offset, length: Self.chunkSize)
                if chunk.isEmpty { break }  // EOF
                try await writer.write(chunk, at: offset)
                offset += UInt64(chunk.count)
                completedBytes += chunk.count
                report(currentItem: srcPath)
            }
            try await writer.close()
            try await reader.close()
            // Last chance to abort: the swap below is not interruptible, and
            // an abort here still drops the temp via the handler.
            try Task.checkCancellation()
        } catch {
            try? await writer.close()
            try? await reader.close()
            try? await destSource.remove(tempPath, isDirectory: false)  // drop partial temp
            throw error
        }

        // Swap in. The source is fully copied by now, so removing the old
        // destination (local sources move it to Trash) is safe.
        if let existingIsDir {
            try await destSource.remove(destPath, isDirectory: existingIsDir)
        }
        do {
            try await destSource.rename(tempPath, to: destPath)
        } catch {
            // The old destination may already be gone (removed just above). Do
            // NOT delete the temp — it holds the fully-copied new content and
            // is now the user's only complete copy. Keep it and surface the
            // error rather than leaving them with neither file.
            throw error
        }
    }

    // MARK: - Stat

    /// Looks up `path`'s entry from its parent listing (the `FileSource`
    /// protocol has no single-path stat). Throws `TransferError.notFound` if the
    /// parent listing has no such entry.
    private func lookup(_ path: String, on source: FileSource) async throws -> RemoteEntry {
        let parent = Self.parentDir(path)
        let name = Self.baseName(path)
        let entries = try await source.list(parent)
        guard let entry = entries.first(where: { $0.name == name }) else {
            throw TransferError.notFound(path)
        }
        return entry
    }

    /// Whether navigation/copy should treat `path` as a directory — true for a
    /// symlink that resolves to a directory. Use this to decide recursion.
    private func isDirectory(_ path: String, on source: FileSource) async throws -> Bool {
        try await lookup(path, on: source).resolvedIsDirectory
    }

    /// Whether `path` must be *removed* as a directory. A symlink is never a
    /// directory here: this uses the raw lstat directory bit and excludes
    /// symlinks, so removing a symlink-to-directory unlinks only the link and
    /// never follows it into (and destroys) the link target's contents.
    private func removalIsDirectory(_ path: String, on source: FileSource) async throws -> Bool {
        let entry = try await lookup(path, on: source)
        return entry.isDirectory && !entry.isSymlink
    }

    /// Whether `path` is a symbolic link that resolves to a directory. Such a
    /// link is never followed at the top level of a copy/move/scan, matching how
    /// `transferDirectory` skips it in recursion: following it would traverse
    /// into the link target's contents, and streaming it as a leaf would open a
    /// directory as a file.
    private func isSymlinkToDirectory(_ path: String, on source: FileSource) async throws -> Bool {
        let entry = try await lookup(path, on: source)
        return entry.isSymlink && entry.resolvedIsDirectory
    }

    // MARK: - Path helpers

    private static func baseName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private static func parentDir(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private static func join(_ dir: String, _ name: String) -> String {
        dir == "/" ? "/" + name : dir + "/" + name
    }

    /// Strips a trailing slash (keeping a lone "/").
    private static func normalize(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Whether two paths name the same location, ignoring a trailing slash.
    private static func samePath(_ a: String, _ b: String) -> Bool {
        normalize(a) == normalize(b)
    }

    /// Whether `candidate` is `ancestor` itself or a path nested inside it,
    /// compared component-wise (so `/a/bc` is not "inside" `/a/b`).
    private static func isDescendantOrEqual(_ candidate: String, of ancestor: String) -> Bool {
        let a = normalize(ancestor)
        let c = normalize(candidate)
        if c == a { return true }
        return c.hasPrefix(a == "/" ? "/" : a + "/")
    }

    /// Whether `a` and `b` are backed by the same filesystem, so a path-based
    /// ancestor check is meaningful. True when they are the identical source
    /// instance, or both are the local filesystem. Two different remote hosts
    /// are not the same filesystem even when a path string matches.
    private static func sameFilesystem(_ a: FileSource, _ b: FileSource) -> Bool {
        isSameSource(a, b) || (a is LocalFileSource && b is LocalFileSource)
    }

    /// Picks a name not in `existing`, macOS-style: `foo copy.txt`,
    /// `foo copy 2.txt`, …
    private static func nonCollidingName(_ name: String, existing: Set<String>) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension

        func candidate(_ n: Int) -> String {
            let base = n == 1 ? "\(stem) copy" : "\(stem) copy \(n)"
            return ext.isEmpty ? base : "\(base).\(ext)"
        }

        var n = 1
        var result = candidate(n)
        while existing.contains(result) {
            n += 1
            result = candidate(n)
        }
        return result
    }

    /// Two `FileSource`s are the "same source" only when they are the identical
    /// reference. Reference-type sources (e.g. one `SFTPSession` passed as both
    /// endpoints) compare equal and take the `moveSameSource` `rename` fast path.
    /// `LocalFileSource` is a value type, so boxing it yields a fresh object every
    /// time and this is always false — two local sources are never "the same
    /// source" here. Their own same-volume rename fast path is `localSameVolume`
    /// (used directly in the `.move` dispatch); everything else about two local
    /// sources is moved by the always-safe copy-then-delete-to-Trash path.
    private static func isSameSource(_ a: FileSource, _ b: FileSource) -> Bool {
        (a as AnyObject) === (b as AnyObject)
    }

    /// Whether a move from `itemPath` into `destDir` can be one atomic
    /// `rename(2)`: both endpoints are the local file system and the two paths
    /// lie on the same mounted volume. A cross-volume local move returns false,
    /// so it keeps the streamed copy-then-delete path (which `FileManager`'s own
    /// cross-volume move would do anyway, but without progress, cancellation, or
    /// Trashing the source).
    private static func localSameVolume(
        _ a: FileSource, _ b: FileSource, itemPath: String, destDir: String
    ) -> Bool {
        guard a is LocalFileSource, b is LocalFileSource else { return false }
        let key: Set<URLResourceKey> = [.volumeIdentifierKey]
        guard
            let va = try? URL(fileURLWithPath: itemPath)
                .resourceValues(forKeys: key).volumeIdentifier,
            let vb = try? URL(fileURLWithPath: destDir)
                .resourceValues(forKeys: key).volumeIdentifier
        else { return false }
        return (va as AnyObject).isEqual(vb)
    }
}
