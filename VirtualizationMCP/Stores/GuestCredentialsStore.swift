import Foundation
import Security

/// The app-managed guest agent account. Every state installed from a macOS
/// image is provisioned with this account at first boot (Remote Login enabled,
/// automatic login), and `ssh_run` elevates with its password by default. One
/// credential per library: any agent with MCP access has elevated access to
/// every VM without per-VM setup.
@MainActor
final class GuestCredentialsStore {
    static let guestUsername = "agent"
    static let guestFullName = "Agent"

    private let passwordURL: URL
    private var cachedPassword: String?

    init(baseDirectory: URL) {
        passwordURL = baseDirectory
            .appendingPathComponent("Guest", isDirectory: true)
            .appendingPathComponent("password")
    }

    /// The managed guest password, generated once and persisted.
    func password() throws -> String {
        if let cachedPassword {
            return cachedPassword
        }
        if !FileManager.default.fileExists(atPath: passwordURL.path) {
            try FileManager.default.createDirectory(
                at: passwordURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Self.generatePassword().write(to: passwordURL,
                                              atomically: true,
                                              encoding: .utf8)
        }
        let password = try String(contentsOf: passwordURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        cachedPassword = password
        return password
    }

    /// A random alphanumeric password; safe to embed in shell single quotes
    /// (see `GuestSSH.wrapElevated`), so no punctuation.
    nonisolated private static func generatePassword() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var bytes = [UInt8](repeating: 0, count: 28)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }
}
