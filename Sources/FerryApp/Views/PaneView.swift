import FerryKit
import SwiftUI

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
        .onChange(of: pane.selection) { _, _ in coordinator.focused = side }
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
        Table(sortedEntries, selection: $pane.selection) {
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
