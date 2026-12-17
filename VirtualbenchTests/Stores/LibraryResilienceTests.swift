import XCTest

/// Regression tests for review findings: stale session leases, corrupt
/// catalog quarantine, and catalog mutation gating during a running install.
@MainActor
final class LibraryResilienceTests: XCTestCase {
    private func makeBaseDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-resilience-\(UUID().uuidString)", isDirectory: true)
    }

    func testStaleSessionLeasesClearedOnRelaunch() throws {
        let base = makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let first = LibraryStore(baseDirectory: base)
        let source = base.appendingPathComponent("src.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1_048_576)
        let image = try first.createImage(name: "img", diskSourceURL: source)
        let state = try first.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 1_048_576)
        try first.beginSession(state.id, sessionID: "dead-session")

        let relaunched = LibraryStore(baseDirectory: base)
        XCTAssertNil(relaunched.state(withID: state.id)?.activeSessionID,
                     "session leases must not survive an app relaunch")
        // A new session can claim the state without conflict.
        try relaunched.beginSession(state.id, sessionID: "new-session")
    }

    func testCorruptLibraryIsQuarantinedNotWiped() throws {
        let base = makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let libraryURL = base.appendingPathComponent("library.json")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try Data("{ truncated garbage".utf8).write(to: libraryURL)

        let store = LibraryStore(baseDirectory: base)
        XCTAssertEqual(store.library.images.count, 0)
        XCTAssertEqual(store.library.states.count, 0)

        // The corrupt file must still exist under a backup name.
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        XCTAssertTrue(entries.contains { $0.hasPrefix("library.corrupt-") },
                      "corrupt catalog must be quarantined, not overwritten")

        // The first mutation writes a fresh, valid catalog.
        let source = base.appendingPathComponent("src.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1_048_576)
        _ = try store.createImage(name: "img", diskSourceURL: source)
        let reloaded = LibraryStore(baseDirectory: base)
        XCTAssertEqual(reloaded.library.images.count, 1)
    }

    #if DEBUG
    func testInstallGatesBlockImageMutations() throws {
        let base = makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = LibraryStore(baseDirectory: base)
        let source = base.appendingPathComponent("src.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1_048_576)
        let image = try store.createImage(name: "healthy", diskSourceURL: source)

        // Simulate an in-flight install of that image (imageID carried by ID).
        store.setActiveInstallForPreview(LibraryStore.InstallStatus(
            imageID: image.id, imageName: image.name,
            fractionCompleted: 0.5, stage: "Installing macOS…"))

        XCTAssertThrowsError(try store.deleteImage(image.id)) { error in
            XCTAssertEqual(error as? LibraryError,
                           .io("This image is being created by a running macOS install."))
        }
        XCTAssertThrowsError(try store.createState(fromImage: image.id, name: "s",
                                                   cpuCount: 2, memorySizeBytes: 1))

        // Other images are unaffected.
        let otherSource = base.appendingPathComponent("other.img")
        try LibraryStore.createRawDiskImage(at: otherSource, sizeBytes: 1_048_576)
        let other = try store.createImage(name: "other", diskSourceURL: otherSource)
        XCTAssertNoThrow(try store.deleteImage(other.id))
    }
    #endif
}
