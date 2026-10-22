import FerryKit
import Foundation

/// Maps a `SourceRef` to a connected `FileSource`. Remote sources are connected lazily and
/// cached one session per favorite, so two panes can sit on two hosts at once.
@MainActor
public final class ConnectionPool {
    private let favorites: () -> [Favorite]
    private let knownHosts: KnownHostsStore
    private let credentials: CredentialStore
    private let confirmHostKey: @Sendable (_ host: String, _ port: Int, _ fingerprint: String) async -> Bool
    private let connector: Connector

    private let localSource = LocalFileSource()
    private let transferLocalSource = LocalFileSource(showHidden: true)
    private var sessions: [UUID: SFTPSession] = [:]
    private var inflight: [UUID: Task<SFTPSession, Error>] = [:]

    public init(
        favorites: @escaping () -> [Favorite],
        knownHosts: KnownHostsStore,
        credentials: CredentialStore,
        confirmHostKey: @escaping @Sendable (_ host: String, _ port: Int, _ fingerprint: String) async -> Bool,
        connector: @escaping Connector = defaultConnector
    ) {
        self.favorites = favorites
        self.knownHosts = knownHosts
        self.credentials = credentials
        self.confirmHostKey = confirmHostKey
        self.connector = connector
    }

    public func source(for ref: SourceRef) async throws -> FileSource {
        switch ref {
        case .local:
            return localSource
        case .favorite(let id):
            return try await session(for: id)
        }
    }

    /// The source to use for transfer bytes. Local gets one shared `showHidden: true` instance so
    /// recursive copies include dotfiles; remote sessions have no hidden filter and are the same
    /// cached instance as `source(for:)`. Shared instances keep same-source moves on the rename path.
    public func transferSource(for ref: SourceRef) async throws -> FileSource {
        switch ref {
        case .local: return transferLocalSource
        case .favorite: return try await source(for: ref)
        }
    }

    /// Resolves where a pane should land on `ref`: `overridePath` or the favorite's initial
    /// path; a blank path means HOME (falling back to "." then "/").
    public func landingPath(for favorite: Favorite, overridePath: String? = nil) async throws -> String {
        let source = try await source(for: .favorite(favorite.id))
        let effective = overridePath ?? favorite.initialPath
        if !effective.isEmpty {
            _ = try await source.list(effective)
            return effective
        }
        var candidates: [String] = []
        if let home = try? await source.homeDirectory(), !home.isEmpty { candidates.append(home) }
        candidates += [".", "/"]
        var lastError: Error = SFTPError.io("could not list initial directory")
        for candidate in candidates {
            do {
                _ = try await source.list(candidate)
                return candidate
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Drops the cached session for one favorite (e.g. after it died) so the next call reconnects.
    public func disconnect(_ id: UUID) async {
        inflight[id]?.cancel()
        inflight[id] = nil
        if let s = sessions.removeValue(forKey: id) { await s.disconnect() }
    }

    public func disconnectAll() async {
        for task in inflight.values { task.cancel() }
        inflight = [:]
        let live = Array(sessions.values)
        sessions = [:]
        for s in live { await s.disconnect() }
    }

    public func forgetHost(host: String, port: Int) throws {
        try knownHosts.remove(host: host, port: port)
    }

    private func session(for id: UUID) async throws -> SFTPSession {
        if let existing = sessions[id] { return existing }
        if let task = inflight[id] { return try await task.value }
        guard let favorite = favorites().first(where: { $0.id == id }) else {
            throw SFTPError.io("Unknown favorite.")
        }
        let auth = try makeAuth(favorite)
        let validator = TOFUHostKeyValidator(store: knownHosts, confirm: confirmHostKey)
        let connector = self.connector
        let task = Task {
            try await connector(
                favorite.host, favorite.port, favorite.username, auth, validator,
                favorite.jumpHost, favorite.jumpPort
            )
        }
        inflight[id] = task
        do {
            let s = try await task.value
            guard inflight[id] == task else {
                // disconnected while connecting
                await s.disconnect()
                throw SFTPError.io("Connection cancelled.")
            }
            inflight[id] = nil
            sessions[id] = s
            return s
        } catch {
            if inflight[id] == task { inflight[id] = nil }
            throw error
        }
    }

    private func makeAuth(_ favorite: Favorite) throws -> AuthInput {
        switch favorite.auth {
        case .password:
            guard let password = (try? credentials.password(for: favorite.id)) ?? nil else {
                throw SFTPError.io("No saved password for this favorite.")
            }
            return .password(password)
        case .privateKey:
            guard let path = favorite.privateKeyPath, !path.isEmpty else {
                throw SFTPError.io("No private key path configured.")
            }
            return .ed25519(privateKeyPEMPath: path)
        }
    }
}
