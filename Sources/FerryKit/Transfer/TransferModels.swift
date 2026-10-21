import Foundation

/// How a leaf-file name collision at the destination is resolved. Only leaf
/// files ever prompt; directories merge recursively.
public enum ConflictResolution: Sendable, Equatable {
    /// Leave the target file untouched; do not copy the source file.
    case skip
    /// Overwrite the single colliding target file with the source file.
    case replace
    /// Write the source file under a non-colliding name (e.g. `foo copy.txt`).
    case keepBoth
}

/// Whether a transfer copies or moves its items.
public enum TransferKind: Sendable, Equatable {
    case copy
    case move
}

/// A batch request to copy or move `items` from `source` into `destinationDir`
/// on `destination`. Each item is an absolute path on `source`.
public struct TransferRequest: Sendable {
    public var kind: TransferKind
    public var items: [String]
    public var source: FileSource
    public var destination: FileSource
    public var destinationDir: String

    public init(
        kind: TransferKind,
        items: [String],
        source: FileSource,
        destination: FileSource,
        destinationDir: String
    ) {
        self.kind = kind
        self.items = items
        self.source = source
        self.destination = destination
        self.destinationDir = destinationDir
    }
}

/// Errors raised by `TransferEngine` for conditions it refuses to resolve by
/// guessing, so that no data is ever lost.
public enum TransferError: Error, Equatable {
    /// An item named in a request could not be found in its parent listing.
    case notFound(String)
    /// A directory copy reached a point where the destination already holds a
    /// *file* with the directory's name. Merging a directory into a file would
    /// lose data, so the engine stops instead.
    case directoryOverFileConflict(String)
    /// Directory recursion exceeded the safety depth cap (a backstop against
    /// pathological nesting / symlink loops).
    case maxDepthExceeded(String)
}
