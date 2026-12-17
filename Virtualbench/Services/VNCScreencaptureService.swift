import AppKit
import Foundation

/// Captures a running guest's screen through the guest's own Screen Sharing
/// service: a blocking RFB (VNC) exchange on the guest's port 5900, using the
/// legacy password the post-setup provisioning installs. The guest's
/// privileged screensharing daemon performs the capture, so no TCC grant
/// exists to obtain, no host window opens, and the host app needs no
/// permissions. Blocking; call off the main actor.
nonisolated enum VNCScreencaptureService {
    nonisolated enum CaptureError: LocalizedError, Equatable {
        case invalidHost
        case connectionFailed(String)
        case timeout
        case handshake(String)
        case noLegacyVNC
        case authenticationFailed
        case protocolError(String)
        case unsupportedPixelFormat
        case pngEncodingFailed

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
            case .noLegacyVNC:
                return "The guest's Screen Sharing did not offer legacy VNC authentication; "
                    + "the provisioning step enables it — see provisioning_status."
            case .authenticationFailed:
                return "The guest's Screen Sharing rejected the managed VNC password; "
                    + "re-run the post-setup steps (see provisioning_status)."
            case .protocolError(let detail):
                return "Unexpected data from the guest's Screen Sharing: \(detail)."
            case .unsupportedPixelFormat:
                return "The guest's Screen Sharing sent a pixel format the capture cannot decode."
            case .pngEncodingFailed:
                return "The captured frame could not be encoded as PNG."
            }
        }
    }

    static let port: UInt16 = 5900
    static let defaultTimeoutSeconds: Int = 20

    /// One-shot capture: handshake, legacy-VNC auth, full raw framebuffer,
    /// PNG encode. Returns PNG bytes. Authentication climbs the DES-variant
    /// ladder, one fresh connection per derivation, so standard servers are
    /// satisfied by the first (spec) attempt.
    nonisolated static func capturePNG(host: String,
                                       password: String,
                                       timeoutSeconds: Int = defaultTimeoutSeconds) throws -> Data {
        let clampedTimeout = min(max(timeoutSeconds, 1), 900)
        var fd: Int32 = -1
        for variant in RFBProtocol.DESAuthVariant.allCases {
            do {
                fd = try openAuthenticatedSocket(host: host,
                                                 password: password,
                                                 timeoutSeconds: clampedTimeout,
                                                 variant: variant)
                break
            } catch CaptureError.authenticationFailed {
                continue
            }
        }
        guard fd >= 0 else {
            throw CaptureError.authenticationFailed
        }
        defer { close(fd) }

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

    /// Connects, handshakes, and authenticates one legacy-VNC exchange;
    /// returns the open authenticated socket. An auth rejection closes the
    /// socket and throws so the ladder can retry with the next derivation.
    nonisolated private static func openAuthenticatedSocket(host: String,
                                                            password: String,
                                                            timeoutSeconds: Int,
                                                            variant: RFBProtocol.DESAuthVariant) throws -> Int32 {
        let fd = try openSocket(host: host, timeoutSeconds: timeoutSeconds)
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
            let offeredTypes = [UInt8](try readExactly(fd, count: Int(typeCount)))
            guard offeredTypes.contains(2) else {
                throw CaptureError.noLegacyVNC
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
                throw CaptureError.authenticationFailed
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

    nonisolated private static func openSocket(host: String, timeoutSeconds: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CaptureError.connectionFailed("could not create a socket")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = Self.port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
            close(fd)
            throw CaptureError.invalidHost
        }
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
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
