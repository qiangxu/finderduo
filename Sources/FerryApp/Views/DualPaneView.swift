import FerryKit
import SwiftUI

/// Two resizable panes side by side with a focus highlight, an error banner and the
/// overwrite-conflict dialog.
struct DualPaneView: View {
    @ObservedObject var coordinator: BrowserCoordinator
    @ObservedObject private var conflicts: ConflictPrompter
    @State private var confirmingDelete = false

    init(coordinator: BrowserCoordinator) {
        self.coordinator = coordinator
        self.conflicts = coordinator.conflicts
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
        }
        .confirmationDialog(
            "目标位置已存在同名文件",
            isPresented: Binding(get: { conflicts.pendingPath != nil }, set: { if !$0 { conflicts.resolve(.skip) } }),
            titleVisibility: .visible
        ) {
            Button("跳过") { conflicts.resolve(.skip) }
            Button("替换", role: .destructive) { conflicts.resolve(.replace) }
            Button("两者都留") { conflicts.resolve(.keepBoth) }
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
