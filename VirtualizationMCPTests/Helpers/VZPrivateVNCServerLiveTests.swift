import CommonCrypto
import ObjectiveC
import XCTest
@testable import VirtualizationMCP

/// Drives Apple's private `_VZVNCServer` standalone (no VM attached) to learn
/// its lifecycle and wire behavior: whether `start` assigns a port without a
/// machine, which RFB security types it offers, and whether the legacy VNC
/// DES exchange with the configured password succeeds.
final class VZPrivateVNCServerLiveTests: XCTestCase {
    private func msgSend() -> UnsafeMutableRawPointer? {
        dlsym(dlopen(nil, 0), "objc_msgSend")
    }

    func testPrivateServerLifecycleWithoutMachine() throws {
        guard let serverClass = NSClassFromString("_VZVNCServer"),
              let configurationClass = NSClassFromString("_VZVNCAuthenticationSecurityConfiguration"),
              let msgSend = msgSend() else {
            XCTFail("private classes unavailable")
            return
        }
        let sendAlloc = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector) -> AnyObject).self)
        let sendInitOne = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector, AnyObject) -> AnyObject).self)
        let sendInitThree = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject) -> AnyObject).self)
        let sendVoid = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector) -> Void).self)
        let sendPort = unsafeBitCast(msgSend, to: (@convention(c) (AnyObject, Selector) -> UInt16).self)

        let password = "Abcd1234"
        guard let configuration = sendInitOne(
            sendAlloc(configurationClass, NSSelectorFromString("alloc")),
            NSSelectorFromString("initWithPassword:"),
            password as NSString) as? NSObject else {
            XCTFail("security configuration init failed")
            return
        }
        guard let server = sendInitThree(
            sendAlloc(serverClass, NSSelectorFromString("alloc")),
            NSSelectorFromString("initWithPort:queue:securityConfiguration:"),
            NSNumber(value: 0),
            DispatchQueue.global(),
            configuration) as? NSObject else {
            XCTFail("server init failed")
            return
        }
        print("server created:", server)
        sendVoid(server, NSSelectorFromString("start"))

        let deadline = Date().addingTimeInterval(3)
        var port = sendPort(server, NSSelectorFromString("port"))
        while port == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            port = sendPort(server, NSSelectorFromString("port"))
        }
        print("assigned port:", port)
        defer { sendVoid(server, NSSelectorFromString("stop")) }
        if port == 0 {
            print("no port assigned without a machine — start may require a display presenter")
            return
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        print("connect ->", connected == 0 ? "OK" : "errno \(errno)")
        guard connected == 0 else { return }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 512)
        let greeting = recv(fd, &buffer, 32, 0)
        print("greeting bytes:", greeting,
              String(decoding: buffer[0..<max(0, greeting)], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        guard greeting >= 12 else { return }
        _ = send(fd, "RFB 003.008\n", 12, 0)
        let typeCountRead = recv(fd, &buffer, 1, 0)
        print("type count read:", typeCountRead)
        guard typeCountRead == 1 else { return }
        let typeCount = buffer[0]
        print("type count:", typeCount)
        guard typeCount > 0, typeCount < 32 else { return }
        let typesRead = recv(fd, &buffer, Int(typeCount), 0)
        print("types:", (0..<Int(typeCount)).map { buffer[$0] })
        if typesRead <= 0 { return }

        if (0..<Int(typeCount)).contains(where: { buffer[$0] == 2 }) {
            _ = send(fd, [2], 1, 0)
            var challenge = [UInt8](repeating: 0, count: 16)
            let challengeRead = recv(fd, &challenge, 16, 0)
            print("challenge read:", challengeRead,
                  "bytes:", challenge.map { String(format: "%02x", $0) }.joined())
            guard challengeRead == 16 else { return }
            guard let response = RFBProtocol.challengeResponse(challenge: Data(challenge),
                                                                password: password,
                                                                variant: .specBitReversedEncrypt) else {
                return
            }
            _ = send(fd, [UInt8](response), 16, 0)
            var result = [UInt8](repeating: 0, count: 4)
            let resultRead = recv(fd, &result, 4, 0)
            print("auth result read:", resultRead, "value:",
                  result.map { String($0) }.joined())
        }
    }
}
