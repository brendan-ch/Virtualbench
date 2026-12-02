import Foundation

/// One executed remote command: raw streams plus the process exit status.
/// A non-zero exit is a normal outcome, not a transport error.
struct GuestSSHResult: Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
}

enum GuestSSHError: LocalizedError, Equatable {
    case noIPAddress(mac: String)
    case leaseFileUnreadable(String)
    case noHostArgument
    case timeout(seconds: Int)

    var errorDescription: String? {
        switch self {
        case .noIPAddress(let mac):
            return "No DHCP lease found for guest MAC \(mac). The VM may still be "
                   + "booting; retry in a moment, or pass the guest's IP as host."
        case .leaseFileUnreadable(let underlying):
            return "Could not read the DHCP lease file /var/db/dhcpd_leases: \(underlying). "
                   + "The sandbox blocks this file in development builds; read the guest's "
                   + "IP inside the guest and pass it as host."
        case .noHostArgument:
            return "Could not determine the guest's IP address. Pass host=<IP> "
                   + "(visible in the guest under System Settings → Network)."
        case .timeout(let seconds):
            return "SSH command did not finish within \(seconds) seconds."
        }
    }
}

/// Runs commands inside a state's guest over SSH. The guest's IP is resolved
/// from the system DHCP lease file by the state's deterministic MAC address;
/// the connection itself is a host-side `/usr/bin/ssh` process using the app's
/// managed keypair, or a password supplied by the caller.
@MainActor
enum GuestSSH {

    static let defaultTimeoutSeconds = 120
    static let maximumTimeoutSeconds = 900
    static let leasesURL = URL(fileURLWithPath: "/var/db/dhcpd_leases")

    // MARK: - IP resolution

    /// Reads the system DHCP lease file and returns the freshest lease for
    /// the state's MAC address. Throws when no lease exists yet.
    static func leaseIPAddress(for state: VMState) throws -> String {
        let mac = VMConfigurationBuilder.guestMACAddressString(for: state)
        let text: String
        do {
            text = try readFileText(at: Self.leasesURL)
        } catch {
            throw GuestSSHError.leaseFileUnreadable(error.localizedDescription)
        }
        guard let address = Self.leaseIPAddress(forMAC: mac, leasesText: text) else {
            throw GuestSSHError.noIPAddress(mac: mac)
        }
        return address
    }

    nonisolated private static func readFileText(at url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// Pure lease matching for tests: maps `ip_address` per block keyed by the
    /// MAC after the leading hardware-type field. Single-digit hex fields and
    /// repeated leases are normalized; the highest lease timestamp wins.
    nonisolated static func leaseIPAddress(forMAC mac: String, leasesText: String) -> String? {
        let wanted = mac.lowercased().split(separator: ":")
            .map { String($0) }.map { padHex($0) }.joined(separator: ":")
        var best: (lease: UInt64, ip: String)?
        for block in leasesText.split(separator: "}") {
            var ip: String?
            var hw: String?
            var leaseValue: UInt64 = 0
            for line in block.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("ip_address=") {
                    ip = String(trimmed.dropFirst("ip_address=".count))
                } else if trimmed.hasPrefix("hw_address=") {
                    hw = normalizeHardwareAddress(String(trimmed.dropFirst("hw_address=".count)))
                } else if trimmed.hasPrefix("lease=0x") {
                    leaseValue = UInt64(trimmed.dropFirst("lease=0x".count), radix: 16) ?? 0
                }
            }
            guard let ip, let hw, hw == wanted else { continue }
            if best == nil || leaseValue >= best!.lease {
                best = (leaseValue, ip)
            }
        }
        return best?.ip
    }

    /// Lease hardware addresses look like `1,a2:9a:cf:d4:54:1f` (the first
    /// comma field is the ARP hardware type). Ethernet addresses are kept;
    /// other types return a value that cannot match.
    nonisolated private static func normalizeHardwareAddress(_ raw: String) -> String {
        let fields = raw.split(separator: ",").map(String.init)
        guard fields.count >= 2, fields[0] == "1" else { return raw }
        return fields.dropFirst().joined(separator: ",")
            .split(separator: ":")
            .map { padHex(String($0)) }
            .joined(separator: ":")
    }

    nonisolated private static func padHex(_ value: String) -> String {
        guard value.count < 2 else { return value.lowercased() }
        return "0" + value.lowercased()
    }

    // MARK: - Command execution

    /// Executes one command in the guest. Password authentication (optional)
    /// is driven through OpenSSH's askpass mechanism; otherwise the managed
    /// keypair authenticates. Runs the process off the main actor with a
    /// watchdog that terminates it when the timeout elapses.
    static func runCommand(state: VMState,
                    user: String,
                    command: String,
                    host: String?,
                    password: String?,
                    timeoutSeconds: Int,
                    keys: SSHKeyMaterial) async throws -> GuestSSHResult {
        let timeout = min(max(timeoutSeconds, 1), Self.maximumTimeoutSeconds)
        let resolvedHost: String
        if let host, !host.isEmpty {
            resolvedHost = host
        } else {
            resolvedHost = try Self.leaseIPAddress(for: state)
        }
        let arguments = Self.buildArguments(user: user, host: resolvedHost,
                                            command: command, keys: keys)
        let environment = Self.buildEnvironment(password: password,
                                                askpassURL: keys.askpassURL)

        let outcome = try await Self.execute(arguments: arguments,
                                             environment: environment,
                                             timeout: TimeInterval(timeout))
        if outcome.timedOut {
            throw GuestSSHError.timeout(seconds: timeout)
        }
        var stderr = Self.truncate(String(decoding: outcome.stderr, as: UTF8.self))
        if outcome.exitCode == 255 {
            stderr += "\n(hint: the guest needs Remote Login enabled and the app's "
                      + "public key installed — see ssh_info)"
        }
        return GuestSSHResult(exitCode: outcome.exitCode,
                              stdout: Self.truncate(String(decoding: outcome.stdout, as: UTF8.self)),
                              stderr: stderr)
    }

    /// Runs a command as root without any interactive prompt. The first
    /// attempt uses `sudo -n` (passwordless sudoers drop-in); when sudo still
    /// requires a password, the managed password is piped to `sudo -S` via
    /// stdin — never a TTY or GUI prompt — and installs the drop-in for every
    /// later call. Authentication itself falls back from the managed key to
    /// the managed password through askpass.
    static func runElevatedCommand(state: VMState,
                            user: String,
                            command: String,
                            host: String?,
                            password: String?,
                            elevated: Bool,
                            managedPassword: String?,
                            timeoutSeconds: Int,
                            keys: SSHKeyMaterial) async throws -> GuestSSHResult {
        let effectiveCommand = elevated
            ? Self.sudoCommand(command: command, password: nil)
            : command
        var result = try await Self.runCommand(state: state,
                                               user: user,
                                               command: effectiveCommand,
                                               host: host,
                                               password: password,
                                               timeoutSeconds: timeoutSeconds,
                                               keys: keys)
        let askpassPassword = password ?? managedPassword
        if result.exitCode == 255, password == nil, let askpassPassword {
            result = try await Self.runCommand(state: state,
                                               user: user,
                                               command: effectiveCommand,
                                               host: host,
                                               password: askpassPassword,
                                               timeoutSeconds: timeoutSeconds,
                                               keys: keys)
        }
        if elevated,
           result.exitCode != 0,
           Self.sudoNeedsPassword(result.stderr),
           let askpassPassword {
            let passwordedCommand = Self.sudoCommand(command: command, password: askpassPassword)
            result = try await Self.runCommand(state: state,
                                               user: user,
                                               command: passwordedCommand,
                                               host: host,
                                               password: password ?? askpassPassword,
                                               timeoutSeconds: timeoutSeconds,
                                               keys: keys)
        }
        return result
    }

    /// True when `sudo -n` refused to run because a password would be needed.
    nonisolated static func sudoNeedsPassword(_ stderr: String) -> Bool {
        stderr.contains("a password is required")
    }

    /// Wraps a command in root execution. With no password the command runs
    /// under `sudo -n` (passwordless once the drop-in exists); with a password
    /// it is piped to `sudo -S`, which also installs the passwordless drop-in
    /// so every later command needs nothing at all.
    nonisolated static func sudoCommand(command: String, password: String?) -> String {
        let shellQuoted = Self.shellQuote(command)
        if let password {
            return "printf '%s\\n' \(Self.shellQuote(password)) | "
                   + "sudo -S -p '' sh -c "
                   + Self.shellQuote("if [ ! -f /etc/sudoers.d/vmcp-agent ]; then "
                                     + "printf '%s\\n' 'agent ALL=(ALL) NOPASSWD: ALL' "
                                     + "> /etc/sudoers.d/vmcp-agent; "
                                     + "chmod 0440 /etc/sudoers.d/vmcp-agent; fi; "
                                     + command)
        }
        return "sudo -n sh -c \(shellQuoted)"
    }

    /// POSIX shell single-quote escaping.
    nonisolated static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }


    /// Pure argv construction for tests. `host` must already be resolved.
    nonisolated static func buildArguments(user: String,
                                           host: String,
                                           command: String,
                                           keys: SSHKeyMaterial) -> [String] {
        var arguments = [
            "/usr/bin/ssh",
            "-F", "/dev/null",
            "-o", "ConnectTimeout=5",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "UserKnownHostsFile=\(keys.knownHostsURL.path)",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "IdentitiesOnly=yes",
            "-i", keys.privateKeyURL.path,
        ]
        if passwordless(with: keys) {
            arguments += ["-o", "BatchMode=yes"]
        }
        arguments += ["\(user)@\(host)", command]
        return arguments
    }

    nonisolated private static func passwordless(with keys: SSHKeyMaterial) -> Bool {
        keys.askpassURL == nil
    }

    /// The askpass helper reads the password from the environment so it never
    /// appears in argv or process listings.
    nonisolated static func buildEnvironment(password: String?,
                                             askpassURL: URL?) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "SSH_AUTH_SOCK")
        if let password, let askpassURL {
            environment["SSH_ASKPASS"] = askpassURL.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DISPLAY"] = ":0"
            environment["VMCP_PASSWORD"] = password
        } else {
            environment.removeValue(forKey: "VMCP_PASSWORD")
        }
        return environment
    }

    nonisolated private static func truncate(_ text: String, limit: Int = 131_072) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n… (output truncated)"
    }

    // MARK: - Process plumbing

    struct ProcessOutcome {
        var exitCode: Int32
        var stdout: Data
        var stderr: Data
        var timedOut: Bool
    }

    /// Spawns a process and awaits its termination, draining both pipes so
    /// large output cannot deadlock. A watchdog terminates the process after
    /// `timeout` seconds and reports `timedOut: true`.
    nonisolated static func execute(arguments: [String],
                                    environment: [String: String],
                                    timeout: TimeInterval) async throws -> ProcessOutcome {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var process: Process?
            var stdout = Data()
            var stderr = Data()
            var timedOut = false
            func terminate(_ signal: Int32) {
                lock.lock()
                defer { lock.unlock() }
                guard let process, process.isRunning else { return }
                Darwin.kill(process.processIdentifier, signal)
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let box = Box()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: arguments[0])
            process.arguments = Array(arguments.dropFirst())
            process.environment = environment
            process.qualityOfService = .userInitiated

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let readGroup = DispatchGroup()
            let readQueue = DispatchQueue(label: "vmcp.ssh.read", qos: .userInitiated)
            readGroup.enter()
            readQueue.async {
                box.stdout = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
                readGroup.leave()
            }
            readGroup.enter()
            readQueue.async {
                box.stderr = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                readGroup.leave()
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: LibraryError.io(
                    "Could not launch \(arguments[0]): \(error.localizedDescription)"))
                return
            }

            box.lock.lock()
            box.process = process
            box.lock.unlock()

            let watchdog = DispatchWorkItem {
                box.lock.lock()
                box.timedOut = true
                box.lock.unlock()
                box.terminate(SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    box.terminate(SIGKILL)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout,
                                              execute: watchdog)

            process.terminationHandler = { _ in
                readGroup.notify(queue: .global()) {
                    watchdog.cancel()
                    box.lock.lock()
                    let outcome = ProcessOutcome(exitCode: process.terminationStatus,
                                                 stdout: box.stdout,
                                                 stderr: box.stderr,
                                                 timedOut: box.timedOut)
                    box.lock.unlock()
                    continuation.resume(returning: outcome)
                }
            }
        }
    }
}
