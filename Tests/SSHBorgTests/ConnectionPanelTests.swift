// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

@testable import SSHBorg

/// The connection panel's rows: Android's `ConnectionPanel` (`835f6cda`).
final class ConnectionPanelTests: XCTestCase {

    private let classical = SSHSession.Negotiated(
        keyExchange: "curve25519-sha256", hostKey: "ecdsa-sha2-nistp256",
        cipherClientToServer: "chacha20-poly1305@openssh.com", cipherServerToClient: "chacha20-poly1305@openssh.com",
        macClientToServer: "hmac-sha2-256", macServerToClient: "hmac-sha2-256"
    )

    func testTheFirstLineSaysWhetherTheExchangeIsPostQuantum() {
        XCTAssertFalse(classical.isPostQuantum)
        XCTAssertTrue(ConnectionPanel.rows(for: classical)[0].value.hasSuffix("(\(String(localized: .connectionClassical)))"))

        var hybrid = classical
        for name in ["mlkem768x25519-sha256", "sntrup761x25519-sha512@openssh.com", "mlkem1024nistp384-sha384"] {
            hybrid.keyExchange = name
            XCTAssertTrue(hybrid.isPostQuantum, name)
            XCTAssertEqual(ConnectionPanel.rows(for: hybrid)[0].value,
                           "\(name)  (\(String(localized: .connectionPostQuantum)))")
        }
    }

    /// libssh2 names a MAC beside an AEAD cipher too; the cipher is what says
    /// the MAC is not used.
    func testAnAEADCipherCarriesItsOwnIntegrity() {
        XCTAssertEqual(ConnectionPanel.integrity(classical), String(localized: .connectionIntegrityAead))

        var gcm = classical
        gcm.cipherClientToServer = "aes256-gcm@openssh.com"
        gcm.cipherServerToClient = "aes256-gcm@openssh.com"
        XCTAssertEqual(ConnectionPanel.integrity(gcm), String(localized: .connectionIntegrityAead))

        var ctr = classical
        ctr.cipherClientToServer = "aes256-ctr"
        ctr.cipherServerToClient = "aes256-ctr"
        ctr.macServerToClient = "hmac-sha2-512-etm@openssh.com"
        XCTAssertEqual(ConnectionPanel.integrity(ctr), "hmac-sha2-512-etm@openssh.com / hmac-sha2-256")
    }

    func testOneValueWhenBothDirectionsAgree() {
        XCTAssertEqual(ConnectionPanel.sameOrBoth("a", "a"), "a")
        XCTAssertEqual(ConnectionPanel.sameOrBoth("to", "from"), "from / to")
        XCTAssertEqual(ConnectionPanel.sameOrBoth(nil, nil), "?")
    }

    /// What is pasted into an issue, the two things a diagnosis asks about.
    func testTheOneLineForAReport() {
        XCTAssertEqual(classical.oneLine, "curve25519-sha256 / chacha20-poly1305@openssh.com")
        XCTAssertEqual(ConnectionPanel.asText([.init(label: "A", value: "1"), .init(label: "B", value: "2")]), "A: 1\nB: 2")
    }
}
