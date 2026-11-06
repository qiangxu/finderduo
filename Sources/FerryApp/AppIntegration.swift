import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

/// Single place the menu bar item, the global hot-key and the "open folder"
/// entry points route through to bring FinderDuo forward (and optionally point a
/// pane at a folder). The window and model outlive any one view, so this holds
/// the actions the scene wires up once and everything else calls.
@MainActor
public final class AppFront {
    public static let shared = AppFront()
    private init() {}

    /// Opens (or focuses) the main window. Set by the scene.
    var openWindow: (() -> Void)?
    /// Points the focused pane at a local folder. Set by the scene.
    var openLocalPath: ((String) -> Void)?

    /// Brings the app and its window to the front.
    public func show() {
        openWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Fronts the app and opens `path` (a local folder) in the focused pane.
    public func openLocal(_ path: String) {
        show()
        openLocalPath?(path)
    }
}

/// App delegate: registers the Services provider, handles "Open With FinderDuo"
/// launches, and re-shows the window when the Dock icon is clicked.
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let services = ServiceProvider()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        HotKeyCenter.shared.register()
    }

    /// Finder "打开方式 → FinderDuo" (we register as an alternate handler for
    /// folders) launches the app with the folder URLs.
    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.isFileURL {
            AppFront.shared.openLocal(url.path)
        }
    }

    /// Clicking the Dock icon with no visible window re-opens one.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { AppFront.shared.show() }
        return true
    }
}

/// Backs the "用 FinderDuo 打开" Services item (NSMessage `openWithFinderDuo`).
final class ServiceProvider: NSObject {
    @objc func openWithFinderDuo(
        _ pboard: NSPasteboard, userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>?
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !paths.isEmpty else { return }
        MainActor.assumeIsolated {
            // Open the first selected folder; a file's parent directory.
            let first = paths[0]
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: first, isDirectory: &isDir)
            AppFront.shared.openLocal(isDir.boolValue ? first : (first as NSString).deletingLastPathComponent)
        }
    }
}

/// Carbon global hot-key (⌥Space): works without Accessibility permission.
/// Registering more than once is harmless — the old registration is replaced.
@MainActor
public final class HotKeyCenter {
    public static let shared = HotKeyCenter()
    private var ref: EventHotKeyRef?
    private var installed = false
    private init() {}

    public func register() {
        if !installed {
            var spec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 1, &spec, nil, nil)
            installed = true
        }
        if let ref { UnregisterEventHotKey(ref); self.ref = nil }
        let id = EventHotKeyID(signature: OSType(0x4644_4B59), id: 1)  // 'FDKY'
        RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &ref)
    }
}

/// Bare C callback (no captures) for the hot-key: hop to the main actor and show.
private func hotKeyHandler(
    _ next: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    MainActor.assumeIsolated { AppFront.shared.show() }
    return noErr
}

/// Launch-at-login via the modern Service Management API (macOS 13+). A no-op
/// outside a proper app bundle (a bare `swift run`), where registration throws.
public enum LoginItem {
    public static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("FinderDuo login item \(enabled ? "register" : "unregister") failed: \(error)")
        }
    }
}
