import Citadel
import Crypto
import Foundation
import NIO
import NIOConcurrencyHelpers
import NIOSSH

/// How to authenticate to the SFTP server.
public enum AuthInput: Sendable {
    case password(String)
    /// Path to an unencrypted OpenSSH ed25519 private key (PEM text).
    case ed25519(privateKeyPEMPath: String)
}

/// A live SFTP connection: connect, list, download, upload, disconnect.
///
/// Host-key validation runs through the injected `HostKeyValidating` before the
/// connection is accepted; a rejected key aborts `connect` and no session is
/// returned.
public actor SFTPSession: FileSource {
    private let client: SSHClient
    /// The jump (ProxyJump) client, when connected through one. It must outlive
    /// `client` (the forwarded `target` session rides on it), so it is torn down
    /// last in `disconnect()`.
    private let jumpClient: SSHClient?
    private let sftp: SFTPClient
    /// The host this session connected to (used e.g. for cache keys).
    public nonisolated let host: String

    private init(host: String, client: SSHClient, jumpClient: SSHClient? = nil, sftp: SFTPClient) {
        self.host = host
        self.client = client
        self.jumpClient = jumpClient
        self.sftp = sftp
    }

    /// Connects to an SFTP server, optionally via a single jump (ProxyJump) host.
    ///
    /// - When `jumpHost` is nil or empty, connects directly to `host:port`
    ///   (unchanged single-hop behavior).
    /// - When `jumpHost` is non-empty, connects to the jump host first (its host
    ///   key validated through `validator`), then opens a forwarded hop to
    ///   `host:port` (the target host key validated separately through the same
    ///   `validator`), and opens SFTP on the target. Both hops are TOFU-validated;
    ///   a changed key on either hop aborts the connect.
    ///
    /// The jump and target hops authenticate with the same `username` + `auth`.
    public static func connect(
        host: String,
        port: Int,
        username: String,
        auth: AuthInput,
        validator: HostKeyValidating,
        jumpHost: String? = nil,
        jumpPort: Int = 22
    ) async throws -> SFTPSession {
        if let jumpHost, !jumpHost.isEmpty {
            return try await connectThroughJump(
                host: host, port: port, jumpHost: jumpHost, jumpPort: jumpPort,
                username: username, auth: auth, validator: validator
            )
        }
        return try await connectDirect(
            host: host, port: port, username: username, auth: auth, validator: validator
        )
    }

    // MARK: - Connect paths

    private static func connectDirect(
        host: String,
        port: Int,
        username: String,
        auth: AuthInput,
        validator: HostKeyValidating
    ) async throws -> SFTPSession {
        let authMethod = try makeAuthMethod(username: username, auth: auth)

        // The validator fails the NIOSSH completion promise on rejection, but
        // NIOSSH may surface its own channel error from `connect`. Capture the
        // real reason here so we can rethrow it verbatim.
        let errorBox = NIOLockedValueBox<Error?>(nil)
        let delegate = PolicyHostKeyDelegate(
            host: host, port: port, validator: validator, errorBox: errorBox
        )

        let client: SSHClient
        do {
            client = try await SSHClient.connect(
                host: host,
                port: port,
                authenticationMethod: authMethod,
                hostKeyValidator: .custom(delegate),
                reconnect: .never
            )
        } catch {
            if let captured = errorBox.withLockedValue({ $0 }) {
                throw captured
            }
            throw mapConnectError(error)
        }

        do {
            let sftp = try await client.openSFTP()
            return SFTPSession(host: host, client: client, sftp: sftp)
        } catch {
            try? await client.close()
            throw SFTPError.io("failed to open SFTP subsystem: \(error)")
        }
    }

    private static func connectThroughJump(
        host: String,
        port: Int,
        jumpHost: String,
        jumpPort: Int,
        username: String,
        auth: AuthInput,
        validator: HostKeyValidating
    ) async throws -> SFTPSession {
        // --- Hop 1: the jump host. A failure here (connect throwing) is a
        // jump-stage failure; a host-key rejection surfaces verbatim. ---
        let jumpAuth = try makeAuthMethod(username: username, auth: auth)
        let jumpErrorBox = NIOLockedValueBox<Error?>(nil)
        let jumpDelegate = PolicyHostKeyDelegate(
            host: jumpHost, port: jumpPort, validator: validator, errorBox: jumpErrorBox
        )
        // SSHClientSettings has no reconnect field; the settings-based connect/jump path never
        // auto-reconnects (pool reconnect mode defaults to .never), matching connectDirect.
        let jumpSettings = SSHClientSettings(
            host: jumpHost,
            port: jumpPort,
            authenticationMethod: { jumpAuth },
            hostKeyValidator: .custom(jumpDelegate)
        )

        let jumpClient: SSHClient
        do {
            jumpClient = try await SSHClient.connect(to: jumpSettings)
        } catch {
            if let captured = jumpErrorBox.withLockedValue({ $0 }) {
                throw captured
            }
            throw mapJumpConnectError(error)
        }

        // --- Hop 2: the target, reached through the jump's direct-tcpip channel.
        // A failure here (jump(to:) throwing) is a target-stage failure; a
        // host-key rejection surfaces verbatim. ---
        let targetAuth = try makeAuthMethod(username: username, auth: auth)
        let targetErrorBox = NIOLockedValueBox<Error?>(nil)
        let targetDelegate = PolicyHostKeyDelegate(
            host: host, port: port, validator: validator, errorBox: targetErrorBox
        )
        let targetSettings = SSHClientSettings(
            host: host,
            port: port,
            authenticationMethod: { targetAuth },
            hostKeyValidator: .custom(targetDelegate)
        )

        let targetClient: SSHClient
        do {
            targetClient = try await jumpClient.jump(to: targetSettings)
        } catch {
            try? await jumpClient.close()
            if let captured = targetErrorBox.withLockedValue({ $0 }) {
                throw captured
            }
            throw mapConnectError(error)
        }

        do {
            let sftp = try await targetClient.openSFTP()
            return SFTPSession(host: host, client: targetClient, jumpClient: jumpClient, sftp: sftp)
        } catch {
            try? await targetClient.close()
            try? await jumpClient.close()
            throw SFTPError.io("failed to open SFTP subsystem: \(error)")
        }
    }

    public func list(_ path: String) async throws -> [RemoteEntry] {
        let names: [SFTPMessage.Name]
        do {
            names = try await sftp.listDirectory(atPath: path)
        } catch {
            throw SFTPError.io("list failed: \(error)")
        }

        var entries: [RemoteEntry] = []
        for name in names {
            for component in name.components {
                let filename = component.filename
                if filename == "." || filename == ".." { continue }

                let attributes = component.attributes
                let isDirectory: Bool
                let isSymlink: Bool
                if let permissions = attributes.permissions {
                    isDirectory = (permissions & 0o170000) == 0o040000
                    isSymlink = (permissions & 0o170000) == 0o120000
                } else {
                    isDirectory = component.longname.hasPrefix("d")
                    isSymlink = component.longname.hasPrefix("l")
                }
                let entryPath = RemotePath.join(path, filename)
                var resolvedIsDirectory = isDirectory
                if isSymlink {
                    // SFTP stat follows the link; any failure (dangling link,
                    // permissions) means we cannot treat it as a directory.
                    if let target = try? await sftp.getAttributes(at: entryPath),
                       let targetPermissions = target.permissions {
                        resolvedIsDirectory = (targetPermissions & 0o170000) == 0o040000
                    } else {
                        resolvedIsDirectory = false
                    }
                }
                let size = Int64(attributes.size ?? 0)
                let modified = attributes.accessModificationTime?.modificationTime
                    ?? Date(timeIntervalSince1970: 0)

                entries.append(RemoteEntry(
                    name: filename,
                    path: entryPath,
                    isDirectory: isDirectory,
                    size: size,
                    modified: modified,
                    isSymlink: isSymlink,
                    resolvedIsDirectory: resolvedIsDirectory
                ))
            }
        }
        return entries
    }

    /// Resolves the user's home directory via SFTP `realpath(".")`.
    public func homeDirectory() async throws -> String {
        do {
            return try await sftp.getRealPath(atPath: ".")
        } catch {
            throw SFTPError.io("realpath failed: \(error)")
        }
    }

    // MARK: - File operations

    public func makeDirectory(_ path: String) async throws {
        do { try await sftp.createDirectory(atPath: path) } catch {
            throw SFTPError.io("mkdir failed: \(error)")
        }
    }

    public func rename(_ from: String, to: String) async throws {
        do { try await sftp.rename(at: from, to: to) } catch {
            throw SFTPError.io("rename failed: \(error)")
        }
    }

    /// Files are removed with `rm`; directories recursively (children first,
    /// then `rmdir`). Symlinks are removed as links, never followed.
    public func remove(_ path: String, isDirectory: Bool) async throws {
        do {
            if isDirectory {
                try await removeTree(path)
            } else {
                try await sftp.remove(at: path)
            }
        } catch let error as SFTPError {
            throw error
        } catch {
            throw SFTPError.io("remove failed: \(error)")
        }
    }

    /// Non-recursive `rmdir`: fails if the directory is not empty, so a failure
    /// preserves the remaining contents rather than destroying them.
    public func removeEmptyDirectory(_ path: String) async throws {
        do {
            try await sftp.rmdir(at: path)
        } catch let error as SFTPError {
            throw error
        } catch {
            throw SFTPError.io("rmdir failed: \(error)")
        }
    }

    private func removeTree(_ path: String) async throws {
        for entry in try await list(path) {
            if entry.isDirectory {
                try await removeTree(entry.path)
            } else {
                try await sftp.remove(at: entry.path)
            }
        }
        try await sftp.rmdir(at: path)
    }

    public func fileSize(_ path: String) async throws -> Int64 {
        do {
            let attributes = try await sftp.getAttributes(at: path)
            return Int64(clamping: attributes.size ?? 0)
        } catch {
            throw SFTPError.io("stat failed: \(error)")
        }
    }

    public func openRead(_ path: String) async throws -> FileReadHandle {
        do {
            return SFTPFileHandle(try await sftp.openFile(filePath: path, flags: .read))
        } catch {
            throw SFTPError.io("open for read failed: \(error)")
        }
    }

    public func openWrite(_ path: String) async throws -> FileWriteHandle {
        do {
            return SFTPFileHandle(
                try await sftp.openFile(filePath: path, flags: [.write, .create, .truncate])
            )
        } catch {
            throw SFTPError.io("open for write failed: \(error)")
        }
    }

    // MARK: - Streaming transfer helpers (built on chunked I/O)

    /// One SFTP data packet. Larger chunks (256 KiB) stalled uploads past ~500 KB
    /// against the loopback server (pipelined sub-writes), so stay at 32 KiB.
    private static let chunkSize = 32 * 1024

    /// Streams a remote file to `localURL` chunk by chunk (never whole-file in memory).
    public func download(_ remotePath: String, to localURL: URL) async throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: localURL.path, contents: nil) else {
            throw SFTPError.io("cannot create local file at \(localURL.path)")
        }
        do {
            let out = try FileHandle(forWritingTo: localURL)
            defer { try? out.close() }
            let source = try await openRead(remotePath)
            do {
                var offset: UInt64 = 0
                while true {
                    let chunk = try await source.read(offset: offset, length: Self.chunkSize)
                    if chunk.isEmpty { break }
                    try out.write(contentsOf: chunk)
                    offset += UInt64(chunk.count)
                }
                try await source.close()
            } catch {
                try? await source.close()
                throw error
            }
        } catch {
            try? fm.removeItem(at: localURL)
            if let error = error as? SFTPError { throw error }
            throw SFTPError.io("download failed: \(error)")
        }
    }

    /// Read size for an open-to-view download. Larger than the 32 KiB upload
    /// packet (uploads stall above it on loopback) so a big file needs far fewer
    /// round trips; downloads have no such ceiling.
    private static let openChunkSize = 256 * 1024

    /// Downloads a remote file on its OWN SFTP channel, opened just for this
    /// transfer and closed after. A large open therefore never blocks browsing
    /// or other opens, which run on the main channel — and two opens run on two
    /// channels, so one does not wait behind the other. Cooperatively cancellable
    /// (Task cancellation removes the partial file); `onProgress` reports bytes
    /// written so far.
    public func downloadIsolated(
        _ remotePath: String, to localURL: URL,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws {
        let channel: SFTPClient
        do { channel = try await client.openSFTP() }
        catch { throw SFTPError.io("open channel failed: \(error)") }
        do {
            try await Self.streamToFile(
                channel: channel, remotePath: remotePath, localURL: localURL, onProgress: onProgress)
        } catch {
            try? await channel.close()
            throw error
        }
        try? await channel.close()
    }

    /// Streams a remote file over `channel` into `localURL`, chunk by chunk.
    /// Removes the partial file on any failure (including cancellation).
    private static func streamToFile(
        channel: SFTPClient, remotePath: String, localURL: URL,
        onProgress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: localURL.path, contents: nil) else {
            throw SFTPError.io("cannot create local file at \(localURL.path)")
        }
        do {
            let out = try FileHandle(forWritingTo: localURL)
            defer { try? out.close() }
            let source = SFTPFileHandle(try await channel.openFile(filePath: remotePath, flags: .read))
            do {
                var offset: UInt64 = 0
                while true {
                    try Task.checkCancellation()
                    let chunk = try await source.read(offset: offset, length: openChunkSize)
                    if chunk.isEmpty { break }
                    try out.write(contentsOf: chunk)
                    offset += UInt64(chunk.count)
                    onProgress?(Int64(offset))
                }
                try await source.close()
            } catch {
                try? await source.close()
                throw error
            }
        } catch {
            try? fm.removeItem(at: localURL)
            if error is CancellationError { throw error }
            if let error = error as? SFTPError { throw error }
            throw SFTPError.io("download failed: \(error)")
        }
    }

    /// Streams a local file to the remote path chunk by chunk.
    public func upload(_ localURL: URL, to remotePath: String) async throws {
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: localURL)
        } catch {
            throw SFTPError.io("cannot read local file: \(error)")
        }
        defer { try? input.close() }
        let sink = try await openWrite(remotePath)
        do {
            var offset: UInt64 = 0
            while let chunk = try input.read(upToCount: Self.chunkSize), !chunk.isEmpty {
                try await sink.write(chunk, at: offset)
                offset += UInt64(chunk.count)
            }
            try await sink.close()
        } catch {
            try? await sink.close()
            if let error = error as? SFTPError { throw error }
            throw SFTPError.io("upload failed: \(error)")
        }
    }

    public func disconnect() async {
        try? await sftp.close()
        try? await client.close()
        // The jump client carries the target session, so tear it down last.
        if let jumpClient { try? await jumpClient.close() }
    }

    // MARK: - Helpers

    private static func makeAuthMethod(
        username: String,
        auth: AuthInput
    ) throws -> SSHAuthenticationMethod {
        switch auth {
        case .password(let password):
            return .passwordBased(username: username, password: password)
        case .ed25519(let path):
            let pem: String
            do {
                pem = try String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)
            } catch {
                throw SFTPError.io("cannot read private key at \(path): \(error)")
            }
            let key: Curve25519.Signing.PrivateKey
            do {
                key = try Curve25519.Signing.PrivateKey(sshEd25519: pem)
            } catch {
                throw SFTPError.io("invalid ed25519 private key: \(error)")
            }
            return .ed25519(username: username, privateKey: key)
        }
    }

    private static func mapConnectError(_ error: Error) -> SFTPError {
        switch error {
        case let error as SSHClientError:
            switch error {
            case .allAuthenticationOptionsFailed,
                 .unsupportedPasswordAuthentication,
                 .unsupportedPrivateKeyAuthentication,
                 .unsupportedHostBasedAuthentication:
                return .authenticationFailed
            case .channelCreationFailed:
                return .connectionFailed
            }
        case is AuthenticationFailed:
            return .authenticationFailed
        default:
            let description = String(describing: error).lowercased()
            if description.contains("auth") { return .authenticationFailed }
            if description.contains("timeout") { return .timeout }
            return .connectionFailed
        }
    }

    /// Jump-stage analogue of `mapConnectError`: maps a failure reaching the jump
    /// host to its `.jump*` case, so callers can tell a jump-hop failure from a
    /// target-hop failure (which reuses `.authenticationFailed` / `.connectionFailed`).
    private static func mapJumpConnectError(_ error: Error) -> SFTPError {
        switch error {
        case let error as SSHClientError:
            switch error {
            case .allAuthenticationOptionsFailed,
                 .unsupportedPasswordAuthentication,
                 .unsupportedPrivateKeyAuthentication,
                 .unsupportedHostBasedAuthentication:
                return .jumpAuthenticationFailed
            case .channelCreationFailed:
                return .jumpConnectionFailed
            }
        case is AuthenticationFailed:
            return .jumpAuthenticationFailed
        default:
            let description = String(describing: error).lowercased()
            if description.contains("auth") { return .jumpAuthenticationFailed }
            return .jumpConnectionFailed
        }
    }
}

/// Bridges `HostKeyValidating` to NIOSSH's synchronous validation callback,
/// fulfilling the completion promise asynchronously once the (possibly
/// interactive) validator resolves.
private final class PolicyHostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let validator: HostKeyValidating
    private let errorBox: NIOLockedValueBox<Error?>

    init(
        host: String,
        port: Int,
        validator: HostKeyValidating,
        errorBox: NIOLockedValueBox<Error?>
    ) {
        self.host = host
        self.port = port
        self.validator = validator
        self.errorBox = errorBox
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        var buffer = ByteBufferAllocator().buffer(capacity: 256)
        hostKey.write(to: &buffer)
        let blob = Data(buffer.readableBytesView)
        let keyType = Self.keyType(fromBlob: blob)

        let host = self.host
        let port = self.port
        let validator = self.validator
        let errorBox = self.errorBox

        Task {
            do {
                try await validator.validate(host: host, port: port, keyType: keyType, blob: blob)
                validationCompletePromise.succeed(())
            } catch {
                errorBox.withLockedValue { $0 = error }
                validationCompletePromise.fail(error)
            }
        }
    }

    /// Extracts the leading SSH wire-format type string (e.g. `ssh-ed25519`)
    /// from a public key blob: a 4-byte big-endian length followed by that many
    /// bytes of ASCII.
    static func keyType(fromBlob blob: Data) -> String {
        let bytes = [UInt8](blob)
        guard bytes.count >= 4 else { return "" }
        let length = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
        guard length > 0, bytes.count >= 4 + length else { return "" }
        return String(decoding: bytes[4 ..< (4 + length)], as: UTF8.self)
    }
}

/// Wraps a Citadel `SFTPFile` held across chunks. `close()` is idempotent.
private final class SFTPFileHandle: FileReadHandle, FileWriteHandle, @unchecked Sendable {
    private let file: SFTPFile
    private let closed = NIOLockedValueBox(false)

    init(_ file: SFTPFile) { self.file = file }

    func read(offset: UInt64, length: Int) async throws -> Data {
        let buffer = try await file.read(from: offset, length: UInt32(clamping: length))
        return Data(buffer.readableBytesView)
    }

    func write(_ data: Data, at offset: UInt64) async throws {
        try await file.write(ByteBuffer(bytes: data), at: offset)
    }

    func close() async throws {
        let first = closed.withLockedValue { c -> Bool in
            if c { return false }
            c = true
            return true
        }
        if first { try await file.close() }
    }
}
