import FerryKit
import Foundation
import SwiftUI

public enum PaneSide: Sendable, Equatable {
    case left, right
}

/// Bridges `TransferEngine`'s conflict callback to UI: `ask` suspends until the user picks.
@MainActor
public final class ConflictPrompter: ObservableObject {
    @Published public private(set) var pendingPath: String?
    private var continuation: CheckedContinuation<ConflictResolution, Never>?
    /// A choice the user asked to apply to every remaining conflict in the
    /// current transfer. While set, `ask` answers with it instead of prompting.
    private var batchResolution: ConflictResolution?

    nonisolated public init() {}

    /// Clears any "apply to all" choice. Call at the start of each transfer so
    /// one batch's decision never silently carries into the next.
    public func beginBatch() {
        batchResolution = nil
    }

    /// Pass as `TransferEngine(resolveConflict: { await prompter.ask($0) })`.
    public func ask(_ destPath: String) async -> ConflictResolution {
        // The user chose to apply one decision to the whole batch: answer at once.
        if let batchResolution { return batchResolution }
        // A second ask while one is pending (shouldn't happen, jobs are serial) skips.
        if continuation != nil { return .skip }
        return await withCheckedContinuation { c in
            continuation = c
            pendingPath = destPath
        }
    }

    /// Answers the pending prompt. With `applyToAll`, the same answer is reused
    /// for every later conflict in this transfer without prompting again.
    public func resolve(_ resolution: ConflictResolution, applyToAll: Bool = false) {
        if applyToAll { batchResolution = resolution }
        let c = continuation
        continuation = nil
        pendingPath = nil
        c?.resume(returning: resolution)
    }
}

/// Owns the two panes and the focus, and wires them to the pool, recents and transfer engine.
@MainActor
public final class BrowserCoordinator: ObservableObject {
    public let left: PaneViewModel
    public let right: PaneViewModel
    @Published public var focused: PaneSide = .left
    @Published public var lastError: String?
    /// Drives the "前往路径" prompt (⌘⇧G). The prompt resolves its path in the
    /// focused pane, so a left/right button flips focus before setting this.
    @Published public var goToPathPresented = false
    /// Progress of the transfer currently running, or nil when idle. Set while a
    /// copy/move is in flight and cleared when it finishes, so the UI can show a
    /// progress bar during a large transfer and hide it when done.
    @Published public var transferProgress: TransferProgress?

    /// True only between the start and end of a transfer. Gates late progress
    /// callbacks (which hop onto the main actor asynchronously) so one that
    /// lands after the transfer finished cannot resurrect a stale bar.
    private var isTransferring = false

    /// Receives a progress snapshot from the engine. Ignored when no transfer is
    /// active. Called on the main actor.
    public func reportProgress(_ progress: TransferProgress) {
        guard isTransferring else { return }
        transferProgress = progress
    }

    public let pool: ConnectionPool
    public let recents: RecentsStore
    public let transfer: TransferEngine
    public let conflicts: ConflictPrompter
    /// In-flight open-to-view downloads, shown in the bottom status bar.
    public let downloads: DownloadMonitor

    /// The rows currently being dragged inside the app, set when a drag starts.
    /// The in-app drop reads this rather than decoding the drag payload: an
    /// NSItemProvider drag (needed so remote files can be dragged OUT to other
    /// apps via a background-fulfilled file promise) does not bridge to SwiftUI's
    /// `.dropDestination` decoding, but the drop action still fires on the
    /// pane-items type — which only our own drags carry.
    public var draggedItems: (from: PaneSide, paths: [String])?

    public init(left: PaneViewModel, right: PaneViewModel, pool: ConnectionPool,
                recents: RecentsStore, transfer: TransferEngine,
                conflicts: ConflictPrompter = ConflictPrompter(),
                downloads: DownloadMonitor) {
        self.conflicts = conflicts
        self.left = left
        self.right = right
        self.pool = pool
        self.recents = recents
        self.transfer = transfer
        self.downloads = downloads
    }

    public func pane(_ side: PaneSide) -> PaneViewModel {
        side == .left ? left : right
    }

    public var focusedPane: PaneViewModel { pane(focused) }

    public func openInFocusedPane(source: SourceRef, path: String?) async {
        await focusedPane.open(source: source, path: path)
    }

    /// Jumps the focused pane to a typed path (directory opens, file is revealed).
    public func goToPathInFocused(_ path: String) async {
        await focusedPane.goToPath(path)
    }

    /// Copies (or moves) `items` into the target pane's directory. `from` names the pane the
    /// items came from; with nil, `externalURLs` are local file URLs added to `items`.
    public func transferDropped(items: [String], from: PaneSide?, externalURLs: [URL],
                                to: PaneSide, move: Bool) async {
        let target = pane(to)
        let sourceRef: SourceRef = from.map { pane($0).source } ?? .local
        let paths = items + externalURLs.map(\.path)
        guard !paths.isEmpty else { return }
        lastError = nil
        conflicts.beginBatch()
        isTransferring = true
        transferProgress = TransferProgress(completedBytes: 0, totalBytes: 0, currentItem: "")
        defer {
            isTransferring = false
            transferProgress = nil
        }
        do {
            // showHidden:true sources so recursive copies include dotfiles; same SourceRef yields
            // the same instance on both ends, enabling the rename fast path for moves.
            let src = try await pool.transferSource(for: sourceRef)
            let dst = try await pool.transferSource(for: target.source)
            try await transfer.run(TransferRequest(
                kind: move ? .move : .copy, items: paths, source: src, destination: dst,
                destinationDir: target.currentPath))
        } catch {
            lastError = describe(error)
        }
        await target.navigate(to: target.currentPath)
        if move, let from, from != to {
            let origin = pane(from)
            await origin.navigate(to: origin.currentPath)
        }
    }

    public func newFolderInFocused() async {
        let pane = focusedPane
        lastError = nil
        do {
            let src = try await pool.transferSource(for: pane.source)
            let existing = Set(pane.entries.map(\.name))
            var name = "untitled folder"
            var n = 2
            while existing.contains(name) { name = "untitled folder \(n)"; n += 1 }
            try await transfer.makeDirectory(RemotePath.join(pane.currentPath, name), on: src)
        } catch {
            lastError = describe(error)
        }
        await pane.navigate(to: pane.currentPath)
    }

    public func deleteSelectedInFocused() async {
        let pane = focusedPane
        let paths = Array(pane.selection)
        guard !paths.isEmpty else { return }
        lastError = nil
        do {
            let src = try await pool.transferSource(for: pane.source)
            try await transfer.delete(paths: paths, on: src)
        } catch {
            lastError = describe(error)
        }
        await pane.navigate(to: pane.currentPath)
    }

    public func renameInFocused(_ path: String, to newName: String) async {
        let pane = focusedPane
        lastError = nil
        let newName = newName.trimmingCharacters(in: .whitespaces)
        if let reason = Self.renameError(newName) {
            lastError = reason
            return
        }
        do {
            let src = try await pool.transferSource(for: pane.source)
            try await transfer.rename(path, to: RemotePath.join(RemotePath.parent(path), newName), on: src)
        } catch {
            lastError = describe(error)
        }
        await pane.navigate(to: pane.currentPath)
    }

    /// A rename must stay in place: reject empty names, separators and `..`. Returns nil when valid.
    public static func renameError(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "名称不能为空。" }
        if trimmed.contains("/") || trimmed.contains("..") { return "名称不能包含 / 或 ..。" }
        return nil
    }
}
