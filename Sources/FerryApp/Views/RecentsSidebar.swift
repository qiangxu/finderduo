import FerryKit
import SwiftUI

/// Maps a favorite's stored color label to a SwiftUI color (moved here from the deleted
/// FavoritesSidebar; used by the source headers below).
public func colorFromLabel(_ label: String?) -> Color {
    switch label {
    case "red": return .red
    case "orange": return .orange
    case "yellow": return .yellow
    case "green": return .green
    case "blue": return .blue
    case "purple": return .purple
    case "gray": return .gray
    default: return .clear
    }
}

/// Rename request for a recents entry.
private struct RecentRenameTarget: Identifiable {
    let id: UUID
}

/// Left sidebar: sources (Local + one per favorite) with their pinned / Finder / recent dirs.
/// Doubles as the switcher: taps open into the focused pane.
struct RecentsSidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var coordinator: BrowserCoordinator
    @ObservedObject var finder: FinderSync
    @ObservedObject var left: PaneViewModel
    @ObservedObject var right: PaneViewModel
    @Binding var showConnect: Bool
    @Binding var editing: Favorite?

    /// Most entries the merged "I'm Lucky" list shows per source — kept short on
    /// purpose, so the sidebar surfaces the few folders that actually matter
    /// rather than a long scroll of everything ever visited.
    private static let luckyLimit = 8

    @State private var entries: [RecentEntry] = []
    @State private var renameTarget: RecentRenameTarget?
    @State private var renameText: String = ""

    init(model: AppModel, coordinator: BrowserCoordinator, finder: FinderSync,
         showConnect: Binding<Bool>, editing: Binding<Favorite?>) {
        self.model = model
        self.coordinator = coordinator
        self.finder = finder
        // Nested ObservableObjects aren't observed through the coordinator, so observe panes directly.
        self.left = coordinator.left
        self.right = coordinator.right
        self._showConnect = showConnect
        self._editing = editing
    }

    var body: some View {
        List {
            sourceSection(.local, title: "本地", subtitle: nil, color: .clear)
            ForEach(model.favorites) { fav in
                sourceSection(.favorite(fav.id), title: fav.name,
                              subtitle: "\(fav.username)@\(fav.host)",
                              color: colorFromLabel(fav.colorLabel), favorite: fav)
            }
        }
        .onAppear(perform: reload)
        // A pane publishes currentPath/entries and then records into recents synchronously (no await
        // between), and onChange runs after that turn, so reload() sees the new entry. Source and
        // entries are watched too so revisits of the same path (which refresh lastVisited) reload.
        .onChange(of: left.currentPath) { _, _ in reload() }
        .onChange(of: right.currentPath) { _, _ in reload() }
        .onChange(of: left.source) { _, _ in reload() }
        .onChange(of: right.source) { _, _ in reload() }
        .onChange(of: left.entries.count) { _, _ in reload() }
        .onChange(of: right.entries.count) { _, _ in reload() }
        .onChange(of: finder.currentPath) { _, _ in reload() }
        .alert("改显示名", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("名称", text: $renameText)
            Button("保存") {
                if let t = renameTarget { rename(t.id, to: renameText) }
                renameTarget = nil
            }
            Button("取消", role: .cancel) { renameTarget = nil }
        }
        .toolbar {
            ToolbarItem {
                Button { editing = nil; showConnect = true } label: { Image(systemName: "plus") }
                    .help("新建连接")
            }
        }
    }

    // MARK: Sections

    @ViewBuilder
    private func sourceSection(_ source: SourceRef, title: String, subtitle: String?,
                               color: Color, favorite: Favorite? = nil) -> some View {
        let mine = entries.filter { $0.source == source }
        let pinned = mine.filter(\.pinned).sorted { $0.lastVisited > $1.lastVisited }
        let current = source == .local ? finder.currentPath : nil
        // One merged shortlist in place of the old separate Finder / Ferry recent
        // lists: Finder-visited and Ferry-visited dirs already dedup to one entry
        // per path, so rank them together by frecency (how often × how recently)
        // and keep only the top few. Pinned rows and the live Finder-current row
        // are shown above, so exclude them here to avoid a duplicate.
        let lucky = RecentsStore.topByFrecency(
            mine.filter { !$0.pinned && $0.path != current },
            now: Date(), limit: Self.luckyLimit)

        Section {
            if !pinned.isEmpty {
                subheader("钉住")
                ForEach(pinned) { entryRow($0) }
            }
            if source == .local, let cur = finder.currentPath {
                subheader("⟳ Finder 当前")
                dirRow(name: RecentsSidebar.name(of: cur), path: cur, source: source, pinned: false, entry: nil)
            }
            if !lucky.isEmpty {
                subheader("I'm Lucky")
                ForEach(lucky) { entryRow($0) }
            }
        } header: {
            sourceHeader(source, title: title, subtitle: subtitle, color: color, favorite: favorite)
        }
    }

    private func subheader(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func sourceHeader(_ source: SourceRef, title: String, subtitle: String?,
                              color: Color, favorite: Favorite?) -> some View {
        HStack {
            if favorite != nil {
                Circle().fill(color).frame(width: 8, height: 8)
            } else {
                Image(systemName: "laptopcomputer").font(.caption)
            }
            VStack(alignment: .leading) {
                Text(title).font(.body)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture { Task { await coordinator.openInFocusedPane(source: source, path: nil) } }
        .contextMenu {
            if let fav = favorite {
                Button("编辑连接...") { editing = fav; showConnect = true }
                Button("忘记 host") {
                    model.forgetHost(host: fav.host, port: fav.port)
                    if let j = fav.jumpHost, !j.isEmpty {
                        model.forgetHost(host: j, port: fav.jumpPort)
                    }
                }
                Button("删除连接", role: .destructive) { model.remove(fav) }
            }
        }
    }

    private func entryRow(_ e: RecentEntry) -> some View {
        dirRow(name: e.displayName, path: e.path, source: e.source, pinned: e.pinned, entry: e)
    }

    private func dirRow(name: String, path: String, source: SourceRef, pinned: Bool,
                        entry: RecentEntry?) -> some View {
        HStack {
            Image(systemName: pinned ? "pin.fill" : "folder").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading) {
                Text(name).font(.callout)
                Text(path).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture { Task { await coordinator.openInFocusedPane(source: source, path: path) } }
        .contextMenu {
            if let e = entry {
                Button(e.pinned ? "取消钉住" : "钉住") { setPinned(e.id, !e.pinned) }
                Button("改显示名...") { renameText = e.displayName; renameTarget = RecentRenameTarget(id: e.id) }
                Button("从最近中移除", role: .destructive) { remove(e.id) }
            }
        }
    }

    // MARK: Store actions

    private func reload() {
        entries = (try? coordinator.recents.load()) ?? entries
    }

    private func setPinned(_ id: UUID, _ pinned: Bool) {
        if let list = try? coordinator.recents.setPinned(id, pinned) { entries = list }
    }

    private func remove(_ id: UUID) {
        if let list = try? coordinator.recents.remove(id) { entries = list }
    }

    private func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, var list = try? coordinator.recents.load(),
              let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].displayName = trimmed
        do {
            try coordinator.recents.save(list)
            entries = list
        } catch {
            // Keep the old entries so the UI never shows an unpersisted name.
        }
    }

    private static func name(of path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
