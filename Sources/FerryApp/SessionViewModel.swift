import FerryKit
import Foundation
import SwiftUI

/// UI state for the single active SFTP session.
@MainActor
public final class SessionViewModel: ObservableObject {
    public typealias Connector = FerryApp.Connector

    @Published public private(set) var currentPath: String = "/"
    @Published public private(set) var entries: [RemoteEntry] = []
    @Published public private(set) var state: SessionState = .disconnected
    /// The favorite backing the live session, so the browser can save the current
    /// directory as a second-level bookmark under the right connection.
    @Published public private(set) var activeFavoriteID: UUID?
    /// Non-fatal error from an action on a live session; shown as a banner without replacing the browser.
    @Published public private(set) var errorMessage: String?

    private var session: SFTPSession?
    private var generation = 0

    private let knownHosts: KnownHostsStore
    private let cache: CachePaths
    private let opener: FileOpening
    private let passwordProvider: @Sendable (UUID) -> String?
    private let confirmHostKey: @Sendable (_ host: String, _ port: Int, _ fingerprint: String) async -> Bool
    private let connector: Connector

    public init(
        knownHosts: KnownHostsStore,
        cache: CachePaths,
        opener: FileOpening = WorkspaceFileOpener(),
        passwordProvider: @escaping @Sendable (UUID) -> String?,
        confirmHostKey: @escaping @Sendable (_ host: String, _ port: Int, _ fingerprint: String) async -> Bool,
        connector: @escaping Connector = defaultConnector
    ) {
        self.knownHosts = knownHosts
        self.cache = cache
        self.opener = opener
        self.passwordProvider = passwordProvider
        self.confirmHostKey = confirmHostKey
        self.connector = connector
    }

    /// Connects to `favorite`. `overridePath`, when given, replaces the favorite's
    /// initial path — this is how a second-level bookmark lands straight in its directory.
    public func connect(_ favorite: Favorite, overridePath: String? = nil) async {
        generation += 1
        let myGeneration = generation
        let effectivePath = overridePath ?? favorite.initialPath

        if let old = session {
            session = nil
            await old.disconnect()
        }
        entries = []
        errorMessage = nil
        state = .connecting

        let auth: AuthInput
        switch favorite.auth {
        case .password:
            guard let password = passwordProvider(favorite.id) else {
                state = .failed("No saved password for this favorite.")
                return
            }
            auth = .password(password)
        case .privateKey:
            guard let path = favorite.privateKeyPath, !path.isEmpty else {
                state = .failed("No private key path configured.")
                return
            }
            auth = .ed25519(privateKeyPEMPath: path)
        }

        let validator = TOFUHostKeyValidator(store: knownHosts, confirm: confirmHostKey)
        do {
            let newSession = try await connector(
                favorite.host, favorite.port, favorite.username, auth, validator,
                favorite.jumpHost, favorite.jumpPort
            )
            if myGeneration != generation {
                // A newer connect superseded this one while we were waiting.
                await newSession.disconnect()
                return
            }
            session = newSession
            let path: String
            let listed: [RemoteEntry]
            if effectivePath.isEmpty {
                // Blank path means "land in HOME": realpath("."), then fall back.
                var candidates: [String] = []
                if let home = try? await newSession.homeDirectory(), !home.isEmpty {
                    candidates.append(home)
                }
                candidates += [".", "/"]
                var resolved: (String, [RemoteEntry])?
                var lastError: Error = SFTPError.io("could not list initial directory")
                for candidate in candidates {
                    do {
                        resolved = (candidate, try await newSession.list(candidate))
                        break
                    } catch {
                        lastError = error
                    }
                }
                guard let resolved else { throw lastError }
                (path, listed) = resolved
            } else {
                path = effectivePath
                listed = try await newSession.list(path)
            }
            guard myGeneration == generation else { return }
            currentPath = path
            entries = listed
            activeFavoriteID = favorite.id
            state = .connected
        } catch {
            guard myGeneration == generation else { return }
            if let stale = session {
                session = nil
                await stale.disconnect()
            }
            state = .failed(describe(error))
        }
    }

    /// Removes the stored host key so the next connect prompts again (TOFU).
    /// The store is case-insensitive; pass the host as saved on the favorite.
    public func forgetHost(host: String, port: Int) {
        do {
            try knownHosts.remove(host: host, port: port)
        } catch {
            reportNonFatal("Could not forget host: \(error)")
        }
    }

    public func navigate(to path: String) async {
        guard let session else { return }
        let myGeneration = generation
        do {
            let listed = try await session.list(path)
            guard myGeneration == generation else { return }
            currentPath = path
            entries = listed
        } catch {
            guard myGeneration == generation else { return }
            reportNonFatal(describe(error))
        }
    }

    public func goUp() async {
        let parent = RemotePath.parent(currentPath)
        guard parent != currentPath else { return }
        await navigate(to: parent)
    }

    public func open(_ entry: RemoteEntry) async {
        if entry.isDirectory {
            await navigate(to: entry.path)
            return
        }
        guard let session else { return }
        let coordinator = FileOpenCoordinator(session: session, cache: cache, opener: opener)
        do {
            try await coordinator.open(entry)
        } catch {
            reportNonFatal(describe(error))
        }
    }

    public func upload(_ localURL: URL) async {
        guard let session else { return }
        let myGeneration = generation
        let remote = RemotePath.join(currentPath, localURL.lastPathComponent)
        do {
            try await session.upload(localURL, to: remote)
            guard myGeneration == generation else { return }
            await navigate(to: currentPath)
        } catch {
            guard myGeneration == generation else { return }
            reportNonFatal(describe(error))
        }
    }

    public func dismissError() {
        errorMessage = nil
    }

    /// Errors from actions on a live session must not tear the session down: a connected
    /// session stays connected and the message goes to the banner. Without a live session
    /// there is nothing to preserve, so it is shown as a failed state.
    private func reportNonFatal(_ message: String) {
        if state == .connected {
            errorMessage = message
        } else {
            state = .failed(message)
        }
    }

    public func disconnect() async {
        generation += 1
        if let old = session {
            session = nil
            await old.disconnect()
        }
        entries = []
        errorMessage = nil
        activeFavoriteID = nil
        state = .disconnected
    }
}
