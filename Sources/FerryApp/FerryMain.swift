import AppKit
import FerryKit
import SwiftUI

struct FerryRootApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    init() {
        // Running as a bare SwiftPM executable (no .app bundle): become a regular foreground app.
        NSApplication.shared.setActivationPolicy(.regular)
        // Bare SwiftPM executable: set the Dock icon at runtime (path relative to CWD, e.g. `swift run` from the repo).
        if let icon = NSImage(contentsOfFile: "icon/Ferry.icns") {
            NSApplication.shared.applicationIconImage = icon
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        // A single unique window, not a WindowGroup: a WindowGroup lets macOS
        // restore the last session's window AND instantiate its own initial
        // one, so the app opened two windows every launch. `Window` is one
        // instance that restoration can't duplicate; openWindow(id:) still
        // brings it forward or recreates it when closed.
        Window("FinderDuo", id: "main") {
            MainWindow(model: model)
        }
        .commands {
            CommandGroup(after: .pasteboard) {
                Button("清空缓存") { model.clearCache() }
            }
        }

        // Menu bar presence: FinderDuo is a keystroke (or click) away even when
        // its window is closed. It keeps its Dock icon too — not a hidden
        // menu-bar-only app — so it can also sit next to Finder in the Dock.
        MenuBarExtra("FinderDuo", systemImage: "square.lefthalf.filled") {
            MenuBarContent(model: model)
        }
    }
}

/// The window's content, plus the one-time wiring of the shared front/open
/// actions (openWindow is a view-environment action, so it is captured here).
struct MainWindow: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        RootView(model: model)
            .onAppear {
                // openWindow refocuses the window (or makes a new one if closed);
                // openLocalPath points the focused pane at a folder.
                AppFront.shared.openWindow = { openWindow(id: "main") }
                AppFront.shared.openLocalPath = { path in
                    Task { await model.coordinator.openInFocusedPane(source: .local, path: path) }
                }
            }
    }
}

/// The menu shown from the menu bar icon.
struct MenuBarContent: View {
    @ObservedObject var model: AppModel
    @State private var launchAtLogin = LoginItem.isEnabled

    var body: some View {
        Button("打开 FinderDuo") { AppFront.shared.show() }
        Toggle("开机自启", isOn: $launchAtLogin)
            .onChange(of: launchAtLogin) { _, on in LoginItem.setEnabled(on) }
        Button("清空缓存") { model.clearCache() }
        Divider()
        Button("退出 FinderDuo") { NSApp.terminate(nil) }
    }
}

public enum FerryMain {
    public static func main() {
        FerryRootApp.main()
    }
}
