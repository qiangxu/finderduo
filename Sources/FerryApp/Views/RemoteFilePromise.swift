import AppKit
import FerryKit
import Foundation
import UniformTypeIdentifiers

/// Fulfils a drag-out of a remote file lazily: nothing is read at drag start; when the drop
/// destination is known the file is streamed chunk by chunk (never whole in memory) to it.
final class RemoteFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    /// Matches `SFTPSession`'s packet size (larger SFTP reads stall against the loopback server).
    static let chunkSize = 32 * 1024

    let name: String
    let path: String
    let sourceProvider: @Sendable () async throws -> FileSource
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        return q
    }()

    init(name: String, path: String, sourceProvider: @escaping @Sendable () async throws -> FileSource) {
        self.name = name
        self.path = path
        self.sourceProvider = sourceProvider
    }

    /// An `NSFilePromiseProvider` backed by this delegate. The provider holds its delegate weakly,
    /// so the delegate is also stored as the provider's `userInfo`.
    func makeProvider(fileType: String? = nil) -> NSFilePromiseProvider {
        let type = fileType ?? (UTType(filenameExtension: (name as NSString).pathExtension) ?? .data).identifier
        let provider = NSFilePromiseProvider(fileType: type, delegate: self)
        provider.userInfo = self
        return provider
    }

    // MARK: NSFilePromiseProviderDelegate

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { queue }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let path = path
        let provider = sourceProvider
        Task {
            do {
                try await Self.write(path: path, from: try await provider(), to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }

    // MARK: Streaming

    /// Streams `path` from `source` to `url` in `chunkSize` pieces. A failed write leaves no partial file.
    static func write(path: String, from source: FileSource, to url: URL) async throws {
        let fm = FileManager.default
        let handle = try await source.openRead(path)
        do {
            fm.createFile(atPath: url.path, contents: nil)
            let out = try FileHandle(forWritingTo: url)
            defer { try? out.close() }
            var offset: UInt64 = 0
            while true {
                let chunk = try await handle.read(offset: offset, length: chunkSize)
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
                offset += UInt64(chunk.count)
            }
        } catch {
            try? await handle.close()
            try? fm.removeItem(at: url)
            throw error
        }
        try await handle.close()
    }
}

/// Wire format for pane-to-pane drags inside the app.
struct PaneDragPayload: Codable {
    let side: String
    let paths: [String]

    static let type = UTType(exportedAs: "com.ferry.pane-items", conformingTo: .data)
}

/// A single fixed scratch directory for remote drag-outs. Files are written into a per-drag
/// subdirectory so names never collide, and the whole tree is swept at app launch (R14-1) —
/// macOS gives us no "drop finished" callback, so a fixed, sweepable root is how these temp
/// copies get reclaimed instead of leaking one orphaned parent per drag.
enum FerryDragTemp {
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ferry-drag", isDirectory: true)
    }

    /// Removes every leftover drag-out temp from previous runs. Safe to call at launch.
    static func sweep() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Creates and returns a fresh per-drag subdirectory under the fixed root.
    static func makeItemDirectory() throws -> URL {
        let dir = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

extension RemoteEntry: Identifiable {
    public var id: String { path }
}
