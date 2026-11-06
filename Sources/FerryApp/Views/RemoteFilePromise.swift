import CoreTransferable
import FerryKit
import Foundation
import UniformTypeIdentifiers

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

/// What can land on a pane: our own in-app pane items (a pane-to-pane drag) or
/// external files dragged from Finder, WeChat, or any other app. A Table
/// registers a drop for exactly the content types its declared `Transferable`
/// knows, so to catch `public.file-url` the destination's type must be able to
/// import it — a destination typed to `PaneDragPayload` alone silently rejects
/// every external file drag. This one type accepts both.
enum PaneDropItem: Transferable {
    case inApp(PaneDragPayload)
    case external(URL)

    static var transferRepresentation: some TransferRepresentation {
        // Order matters. Our own drags carry the pane-items type (and, for
        // drag-OUT, a file URL), so match pane-items FIRST. A genuinely external
        // drag then falls through: Finder hands over a concrete file URL (the
        // ProxyRepresentation), while WeChat and other apps hand over a *file
        // promise* with no realized file — the FileRepresentation makes SwiftUI
        // fulfill that promise into a temp file we then copy in. (An in-app
        // NSItemProvider drag never bridges to this decoding at all — it decodes
        // to zero items and is routed by the shared drag state — so none of these
        // representations can misfire on our own drags.)
        ProxyRepresentation(importing: { (payload: PaneDragPayload) in PaneDropItem.inApp(payload) })
        ProxyRepresentation(importing: { (url: URL) in PaneDropItem.external(url) })
        FileRepresentation(importedContentType: .data) { received in
            // `received.file` is valid only for this call, so copy it to a stable
            // temp location before returning — the actual import runs async later.
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("finderduo-drop-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PaneDropItem.external(dest)
        }
    }
}

extension RemoteEntry: Identifiable {
    public var id: String { path }
}
