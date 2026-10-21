import FerryKit
import Foundation
import SwiftUI

public enum PaneSide: Sendable, Equatable {
    case left, right
}

/// Owns the two panes and the focus, and wires them to the pool, recents and transfer engine.
@MainActor
public final class BrowserCoordinator: ObservableObject {
    public let left: PaneViewModel
    public let right: PaneViewModel
    @Published public var focused: PaneSide = .left
    @Published public private(set) var lastError: String?

    public let pool: ConnectionPool
    public let recents: RecentsStore
    public let transfer: TransferEngine

    public init(left: PaneViewModel, right: PaneViewModel, pool: ConnectionPool,
                recents: RecentsStore, transfer: TransferEngine) {
        self.left = left
        self.right = right
        self.pool = pool
        self.recents = recents
        self.transfer = transfer
    }

    public func pane(_ side: PaneSide) -> PaneViewModel {
        side == .left ? left : right
    }

    public var focusedPane: PaneViewModel { pane(focused) }

    public func openInFocusedPane(source: SourceRef, path: String?) async {
        await focusedPane.open(source: source, path: path)
    }

    /// Copies (or moves) `items` into the target pane's directory. `from` names the pane the
    /// items came from; with nil, `externalURLs` are local file URLs added to `items`.
    public func transferDropped(items: [String], from: PaneSide?, externalURLs: [URL],
                                to: PaneSide, move: Bool) async {
        let target = pane(to)
        let sourceRef: SourceRef = from.map { pane($0).source } ?? .local
        let paths = items + externalURLs.map(\.path)
        guard !paths.isEmpty else { return }
        do {
            // showHidden:true sources so recursive copies include dotfiles; same SourceRef yields
            // the same instance on both ends, enabling the rename fast path for moves.
            let src = try await pool.transferSource(for: sourceRef)
            let dst = try await pool.transferSource(for: target.source)
            try await transfer.run(TransferRequest(
                kind: move ? .move : .copy, items: paths, source: src, destination: dst,
                destinationDir: target.currentPath))
        } catch {
            lastError = String(describing: error)
        }
        await target.navigate(to: target.currentPath)
        if move, let from, from != to {
            let origin = pane(from)
            await origin.navigate(to: origin.currentPath)
        }
    }

    public func newFolderInFocused() async {
        let pane = focusedPane
        do {
            let src = try await pool.transferSource(for: pane.source)
            let existing = Set(pane.entries.map(\.name))
            var name = "untitled folder"
            var n = 2
            while existing.contains(name) { name = "untitled folder \(n)"; n += 1 }
            try await transfer.makeDirectory(RemotePath.join(pane.currentPath, name), on: src)
        } catch {
            lastError = String(describing: error)
        }
        await pane.navigate(to: pane.currentPath)
    }

    public func deleteSelectedInFocused() async {
        let pane = focusedPane
        let paths = Array(pane.selection)
        guard !paths.isEmpty else { return }
        do {
            let src = try await pool.transferSource(for: pane.source)
            try await transfer.delete(paths: paths, on: src)
        } catch {
            lastError = String(describing: error)
        }
        await pane.navigate(to: pane.currentPath)
    }

    public func renameInFocused(_ path: String, to newName: String) async {
        let pane = focusedPane
        do {
            let src = try await pool.transferSource(for: pane.source)
            try await transfer.rename(path, to: RemotePath.join(RemotePath.parent(path), newName), on: src)
        } catch {
            lastError = String(describing: error)
        }
        await pane.navigate(to: pane.currentPath)
    }
}
