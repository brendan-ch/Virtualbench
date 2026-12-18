import XCTest

/// The pure GPT-parsing and script-building logic behind
/// complete_base_storage_growth. Fixtures are captured from a live
/// macOS 27.2 guest (512-byte sectors).
final class BaseStorageSurgeryTests: XCTestCase {
    /// `gpt show disk0` with a pending growth: the grown device still has a
    /// 32 GiB free span after the trailing recovery partition.
    private static let pendingOutput = """
          0          1         PMBR
          1          1         Pri GPT header
          2         32         Pri GPT table
         34          6
         40    1024000      1  GPT part - 69646961-6700-11AA-AA11-00306543ECAC
    1024040  122707968      2  GPT part - 7C3457EF-0000-11AA-AA11-00306543ECAC
    123732008   10485680      3  GPT part - 52637672-7900-11AA-AA11-00306543ECAC
    134217688   67108904
    201326559         32         Sec GPT table
    201326591          1         Sec GPT header
    """

    /// After the relocation the recovery partition sits at the end (entry
    /// slot 4: `gpt add` ran while slot 3 was still occupied) and the
    /// container's physical store grew over the freed span.
    private static let completedOutput = """
          0          1         PMBR
          1          1         Pri GPT header
          2         32         Pri GPT table
         34          6
         40    1024000      1  GPT part - 69646961-6700-11AA-AA11-00306543ECAC
    1024040  189816839      2  GPT part - 7C3457EF-0000-11AA-AA11-00306543ECAC
    190840879   10485680      4  GPT part - 52637672-7900-11AA-AA11-00306543ECAC
    201326559         32         Sec GPT table
    201326591          1         Sec GPT header
    """

    func testPlanParsesPendingLayout() throws {
        let plan = try XCTUnwrap(BaseStorageSurgery.plan(fromGPTShow: Self.pendingOutput))
        XCTAssertEqual(plan.recoveryIndex, 3)
        XCTAssertEqual(plan.recoverySizeSectors, 10_485_680)
        XCTAssertEqual(plan.apfsIndex, 2)
        XCTAssertEqual(plan.newStartSector, 190_840_879)
    }

    func testPlanParsesRelocatedLayout() throws {
        let plan = try XCTUnwrap(BaseStorageSurgery.plan(fromGPTShow: Self.completedOutput))
        XCTAssertEqual(plan.recoveryIndex, 4)
        XCTAssertEqual(plan.newStartSector, 190_840_879)
    }

    func testPlanReturnsNilWithoutRecoveryPartition() {
        let noRecovery = Self.pendingOutput
            .split(separator: "\n")
            .filter { !$0.contains(BaseStorageSurgery.recoveryTypeGUID) }
            .joined(separator: "\n")
        XCTAssertNil(BaseStorageSurgery.plan(fromGPTShow: noRecovery))
    }

    /// The live pending output of a grown device: the backup GPT rows are
    /// absent (nothing relocated them yet) and the free span runs to the
    /// device end.
    private static let pendingWithoutBackupGPT = """
          0          1         PMBR
          1          1         Pri GPT header
          2         32         Pri GPT table
         34          6
         40    1024000      1  GPT part - 69646961-6700-11AA-AA11-00306543ECAC
    1024040  122707968      2  GPT part - 7C3457EF-0000-11AA-AA11-00306543ECAC
    123732008   10485680      3  GPT part - 52637672-7900-11AA-AA11-00306543ECAC
    134217688   67108904
    """

    func testPlanParsesPendingLayoutWithoutBackupGPT() throws {
        let plan = try XCTUnwrap(BaseStorageSurgery.plan(
            fromGPTShow: Self.pendingWithoutBackupGPT))
        XCTAssertEqual(plan.recoveryIndex, 3)
        XCTAssertEqual(plan.newStartSector, 190_840_879)
    }

    func testPlanReturnsNilWithoutRecoveryAndWithoutFreeSpan() {
        let bare = "201326591         32         Sec GPT table"
        XCTAssertNil(BaseStorageSurgery.plan(fromGPTShow: bare))
    }

    func testPendingDetection() {
        XCTAssertTrue(BaseStorageSurgery.hasPendingGrowth(Self.pendingOutput))
        XCTAssertFalse(BaseStorageSurgery.hasPendingGrowth(Self.completedOutput))
    }

    /// The tiny pre-GPT gap (sector 34, 6 sectors) must not count as a
    /// pending growth.
    func testSmallFreeSpanIsNotPending() {
        let smallGap = "34          6"
        XCTAssertFalse(BaseStorageSurgery.hasPendingGrowth(smallGap))
    }

    func testRelocationScriptUsesParsedGeometry() throws {
        let plan = try XCTUnwrap(BaseStorageSurgery.plan(fromGPTShow: Self.pendingOutput))
        let script = BaseStorageSurgery.relocationScript(plan: plan, disk: "disk1")
        XCTAssertTrue(script.contains("pkill -9 mds"))
        XCTAssertTrue(script.contains("diskutil unmountDisk force /dev/disk1"))
        XCTAssertTrue(script.contains(
            "dd if=/dev/disk1s3 of=/var/tmp/recovery-relocate.img"))
        XCTAssertTrue(script.contains(
            "dd if=/var/tmp/recovery-relocate.img of=/dev/disk1 bs=512 seek=190840879"))
        XCTAssertTrue(script.contains(
            "gpt add -t \(BaseStorageSurgery.recoveryTypeGUID) -b 190840879 -s 10485680 disk1"))
        XCTAssertTrue(script.contains("gpt remove -i 3 disk1"))
        XCTAssertTrue(script.contains("diskutil apfs resizeContainer /dev/disk1s2 0"))
        // The whole-disk write must not race the auto-remount: unmount runs
        // again immediately before it.
        let writeIndex = try XCTUnwrap(script.range(of: "of=/dev/disk1 bs=512")).lowerBound
        let lastUnmount = try XCTUnwrap(script.range(
            of: "diskutil unmountDisk force /dev/disk1", options: .backwards)).lowerBound
        XCTAssertTrue(lastUnmount < writeIndex)
    }

    func testPendingCheckCommand() {
        XCTAssertTrue(BaseStorageSurgery.pendingCheck(disk: "disk1")
            .contains("gpt show disk1"))
    }

    /// Captured from a live helper guest: the helper's own iSC/container/
    /// recovery synthesize disk1–disk3 while the USB-attached boot disk is
    /// disk6 — the external parser must find it.
    private static let helperDiskutilList = """
    /dev/disk0 (internal, physical):
       #:                       TYPE NAME                    SIZE       IDENTIFIER
       0:      GUID_partition_scheme                        *68.7 GB    disk0
       1:             Apple_APFS_ISC Container disk1         524.3 MB    disk0s1
       2:                 Apple_APFS Container disk3         62.8 GB    disk0s2
       3:        Apple_APFS_Recovery Container disk2         5.4 GB     disk0s3

    /dev/disk6 (external, physical):
       #:                       TYPE NAME                    SIZE       IDENTIFIER
       0:      GUID_partition_scheme                        *103.1 GB   disk6
       1:             Apple_APFS_ISC Container disk7         524.3 MB    disk6s1
       2:                 Apple_APFS Container disk9         62.8 GB    disk6s2
       3:        Apple_APFS_Recovery Container disk8         5.4 GB     disk6s3
                        (free space)                         34.4 GB    -
    """

    func testExternalDiskParsing() {
        XCTAssertEqual(
            BaseStorageSurgery.externalDisks(fromDiskutilList: Self.helperDiskutilList),
            ["disk6"])
        XCTAssertEqual(
            BaseStorageSurgery.externalDisks(fromDiskutilList: "no disks here"),
            [])
    }
}
