import XCTest

/// Shared fixture: a fresh temporary base directory per test.
@MainActor
class LibraryStoreTestCase: XCTestCase {
    var baseDirectory: URL!
    var store: LibraryStore!

    override func setUp() async throws {
        baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-tests-\(UUID().uuidString)", isDirectory: true)
        store = LibraryStore(baseDirectory: baseDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: baseDirectory)
        baseDirectory = nil
        store = nil
    }

    /// Creates a fake source disk file and imports it as an image.
    func makeImage(name: String = "Test Image") throws -> VMImageEntity {
        let source = baseDirectory.appendingPathComponent("source-\(UUID().uuidString).img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 64 * 1_048_576)
        return try store.createImage(name: name, diskSourceURL: source)
    }
}
