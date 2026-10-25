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

extension RemoteEntry: Identifiable {
    public var id: String { path }
}
