import FerryKit
import SwiftUI

/// Two resizable panes side by side with a focus highlight, an error banner and the
/// overwrite-conflict dialog.
struct DualPaneView: View {
    @ObservedObject var coordinator: BrowserCoordinator
    @ObservedObject private var conflicts: ConflictPrompter
    @ObservedObject private var downloads: DownloadMonitor
    @State private var confirmingDelete = false

    init(coordinator: BrowserCoordinator) {
        self.coordinator = coordinator
        self.conflicts = coordinator.conflicts
        self.downloads = coordinator.downloads
    }

    var body: some View {
        VStack(spacing: 0) {
            if let message = coordinator.lastError {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(message).lineLimit(2)
                    Spacer()
                    Button { coordinator.lastError = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .help("关闭")
                }
                .padding(8)
                .background(.red.opacity(0.15))
            }
            HSplitView {
                pane(.left, coordinator.left)
                pane(.right, coordinator.right)
            }
            if let progress = coordinator.transferProgress {
                transferBar(progress)
            }
            if !downloads.items.isEmpty {
                downloadsBar
            }
        }
        .confirmationDialog(
            "目标位置已存在同名文件",
            isPresented: Binding(get: { conflicts.pendingPath != nil }, set: { if !$0 { conflicts.resolve(.skip) } }),
            titleVisibility: .visible
        ) {
            // Each action has an "全部" twin that applies the same choice to every
            // remaining conflict in this transfer, so a large merge needs one tap.
            Button("跳过") { conflicts.resolve(.skip) }
            Button("替换", role: .destructive) { conflicts.resolve(.replace) }
            Button("两者都留") { conflicts.resolve(.keepBoth) }
            Button("全部跳过") { conflicts.resolve(.skip, applyToAll: true) }
            Button("全部替换", role: .destructive) { conflicts.resolve(.replace, applyToAll: true) }
            Button("全部都留") { conflicts.resolve(.keepBoth, applyToAll: true) }
        } message: {
            Text(conflicts.pendingPath ?? "")
        }
        // Finder-style ⌘⌫ deletes the focused pane's selection (local → Trash,
        // remote → rm). A zero-size button carries the shortcut without taking
        // layout or intercepting clicks.
        .background {
            Button("") {
                if !coordinator.focusedPane.selection.isEmpty { confirmingDelete = true }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .confirmationDialog(
            "删除 \(coordinator.focusedPane.selection.count) 项？",
            isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                Task { await coordinator.deleteSelectedInFocused() }
            }
            .keyboardShortcut(.defaultAction)  // Enter confirms; Escape cancels via the .cancel role.
            Button("取消", role: .cancel) {}
        } message: {
            Text(coordinator.focusedPane.source == .local
                 ? "文件会移到废纸篓，可从废纸篓恢复。"
                 : "远程删除无法撤销。")
        }
    }

    /// A slim bottom bar shown while a transfer runs. Determinate once the
    /// engine knows the total byte count, indeterminate until then.
    @ViewBuilder
    private func transferBar(_ progress: TransferProgress) -> some View {
        let name = (progress.currentItem as NSString).lastPathComponent
        HStack(spacing: 8) {
            if progress.totalBytes > 0 {
                ProgressView(value: Double(progress.completedBytes),
                             total: Double(progress.totalBytes))
                    .frame(maxWidth: 240)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(name.isEmpty ? "正在传输…" : "正在传输 \(name)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    /// A bottom status bar listing in-flight open-to-view downloads: each a name,
    /// a progress bar, bytes, and a cancel button. Scrolls once more than a few
    /// run at once, so many concurrent downloads never grow the bar unbounded.
    private var downloadsBar: some View {
        ScrollView(.vertical, showsIndicators: downloads.items.count > 3) {
            VStack(spacing: 4) {
                ForEach(downloads.items) { item in
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                        Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle)
                        if item.total > 0 {
                            ProgressView(value: Double(item.completed),
                                         total: Double(max(item.total, item.completed)))
                                .frame(width: 120)
                            Text(Self.percent(item)).font(.caption2).monospacedDigit()
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Spacer(minLength: 4)
                        Text(Self.sizeText(item)).font(.caption2).monospacedDigit()
                            .foregroundStyle(.secondary)
                        Button { downloads.cancel(item.id) } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("取消下载")
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .frame(maxHeight: downloads.items.count > 3 ? 92 : nil)
        .background(.bar)
    }

    private static func percent(_ item: DownloadMonitor.Item) -> String {
        guard item.total > 0 else { return "" }
        return "\(Int(min(1, Double(item.completed) / Double(item.total)) * 100))%"
    }

    private static func sizeText(_ item: DownloadMonitor.Item) -> String {
        let done = ByteCountFormatter.string(fromByteCount: item.completed, countStyle: .file)
        guard item.total > 0 else { return done }
        return "\(done) / \(ByteCountFormatter.string(fromByteCount: item.total, countStyle: .file))"
    }

    private func pane(_ side: PaneSide, _ model: PaneViewModel) -> some View {
        PaneView(side: side, pane: model, coordinator: coordinator)
            .frame(minWidth: 280)
            .overlay {
                if coordinator.focused == side {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}
