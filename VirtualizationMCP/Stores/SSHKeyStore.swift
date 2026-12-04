import Foundation

/// The on-disk material a guest SSH connection needs: the managed private
/// key, the known-hosts file, and (for password authentication) the askpass
/// helper that reads the password from the environment.
struct SSHKeyMaterial {
    var privateKeyURL: URL
    var publicKeyURL: URL
    var knownHostsURL: URL
    /// Non-nil when the caller supplied a password.
    var askpassURL: URL?
}

/// Manages the app's ed25519 keypair under `<base>/SSH`. The key is created
/// once with `ssh-keygen` and its public half is mirrored into the Exchange
/// share (`Exchange/SSH/id_ed25519.pub`) so guests can install it from
/// `/Volumes/vmex/Exchange/SSH/id_ed25519.pub` during bootstrap.
@MainActor
final class SSHKeyStore {
    static let keyName = "id_ed25519"

    private let sshDirectory: URL
    private let exchangeSSHDirectory: URL
    private var cachedKeyPair: KeyPair?

    init(baseDirectory: URL, exchangeDirectory: URL? = nil) {
        sshDirectory = baseDirectory.appendingPathComponent("SSH", isDirectory: true)
        if let exchangeDirectory {
            exchangeSSHDirectory = exchangeDirectory.appendingPathComponent("SSH", isDirectory: true)
        } else {
            exchangeSSHDirectory = baseDirectory
                .appendingPathComponent("Exchange", isDirectory: true)
                .appendingPathComponent("SSH", isDirectory: true)
        }
    }

    /// Loads (or creates) the keypair and returns the connection material.
    /// `password` selects whether an askpass helper is used: the compiled
    /// helper embedded in the app bundle when present (the App Sandbox
    /// forbids exec of app-written scripts), otherwise a generated script
    /// for unsandboxed contexts.
    func ensureKeyMaterial(password: String?) throws -> SSHKeyMaterial {
        let base = try ensureKeyPair()
        var material = SSHKeyMaterial(privateKeyURL: base.privateKeyURL,
                                      publicKeyURL: base.publicKeyURL,
                                      knownHostsURL: knownHostsURL(),
                                      askpassURL: nil)
        if password != nil {
            material.askpassURL = try Self.bundledAskpassURL() ?? writeAskpassScript()
        }
        return material
    }

    /// The program OpenSSH execs as `SSH_ASKPASS` must be a real executable
    /// the App Sandbox permits: the compiled helper in the app bundle's
    /// MacOS directory, never a script written into the container.
    nonisolated static func bundledAskpassURL(executableURL: URL? = Bundle.main.executableURL) -> URL? {
        guard let executableURL else { return nil }
        let url = executableURL.deletingLastPathComponent()
            .appendingPathComponent("VMCPAskpass")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The public key body, creating the keypair on first use.
    func publicKeyBody() throws -> String {
        try ensureKeyPair().publicKeyBody
    }

    struct KeyPair {
        var privateKeyURL: URL
        var publicKeyURL: URL
        var publicKeyBody: String
    }

    private func ensureKeyPair() throws -> KeyPair {
        if let cachedKeyPair,
           FileManager.default.fileExists(atPath: cachedKeyPair.privateKeyURL.path) {
            return cachedKeyPair
        }
        try FileManager.default.createDirectory(at: sshDirectory,
                                                withIntermediateDirectories: true)
        let privateKeyURL = sshDirectory.appendingPathComponent(Self.keyName)
        let publicKeyURL = sshDirectory.appendingPathComponent(Self.keyName + ".pub")

        if !FileManager.default.fileExists(atPath: privateKeyURL.path) {
            try Self.generateKeyPair(privateKeyURL: privateKeyURL)
        }

        let publicKeyBody = (try? String(contentsOf: publicKeyURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !publicKeyBody.isEmpty else {
            throw LibraryError.io("The managed SSH public key at "
                                  + "\(publicKeyURL.path) could not be read.")
        }

        let pair = KeyPair(privateKeyURL: privateKeyURL,
                           publicKeyURL: publicKeyURL,
                           publicKeyBody: publicKeyBody)
        cachedKeyPair = pair
        publishPublicKey(body: publicKeyBody)
        return pair
    }

    nonisolated private static func generateKeyPair(privateKeyURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-t", "ed25519", "-N", "",
                             "-C", "VirtualizationMCP",
                             "-f", privateKeyURL.path,
                             "-q"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw LibraryError.io("Could not run ssh-keygen: \(error.localizedDescription)")
        }
        guard process.terminationStatus == 0 else {
            throw LibraryError.io("ssh-keygen failed with exit code "
                                  + "\(process.terminationStatus).")
        }
    }

    /// Mirrors the public key into the Exchange share. Failures are logged,
    /// never thrown: the mirror is a convenience, not a requirement.
    private func publishPublicKey(body: String) {
        do {
            try FileManager.default.createDirectory(at: exchangeSSHDirectory,
                                                    withIntermediateDirectories: true)
            try body.data(using: .utf8)?.write(
                to: exchangeSSHDirectory.appendingPathComponent(Self.keyName + ".pub"),
                options: .atomic)
        } catch {
            EventLogService.shared.log("SSH",
                                "Could not mirror the SSH public key into the "
                                    + "Exchange share: \(error.localizedDescription)",
                                level: .warning)
        }
    }

    private func knownHostsURL() -> URL {
        let url = sshDirectory.appendingPathComponent("known_hosts")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        return url
    }

    /// Writes the askpass helper that echoes the password from
    /// `VMCP_PASSWORD`. The script itself carries no password; the caller
    /// exports it through the process environment.
    private func writeAskpassScript() throws -> URL {
        try FileManager.default.createDirectory(at: sshDirectory,
                                                withIntermediateDirectories: true)
        let url = sshDirectory.appendingPathComponent("askpass.sh")
        let script = "#!/bin/sh\nprintf '%s\\n' \"$VMCP_PASSWORD\"\n"
        try script.data(using: .utf8)?.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
