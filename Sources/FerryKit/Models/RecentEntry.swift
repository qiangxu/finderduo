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
    /// How many times this `(source, path)` has been visited (in Finder or Ferry
    /// alike — they dedup to one entry). Starts at 1 and is bumped on each
    /// revisit; drives the frecency ranking of the merged "I'm Lucky" list.
    public var visitCount: Int

    public init(id: UUID = UUID(), source: SourceRef, path: String, displayName: String,
                lastVisited: Date, pinned: Bool = false, origin: RecentOrigin,
                visitCount: Int = 1) {
        self.id = id
        self.source = source
        self.path = path
        self.displayName = displayName
        self.lastVisited = lastVisited
        self.pinned = pinned
        self.origin = origin
        self.visitCount = visitCount
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, path, displayName, lastVisited, pinned, origin, visitCount
    }

    // Custom decode only so a recents.json written before visit counting (which
    // has no `visitCount` key) still loads — such an entry counts as one visit.
    // Encoding stays synthesized, so new saves always write the field.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        source = try c.decode(SourceRef.self, forKey: .source)
        path = try c.decode(String.self, forKey: .path)
        displayName = try c.decode(String.self, forKey: .displayName)
        lastVisited = try c.decode(Date.self, forKey: .lastVisited)
        pinned = try c.decode(Bool.self, forKey: .pinned)
        origin = try c.decode(RecentOrigin.self, forKey: .origin)
        visitCount = try c.decodeIfPresent(Int.self, forKey: .visitCount) ?? 1
    }
}
