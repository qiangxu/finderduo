import FerryKit
import SwiftUI
import UniformTypeIdentifiers

/// One pane of the dual-pane browser: breadcrumbs, a multi-select file table, and file operations.
struct PaneView: View {
    let side: PaneSide
    @ObservedObject var pane: PaneViewModel
    @ObservedObject var coordinator: BrowserCoordinator

    @State private var confirmingDelete = false
    @State private var renaming = false
    @State private var renameText = ""
    @State private var renameTarget: String?
    @State private var renameProblem: String?
    @State private var dropTargeted = false

    private var sortedEntries: [RemoteEntry] {
        pane.entries.sorted(by: Self.order)
    }

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Divider()
            // A Table is backed by an NSTableView that consumes drags over its
            // body, so a plain .onDrop never fires when the drop lands on the file
            // list. `.dropDestination(for:)` is the drop API a Table honors, and it
            // covers the whole list area. Paired with the row's .draggable, both
            // ends speak PaneDragPayload, so the payload decodes on drop.
            table
                .dropDestination(for: PaneDropItem.self) { items, _ in
                    handleDrop(items)
                } isTargeted: { t in
                    dropTargeted = t
                }
        }
        .simultaneousGesture(TapGesture().onEnded { coordinator.focused = side })
        .onChange(of: pane.selection) { _, new in
            if !new.isEmpty { coordinator.focused = side }
        }
        .overlay { if dropTargeted { RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 2).allowsHitTesting(false) } }
        .confirmationDialog(
            "删除 \(pane.selection.count) 项？", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                coordinator.focused = side
                Task { await coordinator.deleteSelectedInFocused() }
            }
            .keyboardShortcut(.defaultAction)  // Enter confirms; Escape cancels.
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作无法撤销。")
        }
        .alert("重命名", isPresented: $renaming) {
            TextField("新名称", text: $renameText)
            Button("好") { commitRename() }
                .keyboardShortcut(.defaultAction)  // Enter commits the rename.
            Button("取消", role: .cancel) {}
        } message: {
            Text(renameProblem ?? "")
        }
    }

    private var table: some View {
        Table(of: RemoteEntry.self, selection: $pane.selection) {
            TableColumn("Name") { e in
                Label(e.name, systemImage: Self.icon(e))
            }
            TableColumn("Size") { e in
                Text(e.resolvedIsDirectory ? "--" : ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file))
            }
            .width(80)
            TableColumn("Modified") { e in
                Text(e.modified.formatted(date: .abbreviated, time: .shortened))
            }
            .width(150)
            TableColumn("Kind") { e in
                Text(Self.kind(e))
            }
            .width(90)
        } rows: {
            ForEach(sortedEntries) { e in
                // Drag via a classic NSItemProvider: a local row carries its real
                // file URL, a remote row a file promise streamed on a background
                // queue (so a remote drag-out never blocks the main thread). Both
                // also carry the pane-items type, which makes the in-app drop fire.
                TableRow(e).itemProvider { makeProvider(for: e) }
            }
        }
        // Inset style: content is slightly inset from the pane edges and the
        // selected row is drawn as a rounded-corner highlight instead of a
        // full-bleed square bar (matches the panel's rounded corners).
        .tableStyle(.inset)
        .contextMenu(forSelectionType: String.self) { ids in
            Button("新建文件夹") { newFolder() }
            Button("重命名") { beginRename(ids.first ?? pane.selection.first) }
                .disabled(ids.count != 1 && pane.selection.count != 1)
            Button("删除", role: .destructive) {
                if !ids.isEmpty { pane.selection = ids }
                coordinator.focused = side
                confirmingDelete = true
            }
            .disabled(ids.isEmpty && pane.selection.isEmpty)
        } primaryAction: { ids in
            coordinator.focused = side
            guard let id = ids.first, let entry = pane.entries.first(where: { $0.path == id }) else { return }
            Task { await pane.openEntry(entry) }
        }
    }

    // MARK: Drag and drop

    /// The drag source for one row, plus the pane-items type so the in-app drop
    /// fires. Dragging a file OUT to another app needs a concrete local file URL
    /// (external drop targets don't pull a lazily-promised file vended through a
    /// SwiftUI Table): a local row carries its own path, and a remote row carries
    /// its cached copy only if the file has been opened before. An uncached remote
    /// file still drags inside the app (that reads shared state), just not out.
    /// Records the drag in shared state for the in-app drop to read (the provider's
    /// custom data doesn't survive SwiftUI's drop decoding, so the drop uses this).
    private func makeProvider(for entry: RemoteEntry) -> NSItemProvider {
        coordinator.draggedItems = (from: side, paths: [entry.path])
        let fileURL: URL? = pane.source == .local
            ? URL(fileURLWithPath: entry.path)
            : pane.cachedLocalURL(for: entry)
        let provider = fileURL.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
        provider.suggestedName = entry.name
        // Carry the pane-items type so `.dropDestination(for: PaneDragPayload)`
        // targets and fires on this drag (its data isn't read — see handlePaneDrop).
        let payload = PaneDragPayload(side: side == .left ? "left" : "right", paths: [entry.path])
        if let data = try? JSONEncoder().encode(payload) {
            provider.registerDataRepresentation(
                forTypeIdentifier: PaneDragPayload.type.identifier, visibility: .all
            ) { $0(data, nil); return nil }
        }
        return provider
    }

    /// Routes a drop to either the in-app pane transfer or an external file
    /// import — discriminating by what actually dropped, not by the shared drag
    /// state. That state can be left stale by a cancelled or same-pane in-app
    /// drag, and a stale value must never keep hijacking external drops (the bug
    /// that made Finder / WeChat drags silently fail). An external file drag
    /// decodes to real `.external` file URLs and never carries the pane-items
    /// type; an in-app pane drag decodes to nothing through a Table and is
    /// recognized by the shared state in `handlePaneDrop`.
    private func handleDrop(_ items: [PaneDropItem]) -> Bool {
        let urls: [URL] = items.compactMap {
            if case .external(let url) = $0, url.isFileURL { return url }
            return nil
        }
        // No external files: this is (or should be) an in-app pane drag.
        if urls.isEmpty { return handlePaneDrop() }
        // External files: drop any stale in-app state so a later pane drag starts
        // clean, then copy the files into this pane (a remote pane uploads them).
        coordinator.draggedItems = nil
        let target = side
        let coordinator = coordinator
        Task { @MainActor in
            // External files COPY in (Finder's cross-app convention); the source
            // is the local filesystem, the destination this pane. `from: nil`
            // tells the coordinator these are external URLs.
            await coordinator.transferDropped(
                items: [], from: nil, externalURLs: urls, to: target, move: false)
        }
        return true
    }

    /// Handles a pane-to-pane drop. The dragged rows come from shared state (set
    /// at drag start); this fires only for an in-app drag (external drags carry no
    /// pane-items type). A drop onto the originating pane is ignored.
    ///
    /// Finder-like intent: dragging within the same source (local→local, or the
    /// same remote host) moves; dragging across sources (upload/download) copies.
    /// Command forces move, Option forces copy.
    private func handlePaneDrop() -> Bool {
        let target = side
        guard let dragged = coordinator.draggedItems else { return false }
        // Consume the shared state regardless of outcome, so a drop onto the
        // originating pane (or an empty payload) can't leave it stale to misroute
        // the next drop.
        coordinator.draggedItems = nil
        guard dragged.from != target, !dragged.paths.isEmpty else { return false }
        let from = dragged.from
        let paths = dragged.paths
        let sameSource = coordinator.pane(from).source == coordinator.pane(target).source
        let flags = NSEvent.modifierFlags
        let move = flags.contains(.command) ? true : (flags.contains(.option) ? false : sameSource)
        let coordinator = coordinator
        Task { @MainActor in
            await coordinator.transferDropped(items: paths, from: from, externalURLs: [], to: target, move: move)
        }
        return true
    }

    private var pathBar: some View {
        HStack(spacing: 4) {
            Button { coordinator.focused = side; Task { await pane.goUp() } } label: { Image(systemName: "chevron.up") }
                .help("上一级")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    let crumbs = Self.breadcrumbs(pane.currentPath)
                    ForEach(crumbs, id: \.path) { crumb in
                        Button(crumb.name) { coordinator.focused = side; Task { await pane.navigate(to: crumb.path) } }
                            .buttonStyle(.link)
                        if crumb.path != crumbs.last?.path { Text("/").foregroundStyle(.secondary) }
                    }
                }
            }
            Spacer(minLength: 0)
            Button { coordinator.focused = side; coordinator.goToPathPresented = true } label: {
                Image(systemName: "arrow.right.to.line")
            }
            .help("前往路径… (⌘⇧G)")
            Button { coordinator.focused = side; pane.revealCurrentDirectoryInFinder() } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .help("在 Finder 中打开当前文件夹")
            .disabled(pane.source != .local)
            Button { newFolder() } label: { Image(systemName: "folder.badge.plus") }
                .help("新建文件夹")
            Button { beginRename(pane.selection.first) } label: { Image(systemName: "pencil") }
                .help("重命名")
                .disabled(pane.selection.count != 1)
            Button { coordinator.focused = side; confirmingDelete = true } label: { Image(systemName: "trash") }
                .help("删除")
                .disabled(pane.selection.isEmpty)
        }
        .padding(8)
    }

    private func newFolder() {
        coordinator.focused = side
        Task { await coordinator.newFolderInFocused() }
    }

    private func beginRename(_ path: String?) {
        guard let path else { return }
        coordinator.focused = side
        renameTarget = path
        renameText = RemotePath.name(of: path)
        renameProblem = nil
        renaming = true
    }

    private func commitRename() {
        guard let target = renameTarget else { return }
        if let reason = BrowserCoordinator.renameError(renameText) {
            // Surface the reason in the error banner.
            coordinator.lastError = reason
            return
        }
        coordinator.focused = side
        let name = renameText.trimmingCharacters(in: .whitespaces)
        Task { await coordinator.renameInFocused(target, to: name) }
    }

    static func breadcrumbs(_ path: String) -> [(name: String, path: String)] {
        var result: [(String, String)] = [("/", "/")]
        var acc = ""
        for part in path.split(separator: "/") {
            acc += "/" + part
            result.append((String(part), acc))
        }
        return result
    }

    static func order(_ a: RemoteEntry, _ b: RemoteEntry) -> Bool {
        if a.resolvedIsDirectory != b.resolvedIsDirectory { return a.resolvedIsDirectory }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    static func icon(_ e: RemoteEntry) -> String {
        if e.isSymlink { return "link" }
        return e.resolvedIsDirectory ? "folder" : "doc"
    }

    static func kind(_ e: RemoteEntry) -> String {
        if e.resolvedIsDirectory { return "Folder" }
        let ext = (e.name as NSString).pathExtension
        return ext.isEmpty ? "File" : ext.uppercased()
    }
}
