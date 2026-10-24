import Foundation

/// Tracks in-flight open-to-view downloads so the UI can show a status bar with
/// per-file progress and a cancel button. An item appears only once bytes start
/// arriving (a cached open never downloads, so it never shows), and is removed
/// when the download finishes, fails or is cancelled.
@MainActor
public final class DownloadMonitor: ObservableObject {
    public struct Item: Identifiable, Equatable {
        public let id: UUID
        public let name: String
        /// Total bytes, from the remote file's size. 0 if unknown (indeterminate bar).
        public let total: Int64
        public var completed: Int64
    }

    @Published public private(set) var items: [Item] = []
    /// Cancel closures kept separately so `Item` stays Equatable/value-typed.
    private var cancels: [UUID: @Sendable () -> Void] = [:]

    public init() {}

    /// Registers how to stop the download for `id` (stored even before the item
    /// is visible, so the cancel button works the instant the row appears).
    public func setCancel(_ id: UUID, _ cancel: @escaping @Sendable () -> Void) {
        cancels[id] = cancel
    }

    /// Reports progress; creates the visible row on the first call for `id`.
    public func report(id: UUID, name: String, total: Int64, completed: Int64) {
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].completed = completed
        } else {
            items.append(Item(id: id, name: name, total: total, completed: completed))
        }
    }

    /// Removes the row (download done, failed or cancelled) and drops its cancel.
    public func finish(_ id: UUID) {
        items.removeAll { $0.id == id }
        cancels[id] = nil
    }

    /// Cancels the download for `id` and removes its row.
    public func cancel(_ id: UUID) {
        cancels[id]?()
        finish(id)
    }
}
