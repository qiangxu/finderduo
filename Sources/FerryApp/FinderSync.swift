import FerryKit
import Foundation

/// Thrown when macOS denies Ferry permission to control Finder (Automation / TCC).
public struct FinderPermissionDenied: Error, Equatable {
    public init() {}
}

/// Reads Finder window targets. Injectable so tests need no real Finder.
public protocol FinderQuerying: Sendable {
    func frontWindowTarget() throws -> String?
    func allWindowTargets() throws -> [String]
}

/// Real implementation backed by `NSAppleScript`. The first call triggers the
/// "Ferry wants to control Finder" prompt.
public struct AppleScriptFinderQuery: FinderQuerying {
    public init() {}

    public func frontWindowTarget() throws -> String? {
        let src = """
        tell application "Finder"
            if (count of Finder windows) is 0 then return ""
            return POSIX path of (target of front Finder window as alias)
        end tell
        """
        let out = try Self.run(src)?.stringValue
        guard let out, !out.isEmpty else { return nil }
        return Self.normalize(out)
    }

    public func allWindowTargets() throws -> [String] {
        let src = """
        tell application "Finder"
            set out to {}
            repeat with w in (every Finder window)
                try
                    set end of out to POSIX path of (target of w as alias)
                end try
            end repeat
            return out
        end tell
        """
        guard let desc = try Self.run(src) else { return [] }
        var result: [String] = []
        if desc.numberOfItems > 0 {
            for i in 1...desc.numberOfItems {
                if let s = desc.atIndex(i)?.stringValue, !s.isEmpty { result.append(Self.normalize(s)) }
            }
        } else if let s = desc.stringValue, !s.isEmpty {
            result.append(Self.normalize(s))
        }
        return result
    }

    private static func normalize(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func run(_ source: String) throws -> NSAppleEventDescriptor? {
        guard let script = NSAppleScript(source: source) else { return nil }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
            // -1743: not authorized to send Apple events; -600: Finder not running is not a denial.
            if code == -1743 { throw FinderPermissionDenied() }
            return nil
        }
        return result
    }
}

/// Polls Finder's front window and feeds visited directories into the local recents.
@MainActor
public final class FinderSync: ObservableObject {
    @Published public private(set) var currentPath: String?
    @Published public private(set) var available: Bool = true

    private let query: FinderQuerying
    private let recents: RecentsStore
    private let now: () -> Date
    /// The Finder paths seen on the previous tick. A tick whose paths are
    /// unchanged skips the recents load+save entirely; only a path that is new
    /// since the last tick is upserted.
    private var lastSeen: Set<String> = []

    public init(query: FinderQuerying, recents: RecentsStore, now: @escaping () -> Date = Date.init) {
        self.query = query
        self.recents = recents
        self.now = now
    }

    public func poll() async {
        guard available else { return }
        let query = self.query
        do {
            let (front, all) = try await Task.detached {
                (try query.frontWindowTarget(), try query.allWindowTargets())
            }.value
            currentPath = front
            var seen: [String] = []
            for p in all + (front.map { [$0] } ?? []) where !seen.contains(p) { seen.append(p) }
            let seenSet = Set(seen)
            // Nothing changed since the last tick: don't touch recents.json.
            guard seenSet != lastSeen else { return }
            for p in seen where !lastSeen.contains(p) {
                _ = try? recents.upsert(source: .local, path: p, origin: .finder, now: now())
            }
            lastSeen = seenSet
        } catch is FinderPermissionDenied {
            available = false
        } catch {
            // Transient failure: keep polling.
        }
    }
}
