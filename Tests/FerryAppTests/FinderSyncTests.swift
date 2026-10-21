import FerryKit
import Foundation
import Testing
@testable import FerryApp

@MainActor
@Suite struct FinderSyncTests {
    private final class FakeQuery: @unchecked Sendable, FinderQuerying {
        private let lock = NSLock()
        private var _front: String?
        private var _all: [String] = []
        private var _deny = false
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        func script(front: String?, all: [String] = [], deny: Bool = false) {
            lock.lock(); _front = front; _all = all; _deny = deny; lock.unlock()
        }
        func frontWindowTarget() throws -> String? {
            lock.lock(); defer { lock.unlock() }
            _calls += 1
            if _deny { throw FinderPermissionDenied() }
            return _front
        }
        func allWindowTargets() throws -> [String] {
            lock.lock(); defer { lock.unlock() }
            _calls += 1
            if _deny { throw FinderPermissionDenied() }
            return _all
        }
    }

    private func makeStore() -> RecentsStore {
        RecentsStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-finder-\(UUID().uuidString)/recents.json"))
    }

    @Test func pollUpdatesCurrentPathAndAddsFinderRecent() async throws {
        let q = FakeQuery(); q.script(front: "/Users/me/Docs")
        let store = makeStore()
        let sync = FinderSync(query: q, recents: store, now: { Date(timeIntervalSince1970: 100) })
        await sync.poll()
        #expect(sync.currentPath == "/Users/me/Docs")
        #expect(sync.available)
        let entries = try store.load()
        #expect(entries.count == 1)
        #expect(entries[0].source == .local)
        #expect(entries[0].path == "/Users/me/Docs")
        #expect(entries[0].origin == .finder)
    }

    @Test func changedPathFollows() async throws {
        let q = FakeQuery(); q.script(front: "/a")
        let store = makeStore()
        let sync = FinderSync(query: q, recents: store, now: { Date() })
        await sync.poll()
        q.script(front: "/b", all: ["/a", "/b"])
        await sync.poll()
        #expect(sync.currentPath == "/b")
        #expect(Set(try store.load().map(\.path)) == ["/a", "/b"])
    }

    @Test func permissionDeniedStopsPolling() async throws {
        let q = FakeQuery(); q.script(front: nil, deny: true)
        let sync = FinderSync(query: q, recents: makeStore(), now: { Date() })
        await sync.poll()
        #expect(sync.available == false)
        let after = q.calls
        #expect(after >= 1)
        await sync.poll()
        await sync.poll()
        #expect(q.calls == after)
    }
}
