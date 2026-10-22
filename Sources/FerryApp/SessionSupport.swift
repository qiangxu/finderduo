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

/// Human-readable text for connection, SFTP and transfer errors.
func describe(_ error: Error) -> String {
    if let sftp = error as? SFTPError {
        switch sftp {
        case .connectionFailed: return "Connection failed."
        case .authenticationFailed: return "Authentication failed."
        case .jumpConnectionFailed: return "Connection to the jump host failed."
        case .jumpAuthenticationFailed: return "Authentication to the jump host failed."
        case .hostKeyChanged(let fp): return "Host key changed (\(fp)). Possible man-in-the-middle."
        case .hostKeyRejected: return "Host key rejected."
        case .timeout: return "Connection timed out."
        case .io(let message): return message
        }
    }
    if let transfer = error as? TransferError {
        switch transfer {
        case .notFound(let path): return "找不到：\(path)"
        case .directoryOverFileConflict(let path):
            return "目标位置已存在同名文件，无法把目录并进去：\(path)"
        case .maxDepthExceeded(let path): return "目录层级过深，已停止：\(path)"
        case .destinationInsideSource(let path): return "不能把目录拷贝或移动到它自己的子目录里：\(path)"
        }
    }
    if error is CancellationError { return "操作已取消。" }
    return (error as NSError).localizedDescription
}
