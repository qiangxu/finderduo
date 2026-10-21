import FerryKit
import SwiftUI

struct RootView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var coordinator: BrowserCoordinator
    @ObservedObject var prompter: HostKeyPrompter
    @Environment(\.scenePhase) private var scenePhase
    @State private var showConnect = false
    @State private var editing: Favorite?

    init(model: AppModel) {
        self.model = model
        self.coordinator = model.coordinator
        self.prompter = model.prompter
    }

    var body: some View {
        NavigationSplitView {
            RecentsSidebar(model: model, coordinator: coordinator, finder: model.finder,
                           showConnect: $showConnect, editing: $editing)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            DualPaneView(coordinator: coordinator)
        }
        .frame(minWidth: 900, minHeight: 560)
        .task { await model.landDefaultPanes() }
        // Poll Finder's front window while the app is active; stop when permission is denied
        // (finder.available flips to false) or the app leaves the foreground.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled && model.finder.available {
                await model.finder.poll()
                if !model.finder.available { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        .sheet(isPresented: $showConnect) {
            ConnectView(model: model, initial: editing) { showConnect = false }
        }
        .alert("Unknown host key", isPresented: Binding(
            get: { prompter.request != nil },
            set: { if !$0, prompter.request != nil { prompter.resolve(false) } }
        )) {
            Button("Trust and Connect") { prompter.resolve(true) }
            Button("Cancel", role: .cancel) { prompter.resolve(false) }
        } message: {
            Text("Host \(prompter.request.map { Self.hostPort($0.host, $0.port) } ?? "") has not been seen before.\nFingerprint:\n\(prompter.request?.fingerprint ?? "")")
        }
        .alert("Error", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    static func hostPort(_ host: String, _ port: Int) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}
