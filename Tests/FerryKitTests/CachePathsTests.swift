import Foundation
import Testing
@testable import FerryKit

private let root = URL(fileURLWithPath: "/tmp-test-root", isDirectory: true)
private let paths = CachePaths(root: root)
private let mtime = Date(timeIntervalSince1970: 1_700_000_000)

@Test func sameParametersYieldSameURL() {
    let a = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 10)
    let b = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 10)
    #expect(a == b)
}

@Test func changedMtimeYieldsDifferentURL() {
    let a = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 10)
    let b = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime.addingTimeInterval(1), size: 10)
    #expect(a != b)
}

@Test func changedSizeYieldsDifferentURL() {
    let a = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 10)
    let b = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 11)
    #expect(a != b)
}

@Test func changedHostOrPathYieldsDifferentURL() {
    let a = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 10)
    #expect(a != paths.cacheURL(host: "h2", remotePath: "/a/b.html", mtime: mtime, size: 10))
    #expect(a != paths.cacheURL(host: "h", remotePath: "/a/c.html", mtime: mtime, size: 10))
}

@Test func fileNameKeepsOriginalExtension() {
    let url = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 10)
    #expect(url.lastPathComponent == "b.html")
    #expect(url.pathExtension == "html")
}

@Test func urlIsUnderRoot() {
    let url = paths.cacheURL(host: "h", remotePath: "/a/b.html", mtime: mtime, size: 10)
    #expect(url.path.hasPrefix(root.path + "/"))
}

@Test func defaultRootIsFinderDuoUnderCaches() throws {
    let root = try CachePaths.defaultRoot()
    #expect(root.lastPathComponent == "FinderDuo")
    #expect(root.deletingLastPathComponent().lastPathComponent == "Caches")
}

@Test func enforceLimitEvictsOldestUntilUnderCap() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("ferry-cache-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let cache = CachePaths(root: root)

    func makeEntry(_ name: String, bytes: Int, ageSeconds: TimeInterval) throws -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(name)
        try Data(count: bytes).write(to: file)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-ageSeconds)], ofItemAtPath: file.path)
        return file
    }
    // ~100 KB each; cap at 250 KB must drop exactly the oldest, keep the two newer.
    let old = try makeEntry("old.bin", bytes: 100_000, ageSeconds: 300)
    let mid = try makeEntry("mid.bin", bytes: 100_000, ageSeconds: 200)
    let new = try makeEntry("new.bin", bytes: 100_000, ageSeconds: 100)
    #expect(cache.totalSize() >= 300_000)

    cache.enforceLimit(maxBytes: 250_000)
    #expect(!fm.fileExists(atPath: old.path), "the least-recently-used entry is evicted")
    #expect(fm.fileExists(atPath: mid.path))
    #expect(fm.fileExists(atPath: new.path))

    cache.clear()
    #expect(((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).isEmpty)
}
