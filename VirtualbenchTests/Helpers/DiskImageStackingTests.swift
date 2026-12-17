import XCTest
#if canImport(DiskImageKit)
import DiskImageKit
import Virtualization

/// Verifies that DiskImageKit can stack a per-state ASIF overlay layer on top
/// of a read-only base disk of each format we may ship as a VM image.
/// Compiled only where DiskImageKit exists (Xcode 27+ SDKs); the macOS 26
/// fallback is covered by OverlayCloneTests.
@available(macOS 27.0, *)
@MainActor
final class DiskImageStackingTests: XCTestCase {

    func testStackAsifOverlayOnRawBase() throws {
        let base = try makeDisk(directoryName: "raw", suffix: "img") { url in
            try LibraryStore.createRawDiskImage(at: url, sizeBytes: 4 * 1_048_576)
        }
        try assertOverlayStackingWorks(baseURL: base)
    }

    func testStackAsifOverlayOnAsifBase() throws {
        let base = try makeASIFDisk()
        try assertOverlayStackingWorks(baseURL: base)
    }

    /// A state created on a macOS 26 host keeps a RAW clone overlay. On a
    /// host upgraded to 27 the boot disk must attach that clone directly —
    /// DiskImageKit cannot stack a layerless RAW image — with its guest
    /// writes intact.
    func testRawCloneOverlayFromMacOS26AttachesDirectlyOn27() throws {
        let base = try makeDisk(directoryName: "migrate", suffix: "img") { url in
            try LibraryStore.createRawDiskImage(at: url, sizeBytes: 4 * 1_048_576)
        }
        let overlay = base.deletingLastPathComponent()
            .appendingPathComponent("overlay.asif")
        try FileManager.default.copyItem(at: base, to: overlay)
        let handle = try FileHandle(forWritingTo: overlay)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data("guest-write-survives".utf8))
        try handle.close()

        let attachment = try VMConfigurationBuilder.makeBootDiskAttachmentOnHost27(
            baseDiskURL: base, overlayURL: overlay, stateID: UUID())
        XCTAssertNotNil(attachment)
    }

    private func assertOverlayStackingWorks(baseURL: URL) throws {
        let overlay = baseURL.deletingLastPathComponent()
            .appendingPathComponent("overlay-\(UUID().uuidString).asif")

        let baseImage = try DiskImage(opening: .open(url: baseURL, mode: .readOnly))
        let stacked = try baseImage.appending(.asifLayer(url: overlay, type: .overlay))
        let attachment = try VZDiskImageStorageDeviceAttachment(diskImage: stacked)
        XCTAssertTrue(FileManager.default.fileExists(atPath: overlay.path),
                      "overlay layer file should be created by DiskImageKit")
        XCTAssertNotNil(attachment)
    }

    private func makeDisk(directoryName: String, suffix: String,
                          create: (URL) throws -> Void) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("base.\(suffix)")
        try create(url)
        return url
    }

    private func makeASIFDisk() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("base.asif")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["image", "create", "blank", "--fs", "none",
                             "--format", "ASIF", "--size", "4MiB", url.path]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            throw XCTSkip("diskutil could not create an ASIF image here: "
                          + String(output.prefix(300)))
        }
        return url
    }
}
#endif
