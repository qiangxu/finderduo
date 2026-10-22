import FerryKit
import Foundation
import Testing
@testable import FerryApp

/// On launch, each favorite's directory bookmarks must seed pinned `.ferry` recents under
/// that favorite, and re-launching must not duplicate them.
@MainActor
@Suite struct MigrationTests {
    private struct StubFinder: FinderQuerying {
        func frontWindowTarget() throws -> String? { nil }
        func allWindowTargets() throws -> [String] { [] }
    }

    private func tmpDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private func makeModel(dir: URL, favURL: URL, recURL: URL) -> AppModel {
        AppModel(
            favoritesURL: favURL,
            recentsURL: recURL,
            knownHostsURL: dir.appendingPathComponent("known_hosts"),
            cacheRoot: dir.appendingPathComponent("cache"),
            keychainService: "ferry-mig-\(UUID().uuidString)",
            finderQuery: StubFinder()
        )
    }

    @Test func launchSeedsPinnedRecentsFromFavoriteBookmarks() throws {
        let dir = try tmpDir()
        let favURL = dir.appendingPathComponent("favorites.json")
        let recURL = dir.appendingPathComponent("recents.json")
        let favID = UUID()
        let fav = Favorite(
            id: favID, name: "box", host: "h", username: "u", auth: .password,
            privateKeyPath: nil, initialPath: "/", colorLabel: nil, note: "",
            bookmarks: [DirBookmark(name: "Logs", path: "/var/log"),
                        DirBookmark(name: "Web", path: "/srv/www")])
        try FavoritesStore(fileURL: favURL).save([fav])

        // Empty recents to start.
        #expect(try RecentsStore(fileURL: recURL).load().isEmpty)

        _ = makeModel(dir: dir, favURL: favURL, recURL: recURL)

        let recents = try RecentsStore(fileURL: recURL).load()
        #expect(recents.count == 2)
        #expect(recents.allSatisfy { $0.pinned && $0.origin == .ferry && $0.source == .favorite(favID) })
        #expect(Set(recents.map(\.path)) == ["/var/log", "/srv/www"])
        #expect(Set(recents.map(\.displayName)) == ["Logs", "Web"])
    }

    @Test func migrationIsIdempotentAcrossLaunches() throws {
        let dir = try tmpDir()
        let favURL = dir.appendingPathComponent("favorites.json")
        let recURL = dir.appendingPathComponent("recents.json")
        let fav = Favorite(
            id: UUID(), name: "box", host: "h", username: "u", auth: .password,
            privateKeyPath: nil, initialPath: "/", colorLabel: nil, note: "",
            bookmarks: [DirBookmark(name: "Logs", path: "/var/log"),
                        DirBookmark(name: "Web", path: "/srv/www")])
        try FavoritesStore(fileURL: favURL).save([fav])

        _ = makeModel(dir: dir, favURL: favURL, recURL: recURL)
        #expect(try RecentsStore(fileURL: recURL).load().count == 2)

        // A second launch must add nothing.
        _ = makeModel(dir: dir, favURL: favURL, recURL: recURL)
        #expect(try RecentsStore(fileURL: recURL).load().count == 2)
    }
}
