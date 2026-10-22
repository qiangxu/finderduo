import Foundation

/// An opened file for chunked reading. Mirrors Citadel's `SFTPFile` shape
/// (see docs/superpowers/notes/chunked-sftp-findings.md): hold the handle
/// across chunks, then `close()`.
public protocol FileReadHandle: Sendable {
    /// Reads up to `length` bytes at `offset`. May return fewer bytes than
    /// requested (advance by `data.count`); an empty result means EOF.
    func read(offset: UInt64, length: Int) async throws -> Data
    /// Idempotent: closing an already-closed handle is a no-op.
    func close() async throws
}

/// An opened file for chunked writing, created/truncated on open.
public protocol FileWriteHandle: Sendable {
    func write(_ data: Data, at offset: UInt64) async throws
    /// Idempotent: closing an already-closed handle is a no-op.
    func close() async throws
}

/// Unified access to a file tree, local or remote.
public protocol FileSource: Sendable {
    func list(_ path: String) async throws -> [RemoteEntry]
    func homeDirectory() async throws -> String
    func makeDirectory(_ path: String) async throws
    /// Removes a file or directory (recursive). Local sources move to Trash.
    func remove(_ path: String, isDirectory: Bool) async throws
    /// Removes a directory *only if it is empty*, non-recursively. Fails
    /// (throwing) when the directory still has entries, so a caller can rely on
    /// a failure here to mean the remaining contents were preserved, never
    /// destroyed. Unlike `remove`, this never recurses and never deletes files.
    func removeEmptyDirectory(_ path: String) async throws
    func rename(_ from: String, to: String) async throws
    func fileSize(_ path: String) async throws -> Int64
    /// Opens an existing file for reading.
    func openRead(_ path: String) async throws -> FileReadHandle
    /// Opens for writing with create + truncate (`[.write, .create, .truncate]`).
    func openWrite(_ path: String) async throws -> FileWriteHandle
}
