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

    func testPlanReturnsNilWithoutBackupGPT() {
        let noBackup = Self.pendingOutput
            .split(separator: "\n")
            .filter { !$0.contains("Sec GPT") }
            .joined(separator: "\n")
        XCTAssertNil(BaseStorageSurgery.plan(fromGPTShow: noBackup))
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
        XCTAssertEqual(script,
                       "dd if=/dev/disk1s3 of=/dev/disk1 bs=512 seek=190840879 "
                       + "&& gpt add -t \(BaseStorageSurgery.recoveryTypeGUID) "
                       + "-b 190840879 -s 10485680 disk1 && "
                       + "gpt remove -i 3 disk1 && "
                       + "diskutil apfs resizeContainer /dev/disk1s2 0")
    }

    func testPendingCheckCommand() {
        XCTAssertTrue(BaseStorageSurgery.pendingCheck(disk: "disk1")
            .contains("gpt show disk1"))
    }
}
