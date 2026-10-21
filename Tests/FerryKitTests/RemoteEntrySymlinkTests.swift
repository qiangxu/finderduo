import Foundation
import Testing
@testable import FerryKit

@Suite struct RemoteEntrySymlinkTests {
    private func entry(isDirectory: Bool, isSymlink: Bool? = nil, resolvedIsDirectory: Bool? = nil) -> RemoteEntry {
        if let isSymlink, let resolvedIsDirectory {
            return RemoteEntry(name: "x", path: "/x", isDirectory: isDirectory, size: 0,
                               modified: Date(timeIntervalSince1970: 0),
                               isSymlink: isSymlink, resolvedIsDirectory: resolvedIsDirectory)
        }
        return RemoteEntry(name: "x", path: "/x", isDirectory: isDirectory, size: 0,
                           modified: Date(timeIntervalSince1970: 0))
    }

    @Test func symlinkToDirectory_isNavigable() {
        let e = entry(isDirectory: false, isSymlink: true, resolvedIsDirectory: true)
        #expect(e.isSymlink)
        #expect(e.resolvedIsDirectory)
    }

    @Test func symlinkToFile_isNotNavigable() {
        let e = entry(isDirectory: false, isSymlink: true, resolvedIsDirectory: false)
        #expect(e.isSymlink)
        #expect(!e.resolvedIsDirectory)
    }

    @Test func plainDirectory_defaultsToNotSymlinkAndResolved() {
        let e = entry(isDirectory: true)
        #expect(!e.isSymlink)
        #expect(e.resolvedIsDirectory)
    }

    @Test func plainFile_defaultsToNotResolvedDirectory() {
        let e = entry(isDirectory: false)
        #expect(!e.isSymlink)
        #expect(!e.resolvedIsDirectory)
    }
}
