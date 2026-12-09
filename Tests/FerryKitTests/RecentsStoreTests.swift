import Foundation
import Testing
@testable import FerryKit

struct RecentsStoreTests {
    private func makeStore() -> RecentsStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-recents-\(UUID().uuidString)", isDirectory: true)
        return RecentsStore(fileURL: dir.appendingPathComponent("recents.json"))
    }

    private func t(_ n: Int) -> Date { Date(timeIntervalSince1970: Double(n)) }

    @Test func loadReturnsEmptyWhenMissing() throws {
        #expect(try makeStore().load().isEmpty)
    }

    @Test func upsertDedupesBySourceAndPathAndUpdatesLastVisited() throws {
        let store = makeStore()
        _ = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(1))
        let result = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(2))
        #expect(result.count == 1)
        #expect(result[0].lastVisited == t(2))
        #expect(result[0].displayName == "a")
        #expect(try store.load() == result)
    }

    @Test func samePathDifferentSourceAreDistinct() throws {
        let store = makeStore()
        let fav = SourceRef.favorite(UUID())
        _ = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(1))
        let result = try store.upsert(source: fav, path: "/a", origin: .ferry, now: t(2))
        #expect(result.count == 2)
    }

    @Test func evictsOldestUnpinnedBeyondCap() throws {
        let store = makeStore()
        let cap = recentsCapPerSourceOrigin
        var result: [RecentEntry] = []
        for i in 0...cap {
            result = try store.upsert(source: .local, path: "/d\(i)", origin: .ferry, now: t(i))
        }
        #expect(result.count == cap)
        #expect(!result.contains { $0.path == "/d0" })
        #expect(result.contains { $0.path == "/d\(cap)" })
    }

    @Test func finderChurnDoesNotEvictFerryEntries() throws {
        let store = makeStore()
        let cap = recentsCapPerSourceOrigin
        for i in 0..<cap {
            _ = try store.upsert(source: .local, path: "/f\(i)", origin: .ferry, now: t(i))
        }
        var result: [RecentEntry] = []
        for i in 0..<(cap * 3) {
            result = try store.upsert(source: .local, path: "/x\(i)", origin: .finder, now: t(1000 + i))
        }
        #expect(result.filter { $0.origin == .ferry }.count == cap)
        #expect(result.filter { $0.origin == .finder }.count == cap)
    }

    @Test func capIsPerSource() throws {
        let store = makeStore()
        let cap = recentsCapPerSourceOrigin
        let fav = SourceRef.favorite(UUID())
        for i in 0..<cap {
            _ = try store.upsert(source: .local, path: "/l\(i)", origin: .ferry, now: t(i))
        }
        var result: [RecentEntry] = []
        for i in 0..<cap {
            result = try store.upsert(source: fav, path: "/r\(i)", origin: .ferry, now: t(100 + i))
        }
        #expect(result.count == cap * 2)
    }

    @Test func pinnedEntriesAreExemptAndUncounted() throws {
        let store = makeStore()
        let cap = recentsCapPerSourceOrigin
        var result = try store.upsert(source: .local, path: "/pin", origin: .ferry, now: t(0))
        let pinID = result[0].id
        _ = try store.setPinned(pinID, true)
        for i in 1...cap {
            result = try store.upsert(source: .local, path: "/d\(i)", origin: .ferry, now: t(i))
        }
        #expect(result.contains { $0.id == pinID && $0.pinned })
        #expect(result.filter { !$0.pinned }.count == cap)
        result = try store.upsert(source: .local, path: "/extra", origin: .ferry, now: t(cap + 1))
        #expect(result.contains { $0.id == pinID })
        #expect(result.filter { !$0.pinned }.count == cap)
        #expect(!result.contains { $0.path == "/d1" })
    }

    @Test func removeDeletesEntry() throws {
        let store = makeStore()
        let r = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(1))
        #expect(try store.remove(r[0].id).isEmpty)
        #expect(try store.load().isEmpty)
    }

    @Test func upsertIncrementsVisitCountOnRevisit() throws {
        let store = makeStore()
        _ = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(1))
        let once = try store.load()
        #expect(once[0].visitCount == 1)
        let twice = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(2))
        #expect(twice[0].visitCount == 2)
    }

    @Test func setPinnedPreservesVisitCount() throws {
        let store = makeStore()
        _ = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(1))
        let r = try store.upsert(source: .local, path: "/a", origin: .ferry, now: t(2))
        let pinned = try store.setPinned(r[0].id, true)
        #expect(pinned.first { $0.id == r[0].id }?.visitCount == 2)
    }

    @Test func legacyEntryWithoutVisitCountDecodesAsOne() throws {
        // A recents.json written before visit counting has no `visitCount` key.
        let e = RecentEntry(source: .local, path: "/a", displayName: "a",
                            lastVisited: t(1), origin: .finder, visitCount: 5)
        let data = try JSONEncoder().encode([e])
        var arr = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        arr[0].removeValue(forKey: "visitCount")
        let stripped = try JSONSerialization.data(withJSONObject: arr)
        let decoded = try JSONDecoder().decode([RecentEntry].self, from: stripped)
        #expect(decoded[0].visitCount == 1)
    }

    @Test func frecencyPrefersRecentOverStaleFrequent() {
        let now = t(100 * 86_400)
        let stale = RecentEntry(source: .local, path: "/stale", displayName: "s",
                                lastVisited: now.addingTimeInterval(-30 * 86_400),
                                origin: .ferry, visitCount: 10)
        let fresh = RecentEntry(source: .local, path: "/fresh", displayName: "f",
                                lastVisited: now, origin: .ferry, visitCount: 2)
        let top = RecentsStore.topByFrecency([stale, fresh], now: now, limit: 2)
        #expect(top.first?.path == "/fresh")
    }

    @Test func frecencyPrefersFrequentWhenEquallyRecent() {
        let now = t(100 * 86_400)
        let a = RecentEntry(source: .local, path: "/a", displayName: "a",
                            lastVisited: now, origin: .ferry, visitCount: 1)
        let b = RecentEntry(source: .local, path: "/b", displayName: "b",
                            lastVisited: now, origin: .ferry, visitCount: 9)
        #expect(RecentsStore.topByFrecency([a, b], now: now, limit: 1).first?.path == "/b")
    }

    @Test func topByFrecencyRespectsLimit() {
        let now = t(0)
        let entries = (0..<20).map {
            RecentEntry(source: .local, path: "/d\($0)", displayName: "d",
                        lastVisited: now, origin: .ferry, visitCount: $0 + 1)
        }
        #expect(RecentsStore.topByFrecency(entries, now: now, limit: 8).count == 8)
    }

    @Test func migratePinsCreatesPinnedEntriesForBookmarks() throws {
        let store = makeStore()
        let fav = Favorite(id: UUID(), name: "box", host: "h", username: "u", auth: .password,
                           privateKeyPath: nil, initialPath: "/", colorLabel: nil, note: "",
                           bookmarks: [DirBookmark(name: "Logs", path: "/var/log"),
                                       DirBookmark(name: "Web", path: "/srv/www")])
        let result = try store.migratePins(from: [fav])
        #expect(result.count == 2)
        #expect(result.allSatisfy { $0.pinned && $0.origin == .ferry && $0.source == .favorite(fav.id) })
        #expect(Set(result.map { $0.path }) == ["/var/log", "/srv/www"])
        #expect(Set(result.map { $0.displayName }) == ["Logs", "Web"])
        // Idempotent.
        #expect(try store.migratePins(from: [fav]).count == 2)
    }
}
