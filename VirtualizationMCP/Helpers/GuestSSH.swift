import Foundation
import Network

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
    case guestNotLocated(reachable: [String])
    case timeout(seconds: Int)

    var errorDescription: String? {
        switch self {
        case .noIPAddress(let mac):
            return "No DHCP lease found for guest MAC \(mac). The VM may still be "
                   + "booting; retry in a moment, or pass the guest's IP as host."
        case .leaseFileUnreadable(let underlying):
            return "Could not read the DHCP lease file /var/db/dhcpd_leases: \(underlying). "
                   + "Falling back to probing the local NAT subnet for the guest."
        case .noHostArgument:
            return "Could not determine the guest's IP address. Pass host=<IP> "
                   + "(visible in the guest under System Settings → Network)."
        case .guestNotLocated(let reachable):
            return "Could not identify the guest on the NAT subnet "
                   + (reachable.isEmpty ? "(no SSH listener found). "
                                         : "(reachable: \(reachable.joined(separator: ", ")); "
                                           + "none matched the managed known-hosts key). ")
                   + "Pass host=<IP> (visible in the guest under System Settings → Network)."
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
    static func leaseIPAddress(for state: VMStateEntity) throws -> String {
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

    // MARK: - NAT subnet probe

    /// The VZ NAT subnet is fixed by macOS's Internet-sharing configuration.
    nonisolated static let natSubnetPrefix = "192.168.64."
    nonisolated static let probeConnectTimeout: TimeInterval = 0.4
    nonisolated static let probeBatchSize = 64

    /// Pure candidate list: `prefix.2` through `prefix.254` (the DHCP range
    /// starts above the host's own address on `.1`), sorted by last octet.
    nonisolated static func natSubnetAddresses(prefix: String = natSubnetPrefix) -> [String] {
        (2...254).map { prefix + String($0) }
    }

    /// Resolves the guest's address without the lease file: probe the NAT
    /// subnet for SSH listeners, then attribute a candidate by matching its
    /// host key against the managed known-hosts entries. A lone reachable
    /// candidate is returned even when attribution fails (single-VM case).
    static func probeGuestAddress(keys: SSHKeyMaterial) async throws -> String {
        let reachable = await reachableSSHHosts(in: natSubnetAddresses(),
                                                timeout: probeConnectTimeout)
        guard !reachable.isEmpty else {
            throw GuestSSHError.guestNotLocated(reachable: [])
        }
        guard reachable.count > 1 else { return reachable[0] }

        let knownText = (try? String(contentsOf: keys.knownHostsURL, encoding: .utf8)) ?? ""
        let knownBlobs = knownHostsKeyBlobs(in: knownText)
        var attributed: [String] = []
        for host in reachable {
            let scanned = await scannedHostKeyBlobs(host: host)
            if !scanned.isDisjoint(with: knownBlobs) {
                attributed.append(host)
            }
        }
        guard attributed.count == 1 else {
            throw GuestSSHError.guestNotLocated(reachable: reachable)
        }
        return attributed[0]
    }

    /// Addresses with an open SSH port, found in concurrent batches.
    nonisolated static func reachableSSHHosts(in addresses: [String],
                                              timeout: TimeInterval) async -> [String] {
        var found: [(address: String, octet: Int)] = []
        for batch in addresses.chunked(into: probeBatchSize) {
            let hits: [(address: String, octet: Int)] = await withTaskGroup(
                of: (address: String, octet: Int)?.self) { group in
                for address in batch {
                    group.addTask {
                        guard let octet = lastOctet(address) else { return nil }
                        let open = await portOpens(host: address, port: 22, timeout: timeout)
                        return open ? (address, octet) : nil
                    }
                }
                var hits: [(address: String, octet: Int)] = []
                for await value in group {
                    if let value { hits.append(value) }
                }
                return hits
            }
            found.append(contentsOf: hits)
        }
        return found.sorted { $0.octet < $1.octet }.map { $0.address }
    }

    /// True when a TCP connection to `host:port` reaches the ready state
    /// within `timeout`.
    nonisolated private static func portOpens(host: String, port: UInt16,
                                              timeout: TimeInterval) async -> Bool {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func fire(_ body: () -> Void) {
                lock.lock()
                defer { lock.unlock() }
                guard !fired else { return }
                fired = true
                body()
            }
        }
        let once = Once()
        return await withCheckedContinuation { continuation in
            let endpoint = NWEndpoint.Host(host)
            let connection = NWConnection(host: endpoint,
                                          port: NWEndpoint.Port(rawValue: port)!,
                                          using: .tcp)
            let timer = DispatchWorkItem {
                once.fire {
                    connection.cancel()
                    continuation.resume(returning: false)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.fire {
                        timer.cancel()
                        connection.cancel()
                        continuation.resume(returning: true)
                    }
                case .failed, .waiting, .cancelled:
                    once.fire {
                        timer.cancel()
                        continuation.resume(returning: false)
                    }
                default:
                    break
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            connection.start(queue: .global(qos: .userInitiated))
        }
    }

    /// Host keys of `host` via `ssh-keyscan`, as raw base64 blobs.
    nonisolated static func scannedHostKeyBlobs(host: String) async -> Set<String> {
        let outcome = try? await execute(
            arguments: ["/usr/bin/ssh-keyscan", "-T", "2", "-t", "ed25519", host],
            environment: ProcessInfo.processInfo.environment,
            timeout: 5)
        guard let outcome, outcome.exitCode == 0 || !outcome.stdout.isEmpty else {
            return []
        }
        return hostKeyBlobs(in: String(decoding: outcome.stdout, as: UTF8.self))
    }

    /// Base64 key blobs from ssh output lines like `host ssh-ed25519 AAAA…`.
    nonisolated static func hostKeyBlobs(in text: String) -> Set<String> {
        var blobs: Set<String> = []
        for line in text.split(separator: "\n") {
            let tokens = line.split(separator: " ").map(String.init)
            guard tokens.count >= 3,
                  tokens[1].hasPrefix("ssh-") || tokens[1].hasPrefix("ecdsa-")
                       || tokens[1].hasPrefix("sk-"),
                  !tokens[2].hasPrefix("#") else { continue }
            blobs.insert(tokens[2])
        }
        return blobs
    }

    /// Known-hosts entries share the `host keytype blob` layout; hashed host
    /// names and option prefixes are handled by the same field scan.
    nonisolated static func knownHostsKeyBlobs(in text: String) -> Set<String> {
        var blobs: Set<String> = []
        for line in text.split(separator: "\n") {
            let tokens = line.split(separator: " ").map(String.init)
            guard tokens.count >= 3, !tokens[0].hasPrefix("#") else { continue }
            let typeIndex = tokens.firstIndex(where: { $0.hasPrefix("ssh-")
                                                     || $0.hasPrefix("ecdsa-")
                                                     || $0.hasPrefix("sk-") })
            guard let typeIndex, typeIndex + 1 < tokens.count else { continue }
            blobs.insert(tokens[typeIndex + 1])
        }
        return blobs
    }

    nonisolated private static func lastOctet(_ address: String) -> Int? {
        guard let octet = address.split(separator: ".").last,
              let value = Int(octet) else { return nil }
        return value
    }

    /// Resolves the guest's address: the DHCP lease file when it is readable,
    /// otherwise a probe of the NAT subnet keyed by the managed known-hosts.
    static func resolveGuestAddress(for state: VMStateEntity, keys: SSHKeyMaterial) async throws -> String {
        if let address = try? leaseIPAddress(for: state) {
            return address
        }
        return try await probeGuestAddress(keys: keys)
    }

    // MARK: - Command execution

    /// Executes one command in the guest. With the managed key available for
    /// passwordless auth, ssh runs directly (BatchMode). Otherwise the
    /// password is answered through an `/usr/bin/expect` driver: the App
    /// Sandbox cannot exec the askpass helper script, but system binaries are
    /// executable and the generated scripts are only read. The password is
    /// read from `VMCP_PASSWORD` so it never appears in argv.
    static func runCommand(state: VMStateEntity,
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
            resolvedHost = try await Self.resolveGuestAddress(for: state, keys: keys)
        }
        let arguments = Self.buildArguments(user: user, host: resolvedHost,
                                            command: command, keys: keys)
        let environment = Self.buildEnvironment(password: password)

        let outcome: ProcessOutcome
        if Self.passwordless(with: keys) {
            outcome = try await Self.execute(arguments: arguments,
                                             environment: environment,
                                             timeout: TimeInterval(timeout))
        } else {
            outcome = try await Self.executeWithPassword(arguments: arguments,
                                                         environment: environment,
                                                         timeout: TimeInterval(timeout))
        }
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
    /// the managed password through the expect driver.
    static func runElevatedCommand(state: VMStateEntity,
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

    /// The password travels in the environment only. Askpass variables are
    /// always stripped: passwordless runs never prompt (BatchMode), and
    /// password runs answer the pty prompt through the expect driver, which
    /// requires ssh not to force the (sandbox-blocked) askpass helper.
    nonisolated static func buildEnvironment(password: String?,
                                             inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = inherited
        environment.removeValue(forKey: "SSH_AUTH_SOCK")
        environment.removeValue(forKey: "SSH_ASKPASS")
        environment.removeValue(forKey: "SSH_ASKPASS_REQUIRE")
        if let password {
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

    // MARK: - Password authentication via expect

    /// The command script `expect` spawns through /bin/sh: one ssh
    /// invocation with POSIX-quoted arguments (read by sh, never exec'd).
    nonisolated static func passwordCommandScript(arguments: [String]) -> String {
        "exec " + arguments.map { Self.shellQuote($0) }.joined(separator: " ") + "\n"
    }

    /// The expect driver: spawns the command script through /bin/sh, answers
    /// password prompts from `VMCP_PASSWORD` (an empty line when unset), and
    /// exits with ssh's status.
    nonisolated static func passwordExpectScript(commandScriptPath: String) -> String {
        """
        set timeout -1
        log_user 1
        spawn /bin/sh \(Self.tclQuote(commandScriptPath))
        expect {
            -re {[Pp]assword:} {
                if {[info exists env(VMCP_PASSWORD)]} {
                    send -- "$env(VMCP_PASSWORD)\\r"
                } else {
                    send -- "\\r"
                }
                exp_continue
            }
            eof
        }
        catch wait result
        exit [lindex $result 3]
        """
    }

    /// Tcl brace quoting for paths: inside braces only backslash, `{` and `}`
    /// are special.
    nonisolated static func tclQuote(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "{", with: "\\{")
            .replacingOccurrences(of: "}", with: "\\}")
        return "{" + escaped + "}"
    }

    /// Writes the transient scripts under the process temporary directory and
    /// runs expect; both scripts are removed afterwards.
    nonisolated static func executeWithPassword(arguments: [String],
                                                environment: [String: String],
                                                timeout: TimeInterval) async throws -> ProcessOutcome {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vmcp-ssh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let commandScriptURL = directory.appendingPathComponent("ssh-command.sh")
        let expectScriptURL = directory.appendingPathComponent("ssh-driver.exp")
        defer { try? FileManager.default.removeItem(at: directory) }

        try Self.passwordCommandScript(arguments: arguments)
            .data(using: .utf8)?.write(to: commandScriptURL, options: .atomic)
        try Self.passwordExpectScript(commandScriptPath: commandScriptURL.path)
            .data(using: .utf8)?.write(to: expectScriptURL, options: .atomic)

        return try await Self.execute(
            arguments: ["/usr/bin/expect", "-f", expectScriptURL.path],
            environment: environment,
            timeout: timeout)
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

private extension Array {
    nonisolated func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size)
            .map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
