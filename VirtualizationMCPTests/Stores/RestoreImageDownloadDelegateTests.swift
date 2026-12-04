import Foundation
import XCTest
@testable import VirtualizationMCP

/// The restore-image download runs for minutes against Apple's CDN, whose
/// chunk cadence reaches hundreds of `didWriteData` callbacks per second.
/// Each forwarded progress sample becomes a MainActor task and a `@Published`
/// mutation, so forwarding must be throttled to UI frequency, not per chunk.
@MainActor
final class RestoreImageDownloadDelegateTests: XCTestCase {

    final class Counter: @unchecked Sendable {
        nonisolated(unsafe) private var value: Int64 = 0
        nonisolated private let lock = NSLock()
        nonisolated func add(_ n: Int64) { lock.lock(); value += n; lock.unlock() }
        nonisolated func recordMax(_ v: Int64) { lock.lock(); if v > value { value = v }; lock.unlock() }
        nonisolated func read() -> Int64 { lock.lock(); defer { lock.unlock() }; return value }
    }

    enum Outcome: Sendable {
        case ok(URL)
        case failed(String)
    }

    final class LockedBox<T>: @unchecked Sendable {
        nonisolated(unsafe) private var value: T
        nonisolated private let lock = NSLock()
        nonisolated init(_ value: T) { self.value = value }
        nonisolated func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
        nonisolated func set(_ value: T) { lock.lock(); self.value = value; lock.unlock() }
    }

    /// Serves a paced body: many small chunks with deliberate gaps so the
    /// download task fires `didWriteData` once per chunk, like a fast
    /// network would.
    final class PacedStreamProtocol: URLProtocol {
        nonisolated(unsafe) static var chunkSizeBytes = 65_536
        nonisolated(unsafe) static var chunkCount = 300
        nonisolated(unsafe) static var chunkDelayMilliseconds = 5

        nonisolated(unsafe) private var stopped = false

        nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
        nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        nonisolated override func startLoading() {
            let client = self.client
            let url = request.url ?? URL(string: "http://paced.test/restore.ipsw")!
            let total = Int64(Self.chunkSizeBytes * Self.chunkCount)
            let chunk = Data(repeating: 0x5a, count: Self.chunkSizeBytes)
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Length": String(total)]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for _ in 0..<Self.chunkCount {
                if stopped { return }
                client?.urlProtocol(self, didLoad: chunk)
                Thread.sleep(forTimeInterval: Double(Self.chunkDelayMilliseconds) / 1000)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        nonisolated override func stopLoading() { stopped = true }
    }

    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 20) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func testProgressForwardsAreThrottledToUIFrequency() async throws {
        PacedStreamProtocol.chunkSizeBytes = 65_536
        PacedStreamProtocol.chunkCount = 300
        PacedStreamProtocol.chunkDelayMilliseconds = 5
        let totalBytes = Int64(PacedStreamProtocol.chunkSizeBytes) * Int64(PacedStreamProtocol.chunkCount)

        let forwards = Counter()
        let maxWritten = Counter()
        let delegate = LibraryStore.RestoreImageDownloadDelegate(onProgress: { written, _ in
            forwards.add(1)
            maxWritten.recordMax(written)
        })

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PacedStreamProtocol.self]
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let task = session.downloadTask(with: URL(string: "http://127.0.0.1:1/restore.ipsw")!)
        task.resume()

        let outcome = LockedBox<Outcome?>(nil)
        Task { @MainActor in
            do { outcome.set(.ok(try await delegate.completion())) }
            catch { outcome.set(.failed(String(describing: error))) }
        }
        let finished = await waitFor { outcome.get() != nil }
        let elapsedSeconds = Double(Int(DispatchTime.now().uptimeNanoseconds) - Int(startNs)) / 1_000_000_000
        XCTAssertTrue(finished, "download never completed")

        switch outcome.get() {
        case .failed(let message):
            XCTFail("download failed: \(message)")
        case .ok(let url):
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
            XCTAssertEqual(size, Int(totalBytes))
            XCTAssertLessThanOrEqual(maxWritten.read(), totalBytes)
            try? FileManager.default.removeItem(at: url)
        case nil:
            break
        }

        let forwardsCount = Int(forwards.read())
        XCTAssertGreaterThanOrEqual(forwardsCount, 2, "progress samples must still flow")
        let allowedForwards = Int(elapsedSeconds / 0.05) + 10
        XCTAssertLessThanOrEqual(forwardsCount, allowedForwards,
            "progress forwarded \(forwardsCount) times for \(PacedStreamProtocol.chunkCount) chunks "
            + "(elapsed \(String(format: "%.2f", elapsedSeconds))s, allowed \(allowedForwards)); "
            + "per-chunk forwarding floods the main actor during real downloads")
    }
}
