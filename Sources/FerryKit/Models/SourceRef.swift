import Foundation

/// Where a path lives: the local Mac, or a saved SFTP favorite.
public enum SourceRef: Hashable, Codable, Sendable {
    case local
    case favorite(UUID)
}
