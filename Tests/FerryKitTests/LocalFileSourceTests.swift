import Foundation
import Testing
@testable import FerryKit

@Suite struct LocalFileSourceTests {
    private func makeTempDir() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-lfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath().path
    }

    @Test func listPutsDirectoriesFirst() async throws {
        let dir = try makeTempDir()
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir + "/zdir", withIntermediateDirectories: false)
        try Data("a".utf8).write(to: URL(fileURLWithPath: dir + "/a.txt"))
        let entries = try await LocalFileSource().list(dir)
        #expect(entries.map(\.name) == ["zdir", "a.txt"])
        #expect(entries[0].isDirectory && entries[0].resolvedIsDirectory)
        #expect(entries[1].size == 1)
        #expect(entries[1].path == dir + "/a.txt")
    }

    @Test func hiddenFilter() async throws {
        let dir = try makeTempDir()
        try Data().write(to: URL(fileURLWithPath: dir + "/.hidden"))
        try Data().write(to: URL(fileURLWithPath: dir + "/shown"))
        let off = try await LocalFileSource(showHidden: false).list(dir)
        #expect(off.map(\.name) == ["shown"])
        let on = try await LocalFileSource(showHidden: true).list(dir)
        #expect(Set(on.map(\.name)) == [".hidden", "shown"])
    }

    @Test func makeDirectoryAndRename() async throws {
        let dir = try makeTempDir()
        let src = LocalFileSource()
        try await src.makeDirectory(dir + "/new")
        #expect(try await src.list(dir).map(\.name) == ["new"])
        try await src.rename(dir + "/new", to: dir + "/renamed")
        #expect(try await src.list(dir).map(\.name) == ["renamed"])
    }

    @Test func removeGoesToTrash() async throws {
        let dir = try makeTempDir()
        let file = dir + "/gone.txt"
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        try await LocalFileSource().remove(file, isDirectory: false)
        #expect(!FileManager.default.fileExists(atPath: file))
        let folder = dir + "/folder"
        try FileManager.default.createDirectory(atPath: folder + "/sub", withIntermediateDirectories: true)
        try await LocalFileSource().remove(folder, isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: folder))
    }

    @Test func chunkedWriteThenReadBack() async throws {
        let dir = try makeTempDir()
        let path = dir + "/blob.bin"
        let src = LocalFileSource()
        let a = Data((0..<1000).map { UInt8($0 % 251) })
        let b = Data((0..<500).map { UInt8(($0 * 7) % 251) })
        try Data(repeating: 9, count: 5000).write(to: URL(fileURLWithPath: path))
        let w = try await src.openWrite(path)
        try await w.write(a, at: 0)
        try await w.write(b, at: UInt64(a.count))
        try await w.close()
        #expect(try await src.fileSize(path) == 1500)

        let r = try await src.openRead(path)
        var got = Data()
        while true {
            let chunk = try await r.read(offset: UInt64(got.count), length: 400)
            if chunk.isEmpty { break }
            got.append(chunk)
        }
        try await r.close()
        #expect(got == a + b)
    }

    @Test func symlinkToDirectoryResolves() async throws {
        let dir = try makeTempDir()
        try FileManager.default.createDirectory(atPath: dir + "/target", withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: dir + "/target")
        try FileManager.default.createSymbolicLink(atPath: dir + "/dangling", withDestinationPath: dir + "/nope")
        let entries = try await LocalFileSource().list(dir)
        let link = try #require(entries.first { $0.name == "link" })
        #expect(link.isSymlink && !link.isDirectory && link.resolvedIsDirectory)
        let dangling = try #require(entries.first { $0.name == "dangling" })
        #expect(dangling.isSymlink && !dangling.resolvedIsDirectory)
    }

    @Test func listRootAndVolumes() async throws {
        let src = LocalFileSource()
        #expect(!(try await src.list("/")).isEmpty)
        _ = try await src.list("/Volumes")
        #expect(!(try await src.homeDirectory()).isEmpty)
    }
}
