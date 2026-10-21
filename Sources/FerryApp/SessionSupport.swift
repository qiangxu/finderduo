import FerryKit
import Foundation

/// Shared connection types that outlive the single-session `SessionViewModel`.

public enum SessionState: Equatable {
    case disconnected
    case connecting
    case connected
    case failed(String)
}

public typealias Connector = @Sendable (
    _ host: String, _ port: Int, _ username: String,
    _ auth: AuthInput, _ validator: HostKeyValidating,
    _ jumpHost: String?, _ jumpPort: Int
) async throws -> SFTPSession

public let defaultConnector: Connector = { host, port, user, auth, validator, jumpHost, jumpPort in
    try await SFTPSession.connect(
        host: host, port: port, username: user, auth: auth, validator: validator,
        jumpHost: jumpHost, jumpPort: jumpPort
    )
}

/// Human-readable text for connection and SFTP errors.
func describe(_ error: Error) -> String {
    switch error as? SFTPError {
    case .connectionFailed: return "Connection failed."
    case .authenticationFailed: return "Authentication failed."
    case .jumpConnectionFailed: return "Connection to the jump host failed."
    case .jumpAuthenticationFailed: return "Authentication to the jump host failed."
    case .hostKeyChanged(let fp): return "Host key changed (\(fp)). Possible man-in-the-middle."
    case .hostKeyRejected: return "Host key rejected."
    case .timeout: return "Connection timed out."
    case .io(let message): return message
    case nil: return String(describing: error)
    }
}
