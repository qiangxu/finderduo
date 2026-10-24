import AppKit
import CoreTransferable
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
struct PaneDragPayload: Codable, Transferable {
    let side: String
    let paths: [String]

    static let type = UTType(exportedAs: "com.finderduo.pane-items", conformingTo: .data)

    // Transferable lets a SwiftUI Table accept these via `.dropDestination(for:)`,
    // the drop API a Table actually honors (a plain `.onDrop` never fires over the
    // NSTableView-backed body). JSON matches what the drag source registers.
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: Self.type)
    }
}

/// What a dragged LOCAL row offers. Two representations in one drag: inside the
/// app it is a `PaneDragPayload` (pane-to-pane move/copy); to Finder / WeChat /
/// any other app it is the real file URL — exported as a plain `public.file-url`
/// (via the URL proxy), which external apps accept, not a SwiftUI file promise.
struct LocalRowItem: Transferable {
    let url: URL
    let payload: PaneDragPayload

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: PaneDragPayload.type) { item in
            try JSONEncoder().encode(item.payload)
        } importing: { data in
            LocalRowItem(
                url: URL(fileURLWithPath: "/"),
                payload: try JSONDecoder().decode(PaneDragPayload.self, from: data))
        }
        ProxyRepresentation { (item: LocalRowItem) in item.url }
    }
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
