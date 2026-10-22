import Foundation

/// A single entry in a remote SFTP directory listing.
public struct RemoteEntry: Equatable, Sendable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let size: Int64
    public let modified: Date
    /// True when the entry itself is a symbolic link (POSIX type 0o120000).
    public let isSymlink: Bool
    /// Whether navigation should treat this entry as a directory. For a
    /// non-symlink this equals `isDirectory`; for a symlink it is whether the
    /// target is a directory (false when the target cannot be resolved).
    public let resolvedIsDirectory: Bool

    public init(
        name: String, path: String, isDirectory: Bool, size: Int64, modified: Date,
        isSymlink: Bool = false, resolvedIsDirectory: Bool? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.isSymlink = isSymlink
        self.resolvedIsDirectory = resolvedIsDirectory ?? isDirectory
    }
}
