import Foundation

/// How a recent entry was produced: by browsing in Ferry, or imported from Finder.
public enum RecentOrigin: String, Codable, Sendable {
    case ferry
    case finder
}

/// A visited directory shown in the host-grouped recents sidebar.
public struct RecentEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var source: SourceRef
    public var path: String
    public var displayName: String
    public var lastVisited: Date
    public var pinned: Bool
    public var origin: RecentOrigin

    public init(id: UUID = UUID(), source: SourceRef, path: String, displayName: String,
                lastVisited: Date, pinned: Bool = false, origin: RecentOrigin) {
        self.id = id
        self.source = source
        self.path = path
        self.displayName = displayName
        self.lastVisited = lastVisited
        self.pinned = pinned
        self.origin = origin
    }
}
