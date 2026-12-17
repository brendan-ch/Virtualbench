import XCTest

/// The pure decision logic of the provisioning run: which guests are
/// provisionable at all, and how step outcomes update the record.
@MainActor
final class GuestProvisioningLogicTests: XCTestCase {
    func testProvisionableParsesGuestMajorVersion() {
        XCTAssertEqual(GuestProvisioningService.provisionable(imageVersion: "27.0.1"), true)
        XCTAssertEqual(GuestProvisioningService.provisionable(imageVersion: "28.0"), true)
        XCTAssertEqual(GuestProvisioningService.provisionable(imageVersion: "26.6.1"), false)
        XCTAssertEqual(GuestProvisioningService.provisionable(imageVersion: "15.5"), false)
        XCTAssertEqual(GuestProvisioningService.provisionable(imageVersion: nil), nil)
        XCTAssertEqual(GuestProvisioningService.provisionable(imageVersion: "imported"), nil)
    }

    func testProbeBudgetIsShortForPre27ImagesOnly() {
        XCTAssertEqual(GuestProvisioningService.probeBudget(imageVersion: "26.6.1"),
                       GuestProvisioningService.manualBootstrapProbeSeconds)
        XCTAssertEqual(GuestProvisioningService.probeBudget(imageVersion: "15.5"),
                       GuestProvisioningService.manualBootstrapProbeSeconds)
        XCTAssertEqual(GuestProvisioningService.probeBudget(imageVersion: "27.0.1"),
                       GuestProvisioningService.sshWaitSeconds)
        XCTAssertEqual(GuestProvisioningService.probeBudget(imageVersion: nil),
                       GuestProvisioningService.sshWaitSeconds)
    }

    func testNotProvisionableOnlyWithoutRecordedProgress() {
        let completed = GuestProvisioningService.completing(nil, stepID: "ssh-key")
        let failed = GuestProvisioningService.failing(nil, stepID: "ssh-key", reason: "boom")
        XCTAssertTrue(GuestProvisioningService.reportsNotProvisionable(
            imageVersion: "26.6.1", record: nil))
        XCTAssertTrue(GuestProvisioningService.reportsNotProvisionable(
            imageVersion: "26.6.1",
            record: ProvisioningEntity(version: GuestProvisioningSteps.flavorVersion)))
        XCTAssertFalse(GuestProvisioningService.reportsNotProvisionable(
            imageVersion: "26.6.1", record: completed))
        XCTAssertFalse(GuestProvisioningService.reportsNotProvisionable(
            imageVersion: "26.6.1", record: failed))
        XCTAssertFalse(GuestProvisioningService.reportsNotProvisionable(
            imageVersion: "27.0.1", record: nil))
        XCTAssertFalse(GuestProvisioningService.reportsNotProvisionable(
            imageVersion: nil, record: nil))
    }

    func testCompletingBuildsRecordWithCurrentFlavorVersion() {
        let record = GuestProvisioningService.completing(nil, stepID: "ssh-key")
        XCTAssertEqual(record.version, GuestProvisioningSteps.flavorVersion)
        XCTAssertEqual(record.completed, ["ssh-key"])
        XCTAssertTrue(record.failed.isEmpty)
    }

    func testCompletingClearsPriorFailureAndDoesNotDuplicate() {
        var record = ProvisioningEntity(version: GuestProvisioningSteps.flavorVersion,
                                        completed: [],
                                        failed: ["ssh-key": "boom"])
        record = GuestProvisioningService.completing(record, stepID: "ssh-key")
        XCTAssertEqual(record.completed, ["ssh-key"])
        XCTAssertNil(record.failed["ssh-key"])
        record = GuestProvisioningService.completing(record, stepID: "ssh-key")
        XCTAssertEqual(record.completed, ["ssh-key"])
    }

    func testFailingRecordsTruncatedReason() {
        let reason = String(repeating: "x", count: 500)
        let record = GuestProvisioningService.failing(nil, stepID: "screen-sharing", reason: reason)
        XCTAssertEqual(record.version, GuestProvisioningSteps.flavorVersion)
        XCTAssertEqual(record.failed["screen-sharing"], String(reason.prefix(300)))
        XCTAssertTrue(record.completed.isEmpty)
    }

    /// A step whose check and command both fail must not stay recorded as
    /// completed (measured live: a once-masked tcc-capture "completion"
    /// suppressed every later failure entry, so the record never healed).
    func testFailingRevokesAStaleCompletion() {
        var record = GuestProvisioningService.completing(nil, stepID: "tcc-capture")
        record.completed.append("ssh-key")
        record = GuestProvisioningService.failing(record, stepID: "tcc-capture",
                                                  reason: "attempt to write a readonly database")
        XCTAssertFalse(record.completed.contains("tcc-capture"))
        XCTAssertTrue(record.completed.contains("ssh-key"))
        XCTAssertEqual(record.failed["tcc-capture"],
                       "attempt to write a readonly database")
    }

    /// One step, one transition: a successful command completes and clears
    /// the prior failure, and a failed one revokes the completion —
    /// measured live, an unconditional failure recording once flipped a
    /// bake that had just succeeded back to "failed".
    func testOutcomeTransitionsEachStepExactlyOnce() {
        var record = GuestProvisioningService.failing(nil, stepID: "tcc-capture",
                                                      reason: "attempt to write a readonly database")
        record = GuestProvisioningService.outcome(record, stepID: "tcc-capture",
                                                  commandSucceeded: true,
                                                  lastReason: "attempt to write a readonly database")
        XCTAssertEqual(record.completed, ["tcc-capture"])
        XCTAssertTrue(record.failed.isEmpty)

        record = GuestProvisioningService.outcome(record, stepID: "tcc-capture",
                                                  commandSucceeded: false,
                                                  lastReason: "exit code 1")
        XCTAssertFalse(record.completed.contains("tcc-capture"))
        XCTAssertEqual(record.failed["tcc-capture"], "exit code 1")

        record = GuestProvisioningService.outcome(record, stepID: "tcc-capture",
                                                  commandSucceeded: true,
                                                  lastReason: "exit code 1")
        XCTAssertEqual(record.completed, ["tcc-capture"])
        XCTAssertTrue(record.failed.isEmpty)
    }
}
