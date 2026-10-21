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
/// - `move` copies the whole item first and deletes the source **only after**
///   the copy fully succeeds. If any part of the copy throws, nothing is
///   deleted and the source stays intact. A move whose source and destination
///   are the *same* `FileSource` is a `rename` (no byte copy, no delete).
///
/// Byte copies are streamed chunk-by-chunk; a whole file is never read into
/// memory.
public actor TransferEngine {
    /// Chunk size for streaming copies (64 KiB).
    private static let chunkSize = 64 * 1024

    private let resolveConflict: (String) async -> ConflictResolution

    public init(resolveConflict: @escaping (String) async -> ConflictResolution) {
        self.resolveConflict = resolveConflict
    }

    // MARK: - Public operations

    public func run(_ req: TransferRequest) async throws {
        let sameSource = Self.isSameSource(req.source, req.destination)

        for item in req.items {
            let name = Self.baseName(item)
            let destPath = Self.join(req.destinationDir, name)

            // Same-source move is a pure rename: no byte copy, no delete-after.
            if req.kind == .move && sameSource {
                try await req.destination.rename(item, to: destPath)
                continue
            }

            let itemIsDir = try await isDirectory(item, on: req.source)

            // Copy the whole item first. If this throws, we fall out of the
            // loop before any source removal below — source stays intact.
            if itemIsDir {
                try await copyDirectory(
                    from: item, on: req.source,
                    to: destPath, on: req.destination)
            } else {
                try await copyLeafFile(
                    name: name, from: item, on: req.source,
                    intoDir: req.destinationDir, on: req.destination)
            }

            // Move: delete the source ONLY after the copy above fully succeeded.
            if req.kind == .move {
                try await req.source.remove(item, isDirectory: itemIsDir)
            }
        }
    }

    public func delete(paths: [String], on src: FileSource) async throws {
        for path in paths {
            let isDir = try await isDirectory(path, on: src)
            try await src.remove(path, isDirectory: isDir)
        }
    }

    public func makeDirectory(_ path: String, on source: FileSource) async throws {
        try await source.makeDirectory(path)
    }

    public func rename(_ from: String, to: String, on source: FileSource) async throws {
        try await source.rename(from, to: to)
    }

    // MARK: - Directory copy (recursive merge)

    private func copyDirectory(
        from srcPath: String, on srcSource: FileSource,
        to destPath: String, on destSource: FileSource
    ) async throws {
        // Create the target dir if absent; merge into it if it already exists.
        // Never delete an existing target directory.
        try await ensureDirectory(destPath, on: destSource)

        let entries = try await srcSource.list(srcPath)
        for entry in entries {
            let childDest = Self.join(destPath, entry.name)
            if entry.resolvedIsDirectory {
                try await copyDirectory(
                    from: entry.path, on: srcSource,
                    to: childDest, on: destSource)
            } else {
                try await copyLeafFile(
                    name: entry.name, from: entry.path, on: srcSource,
                    intoDir: destPath, on: destSource)
            }
        }
    }

    /// Ensures a directory exists at `path`, merging if it is already a
    /// directory. Throws rather than clobber a file of the same name (that
    /// would lose data).
    private func ensureDirectory(_ path: String, on source: FileSource) async throws {
        let parent = Self.parentDir(path)
        let name = Self.baseName(path)
        let existing = (try? await source.list(parent)) ?? []
        if let match = existing.first(where: { $0.name == name }) {
            if match.resolvedIsDirectory {
                return  // merge into existing directory
            }
            throw TransferError.directoryOverFileConflict(path)
        }
        try await source.makeDirectory(path)
    }

    // MARK: - Leaf-file copy (collision handling)

    private func copyLeafFile(
        name: String, from srcPath: String, on srcSource: FileSource,
        intoDir destDir: String, on destSource: FileSource
    ) async throws {
        let existing = (try? await destSource.list(destDir)) ?? []
        let existingNames = Set(existing.map(\.name))

        guard existingNames.contains(name) else {
            // No collision: copy straight in.
            try await copyFileBytes(
                from: srcPath, on: srcSource,
                to: Self.join(destDir, name), on: destSource)
            return
        }

        let destPath = Self.join(destDir, name)
        switch await resolveConflict(destPath) {
        case .skip:
            return  // leave the target as-is
        case .replace:
            // openWrite create+truncates, so this overwrites just this file.
            try await copyFileBytes(
                from: srcPath, on: srcSource, to: destPath, on: destSource)
        case .keepBoth:
            let unique = Self.nonCollidingName(name, existing: existingNames)
            try await copyFileBytes(
                from: srcPath, on: srcSource,
                to: Self.join(destDir, unique), on: destSource)
        }
    }

    /// Streams the bytes of one file through chunked read/write handles. On any
    /// failure both handles are closed and the error is rethrown, so callers
    /// (notably `move`) can rely on throwing to mean "copy did not succeed".
    private func copyFileBytes(
        from srcPath: String, on srcSource: FileSource,
        to destPath: String, on destSource: FileSource
    ) async throws {
        let reader = try await srcSource.openRead(srcPath)
        let writer: FileWriteHandle
        do {
            writer = try await destSource.openWrite(destPath)
        } catch {
            try? await reader.close()
            throw error
        }

        var offset: UInt64 = 0
        do {
            while true {
                let chunk = try await reader.read(offset: offset, length: Self.chunkSize)
                if chunk.isEmpty { break }  // EOF
                try await writer.write(chunk, at: offset)
                offset += UInt64(chunk.count)
            }
        } catch {
            try? await reader.close()
            try? await writer.close()
            throw error
        }

        try await writer.close()
        try await reader.close()
    }

    // MARK: - Stat

    /// Whether `path` names a directory, determined from its parent listing
    /// (the `FileSource` protocol has no single-path stat). Throws
    /// `TransferError.notFound` if the parent listing has no such entry.
    private func isDirectory(_ path: String, on source: FileSource) async throws -> Bool {
        let parent = Self.parentDir(path)
        let name = Self.baseName(path)
        let entries = try await source.list(parent)
        guard let entry = entries.first(where: { $0.name == name }) else {
            throw TransferError.notFound(path)
        }
        return entry.resolvedIsDirectory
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

    /// Two `FileSource`s are the "same source" when they are the identical
    /// reference. Boxing a value type (e.g. two `LocalFileSource`s) yields
    /// distinct boxes, so those are correctly treated as separate sources and
    /// moved by copy-then-delete, which is always safe.
    private static func isSameSource(_ a: FileSource, _ b: FileSource) -> Bool {
        (a as AnyObject) === (b as AnyObject)
    }
}
