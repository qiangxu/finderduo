import FerryKit
import Foundation
import Testing
@testable import FerryApp

@MainActor
@Suite struct BrowserCoordinatorTests {
    private func tmp() throws -> String {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-bc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u.resolvingSymlinksInPath().path
    }

    private func make() -> BrowserCoordinator {
        let fm = FileManager.default
        let pool = ConnectionPool(
            favorites: { [] },
            knownHosts: KnownHostsStore(fileURL: fm.temporaryDirectory.appendingPathComponent("ferry-bc-kh-\(UUID().uuidString)/kh")),
            credentials: CredentialStore(service: "ferry-bc-\(UUID().uuidString)"),
            confirmHostKey: { _, _, _ in true })
        let recents = RecentsStore(fileURL: fm.temporaryDirectory.appendingPathComponent("ferry-bc-rec-\(UUID().uuidString)/r.json"))
        let cache = CachePaths(root: fm.temporaryDirectory.appendingPathComponent("ferry-bc-c-\(UUID().uuidString)"))
        func pane() -> PaneViewModel {
            PaneViewModel(pool: pool, favorites: { [] }, recents: recents, cache: cache)
        }
        return BrowserCoordinator(left: pane(), right: pane(), pool: pool, recents: recents,
                                  transfer: TransferEngine { _ in .skip }, downloads: DownloadMonitor())
    }

    @Test func focusToggleRoutesOpen() async throws {
        let c = make()
        let a = try tmp(), b = try tmp()
        #expect(c.focused == .left)
        await c.openInFocusedPane(source: .local, path: a)
        c.focused = .right
        await c.openInFocusedPane(source: .local, path: b)
        #expect(c.left.currentPath == a)
        #expect(c.right.currentPath == b)
    }

    @Test func paneToPaneDropCopiesIncludingDotfiles() async throws {
        let c = make()
        let a = try tmp(), b = try tmp()
        try Data("x".utf8).write(to: URL(fileURLWithPath: a + "/f.txt"))
        try FileManager.default.createDirectory(atPath: a + "/d", withIntermediateDirectories: true)
        try Data("h".utf8).write(to: URL(fileURLWithPath: a + "/d/.hidden"))
        await c.left.open(source: .local, path: a)
        await c.right.open(source: .local, path: b)
        await c.transferDropped(items: [a + "/f.txt", a + "/d"], from: .left, externalURLs: [], to: .right, move: false)
        #expect(c.right.entries.map(\.name).contains("f.txt"))
        #expect(FileManager.default.fileExists(atPath: b + "/d/.hidden"))
        #expect(FileManager.default.fileExists(atPath: a + "/f.txt"))
    }

    @Test func moveDropRemovesFromSource() async throws {
        let c = make()
        let a = try tmp(), b = try tmp()
        try Data("x".utf8).write(to: URL(fileURLWithPath: a + "/f.txt"))
        await c.left.open(source: .local, path: a)
        await c.right.open(source: .local, path: b)
        await c.transferDropped(items: [a + "/f.txt"], from: .left, externalURLs: [], to: .right, move: true)
        #expect(c.right.entries.map(\.name) == ["f.txt"])
        #expect(c.left.entries.isEmpty)
    }

    @Test func deleteSelectedRemovesFocusedSelection() async throws {
        let c = make()
        let a = try tmp()
        try Data("x".utf8).write(to: URL(fileURLWithPath: a + "/f.txt"))
        try Data("y".utf8).write(to: URL(fileURLWithPath: a + "/g.txt"))
        c.focused = .right
        await c.right.open(source: .local, path: a)
        c.right.selection = [a + "/f.txt"]
        await c.deleteSelectedInFocused()
        #expect(c.right.entries.map(\.name) == ["g.txt"])
    }

    @Test func newFolderAndRename() async throws {
        let c = make()
        let a = try tmp()
        await c.left.open(source: .local, path: a)
        await c.newFolderInFocused()
        #expect(c.left.entries.map(\.name) == ["untitled folder"])
        await c.renameInFocused(a + "/untitled folder", to: "docs")
        #expect(c.left.entries.map(\.name) == ["docs"])
    }
}
