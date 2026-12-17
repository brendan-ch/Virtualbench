import Virtualization
import XCTest

/// The recovery-boot start options: the flag the SIP-off flow depends on —
/// recoveryOS instead of the installed volume.
@MainActor
final class VMControllerStartOptionsTests: XCTestCase {
    func testRecoveryBootAsksForRecoveryOS() {
        let options = VZMacOSVirtualMachineStartOptions()
        VMControllerService.applyRecoveryBoot(options, recoveryBoot: true)
        XCTAssertTrue(options.startUpFromMacOSRecovery)
    }

    func testNormalBootLeavesRecoveryOff() {
        let options = VZMacOSVirtualMachineStartOptions()
        VMControllerService.applyRecoveryBoot(options, recoveryBoot: false)
        XCTAssertFalse(options.startUpFromMacOSRecovery)
    }
}
