import FerryKit
import SwiftUI

/// Two resizable panes side by side with a focus highlight, an error banner and the
/// overwrite-conflict dialog.
struct DualPaneView: View {
    @ObservedObject var coordinator: BrowserCoordinator
    @ObservedObject private var conflicts: ConflictPrompter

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
