import CryptoKit
import Foundation

func sha256Hex(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// Token cache files are named by a 16-hex-character prefix of the SHA-256 of
/// the SSO start URL — the same derivation awsesh uses, so both tools
/// resolve the same file for the same session.
public func startUrlHash(_ startUrl: String) -> String {
    String(sha256Hex(startUrl).prefix(16))
}
