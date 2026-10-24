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
                .dropDestination(for: PaneDragPayload.self) { payloads, _ in
                    handlePaneDrop(payloads)
                } isTargeted: { dropTargeted = $0 }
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
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作无法撤销。")
        }
        .alert("重命名", isPresented: $renaming) {
            TextField("新名称", text: $renameText)
            Button("好") { commitRename() }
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
                // Drag via SwiftUI's Transferable (not a classic NSItemProvider):
                // a Table's .dropDestination only receives Transferable-sourced
                // drags, so both ends must speak the same PaneDragPayload type.
                TableRow(e).draggable(
                    PaneDragPayload(side: side == .left ? "left" : "right", paths: [e.path]))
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

    /// Drag source for one row, carrying the real file URL (local) or a lazily
    /// fulfilled file promise (remote) for dragging OUT to Finder / other apps.
    ///
    /// Temporarily unwired: rows now drag via `.draggable(PaneDragPayload)` so the
    /// Table's `.dropDestination` receives them (a classic NSItemProvider drag does
    /// not bridge to SwiftUI's Transferable drop). Retained to restore external
    /// drag-out via a unified Transferable (payload + file representation).
    private func dragProvider(for entry: RemoteEntry) -> NSItemProvider {
        let paths = [entry.path]
        let isLocal = pane.source == .local
        let provider: NSItemProvider
        if isLocal {
            provider = NSItemProvider(contentsOf: URL(fileURLWithPath: entry.path)) ?? NSItemProvider()
        } else {
            provider = NSItemProvider()
            if !entry.resolvedIsDirectory {
                let delegate = RemoteFilePromiseDelegate(
                    name: entry.name, path: entry.path,
                    sourceProvider: { [pool = coordinator.pool, ref = pane.source] in try await pool.source(for: ref) })
                let type = UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
                provider.registerFileRepresentation(
                    forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all
                ) { completion in
                    Task {
                        do {
                            let dir = try FerryDragTemp.makeItemDirectory()
                            let url = dir.appendingPathComponent(delegate.name)
                            try await RemoteFilePromiseDelegate.write(
                                path: delegate.path, from: try await delegate.sourceProvider(), to: url)
                            completion(url, false, nil)
                        } catch {
                            completion(nil, false, error)
                        }
                    }
                    return nil
                }
            }
        }
        provider.suggestedName = entry.name
        let payload = PaneDragPayload(side: side == .left ? "left" : "right", paths: paths)
        if let data = try? JSONEncoder().encode(payload) {
            provider.registerDataRepresentation(forTypeIdentifier: PaneDragPayload.type.identifier, visibility: .all) {
                $0(data, nil)
                return nil
            }
        }
        return provider
    }

    /// Handles a pane-to-pane drop (the `.dropDestination` already decoded the
    /// payloads). A drop onto the originating pane is ignored.
    ///
    /// Finder-like intent: dragging within the same source (local→local, or the
    /// same remote host) moves; dragging across sources (upload/download) copies.
    /// Command forces move, Option forces copy.
    private func handlePaneDrop(_ payloads: [PaneDragPayload]) -> Bool {
        let target = side
        var from: PaneSide?
        var paths: [String] = []
        for payload in payloads {
            from = payload.side == "left" ? .left : .right
            paths += payload.paths
        }
        guard let from, from != target, !paths.isEmpty else { return false }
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
