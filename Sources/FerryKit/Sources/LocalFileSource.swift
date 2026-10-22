import Foundation

/// `FileSource` backed by the local file system.
public struct LocalFileSource: FileSource {
    public let showHidden: Bool

    public init(showHidden: Bool = false) {
        self.showHidden = showHidden
    }

    public func list(_ path: String) async throws -> [RemoteEntry] {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: path)
        var entries: [RemoteEntry] = []
        for name in names {
            if !showHidden && name.hasPrefix(".") { continue }
            let full = path == "/" ? "/" + name : path + "/" + name
            // attributesOfItem does not follow symlinks (lstat semantics).
            guard let attrs = try? fm.attributesOfItem(atPath: full) else { continue }
            let type = attrs[.type] as? FileAttributeType
            let isSymlink = type == .typeSymbolicLink
            let isDirectory = type == .typeDirectory
            var resolved = isDirectory
            if isSymlink {
                var isDir: ObjCBool = false
                // fileExists follows symlinks; dangling links yield false.
                resolved = fm.fileExists(atPath: full, isDirectory: &isDir) && isDir.boolValue
            }
            entries.append(RemoteEntry(
                name: name, path: full, isDirectory: isDirectory,
                size: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                modified: (attrs[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0),
                isSymlink: isSymlink, resolvedIsDirectory: resolved
            ))
        }
        return entries.sorted {
            if $0.resolvedIsDirectory != $1.resolvedIsDirectory { return $0.resolvedIsDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    public func homeDirectory() async throws -> String {
        NSHomeDirectory()
    }

    public func makeDirectory(_ path: String) async throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    }

    public func remove(_ path: String, isDirectory: Bool) async throws {
        // Trash handles directories recursively; never removeItem.
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    public func removeEmptyDirectory(_ path: String) async throws {
        // POSIX rmdir fails with ENOTEMPTY if the directory still has entries,
        // which is exactly the non-destructive guarantee we need.
        if rmdir(path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    public func rename(_ from: String, to: String) async throws {
        try FileManager.default.moveItem(atPath: from, toPath: to)
    }

    public func fileSize(_ path: String) async throws -> Int64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func openRead(_ path: String) async throws -> FileReadHandle {
        LocalHandle(try FileHandle(forReadingFrom: URL(fileURLWithPath: path)))
    }

    public func openWrite(_ path: String) async throws -> FileWriteHandle {
        let fm = FileManager.default
        if !fm.createFile(atPath: path, contents: nil) {  // creates or truncates
            throw CocoaError(.fileWriteUnknown)
        }
        return LocalHandle(try FileHandle(forWritingTo: URL(fileURLWithPath: path)))
    }
}

/// FileHandle wrapper doing seek-based chunk I/O. Calls are serialized by a lock.
private final class LocalHandle: FileReadHandle, FileWriteHandle, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var closed = false

    init(_ handle: FileHandle) { self.handle = handle }

    func read(offset: UInt64, length: Int) async throws -> Data {
        lock.lock(); defer { lock.unlock() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: length) ?? Data()
    }

    func write(_ data: Data, at offset: UInt64) async throws {
        lock.lock(); defer { lock.unlock() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: data)
    }

    func close() async throws {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        closed = true
        try handle.close()
    }
}
