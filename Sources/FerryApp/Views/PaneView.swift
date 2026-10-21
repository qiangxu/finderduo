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
            table
        }
        .simultaneousGesture(TapGesture().onEnded { coordinator.focused = side })
        .onChange(of: pane.selection) { _, new in
            if !new.isEmpty { coordinator.focused = side }
        }
        .onDrop(of: [.fileURL, PaneDragPayload.type], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        .overlay { if dropTargeted { RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 2) } }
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
                TableRow(e).itemProvider { dragProvider(for: e) }
            }
        }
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

    /// Drag source for one row. Always carries the in-app payload (pane to pane). Local items also
    /// carry the real file URL; remote items register a lazily fulfilled file (streamed on drop,
    /// never downloaded at drag start).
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
                    let dir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ferry-drag-\(UUID().uuidString)", isDirectory: true)
                    let url = dir.appendingPathComponent(delegate.name)
                    Task {
                        do {
                            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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
            provider.registerDataRepresentation(forTypeIdentifier: PaneDragPayload.type.identifier, visibility: .ownProcess) {
                $0(data, nil)
                return nil
            }
        }
        return provider
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let move = NSEvent.modifierFlags.contains(.command)
        let target = side
        let coordinator = coordinator
        let paneTypeID = PaneDragPayload.type.identifier
        let paneProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(paneTypeID) }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !paneProviders.isEmpty || !fileProviders.isEmpty else { return false }
        Task { @MainActor in
            if !paneProviders.isEmpty {
                // Pane to pane: default copy, command = move.
                var from: PaneSide?
                var paths: [String] = []
                for p in paneProviders {
                    guard let data = await Self.loadData(p, type: paneTypeID),
                          let payload = try? JSONDecoder().decode(PaneDragPayload.self, from: data) else { continue }
                    from = payload.side == "left" ? .left : .right
                    paths += payload.paths
                }
                guard let from, from != target, !paths.isEmpty else { return }
                await coordinator.transferDropped(items: paths, from: from, externalURLs: [], to: target, move: move)
            } else {
                // External drag-in from Finder or another app: always copy (upload into a remote pane).
                var urls: [URL] = []
                for p in fileProviders {
                    if let url = await Self.loadFileURL(p) { urls.append(url) }
                }
                guard !urls.isEmpty else { return }
                await coordinator.transferDropped(items: [], from: nil, externalURLs: urls, to: target, move: false)
            }
        }
        return true
    }

    private static func loadData(_ p: NSItemProvider, type: String) async -> Data? {
        await withCheckedContinuation { cont in
            p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in cont.resume(returning: data) }
        }
    }

    private static func loadFileURL(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL { cont.resume(returning: url) }
                else if let data = item as? Data { cont.resume(returning: URL(dataRepresentation: data, relativeTo: nil)) }
                else { cont.resume(returning: nil) }
            }
        }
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
