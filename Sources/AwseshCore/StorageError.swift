import Foundation

/// Failures while reading or changing the files shared with awsesh.
/// Messages never include file contents, which may hold secrets.
public enum AwseshStorageError: LocalizedError, Equatable {
    case io(path: String, code: Int32)
    case invalidJSON(path: String)
    /// A symlink, or another kind of file than expected, where awsesh keeps its state.
    case unsafePath(String)
    /// Another process has held a lock for longer than any normal write takes.
    case busy(path: String)
    case sessionNameMismatch(path: String)
    case tokenUrlMismatch(path: String)
    case accountCacheMissing
    case invalid(String)
    case conflict(String)
    case rollbackFailed(operation: String, failures: [String])

    public var errorDescription: String? {
        switch self {
        case .io(let path, let code): return "\(path): \(String(cString: strerror(code)))"
        case .invalidJSON(let path): return "Invalid storage JSON at \(path)"
        case .unsafePath(let path): return "Expected a regular file or directory at \(path)"
        case .busy(let path): return "Another awsesh process is holding \(path). Try again."
        case .sessionNameMismatch(let path):
            return "Session name does not match the storage record at \(path)"
        case .tokenUrlMismatch(let path):
            return "Token URL does not match the storage record at \(path)"
        case .accountCacheMissing: return "Account cache no longer exists. Refresh the accounts."
        case .invalid(let message), .conflict(let message): return message
        case .rollbackFailed(let operation, let failures):
            return "Could not restore files after a failed change (\(operation)): "
                + failures.joined(separator: "; ")
        }
    }
}
