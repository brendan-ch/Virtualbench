import XCTest

/// Verifies the macOS 26 boot-disk fallback: without DiskImageKit the
/// state's writable disk is an APFS copy-on-write clone of the base image,
/// materialized only when it does not exist yet. States keep their changes
/// across restarts, and the RAW-attachment validation rejects ASIF/DiskImageKit
/// formats and overlays smaller than the base image (a larger overlay is
/// tolerated so states resized by earlier builds keep booting).
@MainActor
final class OverlayCloneTests: XCTestCase {

    func testCloneCopiesBaseContentWhenOverlayMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-clone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("base.img")
        try LibraryStore.createRawDiskImage(at: base, sizeBytes: 4 * 1_048_576)
        let marker = Data("vmcp-overlay-clone-marker".utf8)
        let handle = try FileHandle(forWritingTo: base)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: marker)
        try handle.close()

        let overlay = directory.appendingPathComponent("overlay.asif")
        try VMConfigurationBuilder.materializeOverlayClone(baseDiskURL: base,
                                                          overlayURL: overlay)
        XCTAssertEqual(try Data(contentsOf: base), try Data(contentsOf: overlay),
                       "the cloned overlay must be a full copy of the base disk")
    }

    func testCloneIsNoOpWhenOverlayExists() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-clone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("base.img")
        try LibraryStore.createRawDiskImage(at: base, sizeBytes: 4 * 1_048_576)
        let overlay = directory.appendingPathComponent("overlay.asif")
        let existing = Data("existing-state-data".utf8)
        try existing.write(to: overlay)

        try VMConfigurationBuilder.materializeOverlayClone(baseDiskURL: base,
                                                          overlayURL: overlay)
        XCTAssertEqual(try Data(contentsOf: overlay), existing,
                       "an existing overlay must never be replaced by the clone")
    }

    func testCloneThrowsWhenBaseDiskMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-clone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertThrowsError(try VMConfigurationBuilder.materializeOverlayClone(
            baseDiskURL: directory.appendingPathComponent("missing.img"),
            overlayURL: directory.appendingPathComponent("overlay.asif")))
    }

    func testValidationAcceptsRawClonePair() throws {
        let (base, overlay) = try makeBaseWithMarkerAndClone()
        XCTAssertNoThrow(try VMConfigurationBuilder.validateRawOverlayPair(
            baseDiskURL: base, overlayURL: overlay, stateID: UUID()))
    }

    func testValidationRejectsDiskImageKitOverlay() throws {
        let stateID = UUID()
        let (base, overlay) = try makeBaseWithMarkerAndClone()
        let handle = try FileHandle(forWritingTo: overlay)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data("shdw".utf8))
        try handle.close()
        XCTAssertThrowsError(try VMConfigurationBuilder.validateRawOverlayPair(
            baseDiskURL: base, overlayURL: overlay, stateID: stateID)) { error in
            guard case VMConfigurationError.incompatibleOverlay = error else {
                return XCTFail("expected incompatibleOverlay, got \(error)")
            }
        }
    }

    func testValidationRejectsOverlaySmallerThanBase() throws {
        let stateID = UUID()
        let (base, overlay) = try makeBaseWithMarkerAndClone()
        try LibraryStore.createRawDiskImage(at: overlay, sizeBytes: 2 * 1_048_576)
        XCTAssertThrowsError(try VMConfigurationBuilder.validateRawOverlayPair(
            baseDiskURL: base, overlayURL: overlay, stateID: stateID)) { error in
            guard case VMConfigurationError.incompatibleOverlay = error else {
                return XCTFail("expected incompatibleOverlay, got \(error)")
            }
        }
    }

    /// A larger overlay is legitimate — states resized by earlier builds
    /// carry one — and still validates.
    func testValidationAcceptsLargerOverlay() throws {
        let (base, overlay) = try makeBaseWithMarkerAndClone()
        try LibraryStore.createRawDiskImage(at: overlay, sizeBytes: 8 * 1_048_576)
        XCTAssertNoThrow(try VMConfigurationBuilder.validateRawOverlayPair(
            baseDiskURL: base, overlayURL: overlay, stateID: UUID()))
    }

    func testValidationRejectsAsifBase() throws {
        let stateID = UUID()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-clone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("base.asif")
        let asifHeader = Data("shdw".utf8) + Data(repeating: 0, count: 4 * 1_048_576 - 4)
        try asifHeader.write(to: base)
        let overlay = directory.appendingPathComponent("overlay.asif")
        try VMConfigurationBuilder.materializeOverlayClone(baseDiskURL: base,
                                                          overlayURL: overlay)
        XCTAssertThrowsError(try VMConfigurationBuilder.validateRawOverlayPair(
            baseDiskURL: base, overlayURL: overlay, stateID: stateID)) { error in
            guard case VMConfigurationError.incompatibleOverlay = error else {
                return XCTFail("expected incompatibleOverlay, got \(error)")
            }
        }
    }

    private func makeBaseWithMarkerAndClone() throws -> (base: URL, overlay: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-clone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("base.img")
        try LibraryStore.createRawDiskImage(at: base, sizeBytes: 4 * 1_048_576)
        let handle = try FileHandle(forWritingTo: base)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data("vmcp-overlay-clone-marker".utf8))
        try handle.close()
        let overlay = directory.appendingPathComponent("overlay.asif")
        try VMConfigurationBuilder.materializeOverlayClone(baseDiskURL: base,
                                                          overlayURL: overlay)
        return (base, overlay)
    }
}
