import XCTest

@MainActor
final class GuestSSHProbeTests: XCTestCase {
    func testNatSubnetAddressesSpanDHCPRangeInOctetOrder() {
        let addresses = GuestSSH.natSubnetAddresses(prefix: "192.168.64.")
        XCTAssertEqual(addresses.first, "192.168.64.2")
        XCTAssertEqual(addresses.last, "192.168.64.254")
        XCTAssertEqual(addresses.count, 253)
        XCTAssertEqual(addresses[0..<3], ["192.168.64.2", "192.168.64.3", "192.168.64.4"])
    }

    func testHostKeyBlobsFromKeyscanOutput() {
        let output = """
        # 192.168.64.15 SSH-2.0-OpenSSH_9.8
        192.168.64.15 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample1
        192.168.64.15 ssh-rsa AAAAB3NzaC1yc2EAAAExample2
        """
        XCTAssertEqual(GuestSSH.hostKeyBlobs(in: output),
                       ["AAAAC3NzaC1lZDI1NTE5AAAAIExample1",
                        "AAAAB3NzaC1yc2EAAAExample2"])
    }

    func testHostKeyBlobsIgnoreComments() {
        let output = "# comment line\n"
        XCTAssertTrue(GuestSSH.hostKeyBlobs(in: output).isEmpty)
    }

    func testKnownHostsKeyBlobsHandleHashedHostnamesAndOptions() {
        let text = """
        |1|hashedhostblob= ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKnown1
        192.168.64.15 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKnown1
        cert-authority,192.168.64.9 ssh-rsa AAAAB3NzaC1yc2EAAAKnown2
        # just a comment
        """
        XCTAssertEqual(GuestSSH.knownHostsKeyBlobs(in: text),
                       ["AAAAC3NzaC1lZDI1NTE5AAAAIKnown1",
                        "AAAAB3NzaC1yc2EAAAKnown2"])
    }

    func testScannedKeyMatchesKnownHostsBlobAcrossIPReassignment() {
        let scanned = GuestSSH.hostKeyBlobs(in: """
        192.168.64.77 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKnown1
        """)
        let known = GuestSSH.knownHostsKeyBlobs(in: """
        192.168.64.15 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKnown1
        """)
        XCTAssertFalse(scanned.isDisjoint(with: known))
    }

    func testUnrelatedGuestKeyDoesNotMatch() {
        let scanned = GuestSSH.hostKeyBlobs(in: """
        192.168.64.20 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOther
        """)
        let known = GuestSSH.knownHostsKeyBlobs(in: """
        192.168.64.15 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKnown1
        """)
        XCTAssertTrue(scanned.isDisjoint(with: known))
    }

    func testGuestNotLocatedErrorMentionsReachableHosts() {
        let error = GuestSSHError.guestNotLocated(reachable: ["192.168.64.9", "192.168.64.10"])
        XCTAssertTrue(error.localizedDescription.contains("192.168.64.9, 192.168.64.10"))
        let empty = GuestSSHError.guestNotLocated(reachable: [])
        XCTAssertTrue(empty.localizedDescription.contains("no SSH listener"))
    }
}
