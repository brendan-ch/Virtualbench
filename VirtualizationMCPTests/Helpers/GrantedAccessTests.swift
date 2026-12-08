import XCTest
@testable import VirtualizationMCP

@MainActor
final class GrantedAccessTests: XCTestCase {
    func testGrantCoversItself() {
        XCTAssertTrue(GrantedAccess.isCovered(
            requestedPath: "/Users/x/Developer/clockwise",
            grantPath: "/Users/x/Developer/clockwise"))
    }

    func testGrantCoversSubpath() {
        XCTAssertTrue(GrantedAccess.isCovered(
            requestedPath: "/Users/x/Developer/clockwise/Timestamp",
            grantPath: "/Users/x/Developer"))
    }

    func testGrantDoesNotCoverSiblingSharingStringPrefix() {
        XCTAssertFalse(GrantedAccess.isCovered(
            requestedPath: "/Users/x/Dev2/project",
            grantPath: "/Users/x/Dev"))
        XCTAssertFalse(GrantedAccess.isCovered(
            requestedPath: "/Users/x/Developers",
            grantPath: "/Users/x/Dev"))
    }

    func testGrantDoesNotCoverUnrelatedPath() {
        XCTAssertFalse(GrantedAccess.isCovered(
            requestedPath: "/Users/y/project",
            grantPath: "/Users/x/Dev"))
    }

    func testTrailingSlashAndDoubleSlashAreNormalized() {
        XCTAssertTrue(GrantedAccess.isCovered(
            requestedPath: "/Users/x/Dev//project/",
            grantPath: "/Users/x/Dev/"))
        XCTAssertTrue(GrantedAccess.isCovered(
            requestedPath: "/Users/x/Dev/project",
            grantPath: "/Users/x//Dev"))
    }

    func testExpandedPathExpandsTildeAndCollapsesComponents() {
        XCTAssertEqual(GrantedAccess.expandedPath("~/Developer"),
                       NSHomeDirectory() + "/Developer")
        XCTAssertEqual(GrantedAccess.expandedPath("/Users/x//Dev/../Dev/project"),
                       "/Users/x/Dev/project")
        XCTAssertEqual(GrantedAccess.expandedPath("/Users/x/Dev/"),
                       "/Users/x/Dev")
    }
}
