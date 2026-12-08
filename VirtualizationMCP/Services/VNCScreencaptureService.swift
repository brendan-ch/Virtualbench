import AppKit
import Foundation
import ObjectiveC
import Security
import Virtualization

/// Captures a running guest's screen. The guest path speaks the guest's own
/// Screen Sharing on port 5900 using the account login Apple's own clients
/// use (security type 30, the Diffie-Hellman credentials exchange), with the
/// legacy VNC DES ladder as fallback for guests that still accept a VNC
/// password. The host path serves the same framebuffer Apple's private
/// in-framework VNC server (`_VZVNCServer`) reads, for guests whose own
/// Screen Sharing is unusable. Both are blocking; call off the main actor.
nonisolated enum VNCScreencaptureService {
    nonisolated enum CaptureError: LocalizedError, Equatable {
        case invalidHost
        case connectionFailed(String)
        case timeout
        case handshake(String)
        case noSupportedAuth
        case authenticationFailed
        case protocolError(String)
        case unsupportedPixelFormat
        case pngEncodingFailed
        case hostServerUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidHost:
                return "Could not parse the guest address."
            case .connectionFailed(let detail):
                return "The guest's Screen Sharing did not accept a connection on port "
                    + "\(VNCScreencaptureService.port) (\(detail)). The post-setup provisioning step enables "
                    + "it — see provisioning_status, and make sure the guest finished booting."
            case .timeout:
                return "The guest's Screen Sharing did not deliver a frame in time; retry."
            case .handshake(let detail):
                return "The guest's Screen Sharing speaks an unexpected RFB dialect: \(detail)."
            case .noSupportedAuth:
                return "The guest's Screen Sharing offered neither Apple account login "
                    + "nor legacy VNC authentication; the provisioning step enables "
                    + "them — see provisioning_status."
            case .authenticationFailed:
                return "The guest's Screen Sharing rejected the managed guest credentials "
                    + "(Apple login and legacy VNC password both refused); re-run the "
                    + "post-setup steps (see provisioning_status)."
            case .protocolError(let detail):
                return "Unexpected data from the guest's Screen Sharing: \(detail)."
            case .unsupportedPixelFormat:
                return "The guest's Screen Sharing sent a pixel format the capture cannot decode."
            case .pngEncodingFailed:
                return "The captured frame could not be encoded as PNG."
            case .hostServerUnavailable:
                return "Apple's private host-side VNC server is unavailable on this "
                    + "system; the capture cannot fall back to the host framebuffer."
            }
        }
    }

    static let port: UInt16 = 5900
    static let defaultTimeoutSeconds: Int = 20

    /// One-shot capture through the guest's own Screen Sharing: handshake,
    /// Apple DH login with the guest account and its full managed password,
    /// full raw framebuffer, PNG encode. When the guest refuses Apple login —
    /// or never offered it — the legacy VNC DES ladder takes over, one fresh
    /// connection per derivation, so older guests where the VNC password
    /// works are still served. Returns PNG bytes.
    nonisolated static func capturePNG(host: String,
                                       username: String,
                                       password: String,
                                       timeoutSeconds: Int = defaultTimeoutSeconds) throws -> Data {
        let clampedTimeout = min(max(timeoutSeconds, 1), 900)
        let negotiated = try openNegotiatedSocket(host: host, port: port,
                                                  timeoutSeconds: clampedTimeout)
        var fd: Int32 = -1
        if negotiated.offered.contains(30),
           try appleDHLogin(fd: negotiated.fd, username: username, password: password) {
            fd = negotiated.fd
        } else {
            close(negotiated.fd)
        }
        if fd < 0 {
            guard negotiated.offered.contains(2) else {
                throw CaptureError.noSupportedAuth
            }
            fd = try openLegacyVNCAuthenticated(host: host,
                                                 port: port,
                                                 password: String(password.prefix(8)),
                                                 timeoutSeconds: clampedTimeout)
        }
        defer { close(fd) }
        return try captureFramePNG(fd: fd)
    }

    /// One-shot capture from the host side, for guests whose own Screen
    /// Sharing is unusable: the caller has already started Apple's private
    /// in-framework VNC server (`_VZVNCServer`, the server tart's
    /// --vnc-experimental runs) against the running machine; this captures
    /// one frame from the host-side framebuffer over it. No guest service,
    /// account, or permission is involved. Blocking; call off the main actor.
    nonisolated static func capturePNG(via handle: HostServerHandle,
                                       timeoutSeconds: Int = defaultTimeoutSeconds) throws -> Data {
        let clampedTimeout = min(max(timeoutSeconds, 1), 900)
        let deadline = Date().addingTimeInterval(5)
        var serverPort = handle.port()
        while serverPort == 0 {
            if Date() > deadline {
                Self.note("host framebuffer server never reported a port")
                throw CaptureError.hostServerUnavailable
            }
            Thread.sleep(forTimeInterval: 0.05)
            serverPort = handle.port()
        }
        Self.note("host framebuffer server on port \(serverPort)")
        do {
            let fd = try openLegacyVNCAuthenticated(host: "127.0.0.1",
                                                   port: serverPort,
                                                   password: handle.password,
                                                   timeoutSeconds: clampedTimeout)
            defer { close(fd) }
            return try captureFramePNG(fd: fd)
        } catch {
            Self.note("host framebuffer capture failed: \(error.localizedDescription)")
            throw error
        }
    }

    /// Diagnostics from a background capture hop back to the event log.
    nonisolated static func note(_ message: String) {
        Task { @MainActor in
            EventLogService.shared.log("Screenshot", message, level: .warning)
        }
    }

    /// The authenticated remainder of either capture path: ClientInit,
    /// ServerInit, one full framebuffer request, raw decode, PNG encode.
    nonisolated private static func captureFramePNG(fd: Int32) throws -> Data {
        try sendAll(fd, RFBProtocol.clientInit())
        let serverInit = try readExactly(fd, count: 24)
        guard let server = RFBProtocol.parseServerInit(serverInit) else {
            throw CaptureError.protocolError("malformed ServerInit")
        }
        let nameLength = u32([UInt8](serverInit.subdata(in: 20..<24)))
        if nameLength > 0 {
            _ = try readExactly(fd, count: Int(nameLength))
        }

        try sendAll(fd, RFBProtocol.setEncodingsRaw())
        try sendAll(fd, RFBProtocol.framebufferUpdateRequest(width: server.width,
                                                              height: server.height))

        let rects = try readFramebufferUpdate(fd: fd, format: server.format)
        guard !rects.isEmpty else {
            throw CaptureError.protocolError("no framebuffer rectangles arrived")
        }
        guard let rgba = RFBProtocol.rgbaFramebuffer(width: server.width,
                                                      height: server.height,
                                                      rects: rects,
                                                      format: server.format) else {
            throw CaptureError.unsupportedPixelFormat
        }
        return try pngData(width: Int(server.width), height: Int(server.height), rgba: rgba)
    }

    // MARK: - Host-side private VNC server

    /// Starts Apple's private in-framework VNC server on the running machine.
    /// Main-actor like the rest of the machine's lifecycle handling. The
    /// class is not in the public headers, so it is reached through the
    /// runtime's own messaging entry point — Swift blocks `NSObject.alloc()`
    /// and `perform` only goes up to two arguments — and `nil` comes back
    /// when Apple removes the class.
    @MainActor
    static func startHostServer(machine: VZVirtualMachine, vncPassword: String) -> HostServerHandle? {
        guard let serverClass = NSClassFromString("_VZVNCServer"),
              let configurationClass = NSClassFromString("_VZVNCAuthenticationSecurityConfiguration"),
              let msgSend = dlsym(dlopen(nil, 0), "objc_msgSend") else {
            return nil
        }
        let sendAlloc = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector) -> AnyObject).self)
        let sendInitOne = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector, AnyObject) -> AnyObject).self)
        let sendInitThree = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject) -> AnyObject).self)
        let sendOneVoid = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector, AnyObject) -> Void).self)
        let sendVoid = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector) -> Void).self)

        guard let configurationResult = sendInitOne(
                  sendAlloc(configurationClass, NSSelectorFromString("alloc")),
                  NSSelectorFromString("initWithPassword:"),
                  vncPassword as NSString) as? NSObject,
              let serverResult = sendInitThree(
                  sendAlloc(serverClass, NSSelectorFromString("alloc")),
                  NSSelectorFromString("initWithPort:queue:securityConfiguration:"),
                  NSNumber(value: 0),
                  DispatchQueue.global(),
                  configurationResult) as? NSObject else {
            return nil
        }
        sendOneVoid(serverResult, NSSelectorFromString("setVirtualMachine:"), machine)
        if let devices = machine.perform(NSSelectorFromString("graphicsDevices"))?
            .takeUnretainedValue() as? [NSObject],
            let device = devices.first,
            let displays = device.perform(NSSelectorFromString("displays"))?
                .takeUnretainedValue() as? [NSObject],
            let display = displays.first {
            sendOneVoid(serverResult, NSSelectorFromString("setGraphicsDisplay:"), display)
        }
        sendVoid(serverResult, NSSelectorFromString("start"))
        return HostServerHandle(server: serverResult, password: vncPassword)
    }

    /// The running private VNC server behind a `Sendable` face: the socket
    /// work runs on a detached task while the server itself was created on
    /// the main actor.
    final class HostServerHandle: @unchecked Sendable {
        private let server: NSObject
        let password: String

        nonisolated init(server: NSObject, password: String) {
            self.server = server
            self.password = password
        }

        /// The assigned port, or 0 while the server has not reported one.
        nonisolated func port() -> UInt16 {
            guard let msgSend = dlsym(dlopen(nil, 0), "objc_msgSend") else { return 0 }
            let sendPort = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector) -> UInt16).self)
            return sendPort(server, NSSelectorFromString("port"))
        }

        nonisolated func stop() {
            guard let msgSend = dlsym(dlopen(nil, 0), "objc_msgSend") else { return }
            let sendVoid = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector) -> Void).self)
            sendVoid(server, NSSelectorFromString("stop"))
        }
    }

    // MARK: - RFB exchanges

    /// Connects and runs the RFB version handshake, reading the security
    /// types the server offers and leaving the socket ready for the client's
    /// type choice.
    nonisolated private static func openNegotiatedSocket(host: String,
                                                         port: UInt16,
                                                         timeoutSeconds: Int)
        throws -> (fd: Int32, offered: [UInt8]) {
        let fd = try openSocket(host: host, port: port, timeoutSeconds: timeoutSeconds)
        do {
            let greeting = try readExactly(fd, count: 12)
            guard String(data: greeting, encoding: .ascii)?.hasPrefix("RFB ") == true else {
                throw CaptureError.handshake("not an RFB server")
            }
            try sendAll(fd, Data(RFBProtocol.versionString.utf8))

            let typeCount = [UInt8](try readExactly(fd, count: 1))[0]
            guard typeCount > 0 else {
                throw CaptureError.handshake(
                    failureReason(fd) ?? "the server rejected the connection")
            }
            let offered = [UInt8](try readExactly(fd, count: Int(typeCount)))
            return (fd, offered)
        } catch {
            close(fd)
            throw error
        }
    }

    /// Apple's Diffie-Hellman login (security type 30): reads the server's
    /// parameters, answers with the AES-encrypted credentials block carrying
    /// the account name and full password, and reads the result word.
    /// `true` when this socket is authenticated; `false` on refusal, so the
    /// caller can fall back.
    nonisolated private static func appleDHLogin(fd: Int32,
                                                 username: String,
                                                 password: String) throws -> Bool {
        try sendAll(fd, Data([30]))
        let header = try readExactly(fd, count: 4)
        let keyLength = Int(header[header.startIndex + 2]) << 8
            | Int(header[header.startIndex + 3])
        guard keyLength > 0, keyLength <= 1024 else {
            throw CaptureError.protocolError("unreasonable DH key length \(keyLength)")
        }
        let body = try readExactly(fd, count: 2 * keyLength)
        guard let parameters = RFBProtocol.parseAppleDHParameters(header: header, body: body) else {
            throw CaptureError.protocolError("malformed DH parameters")
        }
        var privateKey = [UInt8](repeating: 0, count: 32)
        var fill = [UInt8](repeating: 0, count: 128)
        guard SecRandomCopyBytes(kSecRandomDefault, privateKey.count, &privateKey) == errSecSuccess,
              SecRandomCopyBytes(kSecRandomDefault, fill.count, &fill) == errSecSuccess else {
            throw CaptureError.protocolError("could not generate the DH private exponent")
        }
        guard let answer = RFBProtocol.appleDHAnswer(generator: parameters.generator,
                                                      keyLength: parameters.keyLength,
                                                      prime: parameters.prime,
                                                      serverKey: parameters.serverKey,
                                                      user: username,
                                                      password: password,
                                                      privateKeyBytes: privateKey,
                                                      credentialFill: fill) else {
            throw CaptureError.protocolError("could not build the DH answer")
        }
        try sendAll(fd, answer)
        let securityResult = u32([UInt8](try readExactly(fd, count: 4)))
        guard securityResult == 0 else {
            NSLog("VirtualizationMCP: Apple DH login refused for user %@", username)
            return false
        }
        return true
    }

    /// The legacy-VNC fallback: the DES derivation ladder, one fresh
    /// connection per variant. An auth rejection closes the socket and the
    /// ladder climbs on; exhaustion throws.
    nonisolated private static func openLegacyVNCAuthenticated(host: String,
                                                               port: UInt16,
                                                               password: String,
                                                               timeoutSeconds: Int) throws -> Int32 {
        var fd: Int32 = -1
        var reasons: [String] = []
        for variant in RFBProtocol.DESAuthVariant.allCases {
            do {
                if let variantFD = try openLegacySocket(host: host,
                                                       port: port,
                                                       password: password,
                                                       timeoutSeconds: timeoutSeconds,
                                                       variant: variant) {
                    fd = variantFD
                    break
                }
                reasons.append("\(variant.name): refused")
            } catch {
                reasons.append("\(variant.name): \(error.localizedDescription)")
            }
        }
        guard fd >= 0 else {
            note("legacy VNC ladder exhausted against \(host):\(port) — "
                 + reasons.joined(separator: " | "))
            throw CaptureError.authenticationFailed
        }
        return fd
    }

    /// Connects, handshakes, and authenticates one legacy-VNC exchange;
    /// returns the open authenticated socket, or nil on refusal so the
    /// ladder can retry with the next derivation.
    nonisolated private static func openLegacySocket(host: String,
                                                     port: UInt16,
                                                     password: String,
                                                     timeoutSeconds: Int,
                                                     variant: RFBProtocol.DESAuthVariant) throws -> Int32? {
        let fd = try openSocket(host: host, port: port, timeoutSeconds: timeoutSeconds)
        do {
            _ = try readExactly(fd, count: 12)
            try sendAll(fd, Data(RFBProtocol.versionString.utf8))

            let typeCount = [UInt8](try readExactly(fd, count: 1))[0]
            guard typeCount > 0 else {
                throw CaptureError.handshake(
                    failureReason(fd) ?? "the server rejected the connection")
            }
            let offeredTypes = [UInt8](try readExactly(fd, count: Int(typeCount)))
            guard offeredTypes.contains(2) else {
                throw CaptureError.noSupportedAuth
            }
            try sendAll(fd, Data([2]))

            let challenge = try readExactly(fd, count: 16)
            guard let response = RFBProtocol.challengeResponse(challenge: challenge,
                                                                password: password,
                                                                variant: variant) else {
                throw CaptureError.protocolError("could not compute the VNC challenge response")
            }
            try sendAll(fd, response)
            let securityResult = u32([UInt8](try readExactly(fd, count: 4)))
            guard securityResult == 0 else {
                NSLog("VirtualizationMCP: VNC auth rejected (variant %@) — challenge=%@ response=%@",
                      variant.name,
                      challenge.map { String(format: "%02x", $0) }.joined(),
                      response.map { String(format: "%02x", $0) }.joined())
                return nil
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    /// Reads one complete FramebufferUpdate (raw rectangles only), skipping
    /// the other message types the server may interleave.
    nonisolated private static func readFramebufferUpdate(fd: Int32,
                                                          format: RFBProtocol.PixelFormat) throws -> [RFBProtocol.Rect] {
        var rects: [RFBProtocol.Rect] = []
        while true {
            let type = [UInt8](try readExactly(fd, count: 1))[0]
            switch type {
            case 0:
                let count = RFBProtocol.rectCount(
                    inHeader: [UInt8](try readExactly(fd, count: 3))) ?? -1
                guard count >= 0 else {
                    throw CaptureError.protocolError("malformed update header")
                }
                for _ in 0..<count {
                    let header = [UInt8](try readExactly(fd, count: 12))
                    guard let rect = RFBProtocol.parseRectHeader(header) else {
                        throw CaptureError.protocolError("malformed rectangle header")
                    }
                    guard rect.encoding == 0 else {
                        throw CaptureError.protocolError(
                            "unexpected encoding \(rect.encoding)")
                    }
                    let byteCount = Int(rect.width) * Int(rect.height) * format.bytesPerPixel
                    let pixels = try readExactly(fd, count: byteCount)
                    rects.append(RFBProtocol.Rect(x: rect.x, y: rect.y,
                                                  width: rect.width, height: rect.height,
                                                  pixels: pixels))
                }
                return rects
            case 1:
                _ = try readExactly(fd, count: 3)
                let entries = u16([UInt8](try readExactly(fd, count: 2)))
                _ = try readExactly(fd, count: Int(entries) * 6)
            case 2:
                continue
            case 3:
                _ = try readExactly(fd, count: 3)
                let length = u32([UInt8](try readExactly(fd, count: 4)))
                if length > 0 {
                    _ = try readExactly(fd, count: Int(length))
                }
            default:
                throw CaptureError.protocolError("unexpected message type \(type)")
            }
        }
    }

    // MARK: - Socket plumbing

    nonisolated private static func openSocket(host: String, port: UInt16, timeoutSeconds: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CaptureError.connectionFailed("could not create a socket")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
            close(fd)
            throw CaptureError.invalidHost
        }
        var timeout = timeval(tv_sec: Int(timeoutSeconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connectResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else {
            let detail = String(cString: strerror(errno))
            close(fd)
            throw CaptureError.connectionFailed(detail)
        }
        return fd
    }

    nonisolated private static func readExactly(_ fd: Int32, count: Int) throws -> Data {
        var data = Data(capacity: count)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < count {
            let chunk = min(count - data.count, buffer.count)
            let received = recv(fd, &buffer, chunk, 0)
            if received == 0 {
                throw CaptureError.protocolError("the connection closed mid-message")
            }
            if received < 0 {
                if errno == EINTR { continue }
                throw CaptureError.timeout
            }
            data.append(contentsOf: buffer[0..<received])
        }
        return data
    }

    nonisolated private static func sendAll(_ fd: Int32, _ data: Data) throws {
        let bytes = [UInt8](data)
        try bytes.withUnsafeBufferPointer { buffer in
            var sent = 0
            while sent < bytes.count {
                let written = send(fd, buffer.baseAddress! + sent, bytes.count - sent, 0)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw CaptureError.timeout
                }
                sent += written
            }
        }
    }

    nonisolated private static func failureReason(_ fd: Int32) -> String? {
        let length = u32([UInt8]((try? readExactly(fd, count: 4)) ?? Data([0, 0, 0, 0])))
        guard length > 0, length < 4096,
              let reason = try? readExactly(fd, count: Int(length)) else { return nil }
        return String(data: reason, encoding: .utf8)
    }

    // MARK: - PNG encoding

    nonisolated private static func pngData(width: Int, height: Int, rgba: Data) throws -> Data {
        let provider = CGDataProvider(data: rgba as CFData)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        guard let provider, let colorSpace,
              let image = CGImage(width: width, height: height,
                                  bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent),
              let png = NSBitmapImageRep(cgImage: image)
                  .representation(using: .png, properties: [:]) else {
            throw CaptureError.pngEncodingFailed
        }
        return png
    }

    nonisolated private static func u16(_ bytes: [UInt8]) -> Int {
        Int(bytes[0]) << 8 | Int(bytes[1])
    }

    nonisolated private static func u32(_ bytes: [UInt8]) -> Int {
        bytes.reduce(0) { ($0 << 8) | Int($1) }
    }
}
