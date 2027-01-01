// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

@testable import SSHBorg

/// Which algorithms are offered, with and without the legacy option.
///
/// The contract is Android's: JSch's default lists plus `applyLegacyCiphers`.
/// The website's guide documents one list for both apps, so a difference here
/// is a sentence on the site that is false for one of them.
final class SSHAlgorithmsTests: XCTestCase {

    /// The cipher list libssh2 1.11.1 reports with the OpenSSL backend, in its
    /// order.
    private let libssh2Ciphers = [
        "chacha20-poly1305@openssh.com",
        "aes256-gcm@openssh.com", "aes128-gcm@openssh.com",
        "aes256-ctr", "aes192-ctr", "aes128-ctr",
        "aes256-cbc", "rijndael-cbc@lysator.liu.se", "aes192-cbc", "aes128-cbc",
        "blowfish-cbc", "arcfour128", "arcfour", "cast128-cbc", "3des-cbc",
    ]

    /// And its host key list, as the development branch built here reports
    /// it: certificates first, then ed25519, then ECDSA — OpenSSH's order — and
    /// `ssh-dss` at the end, which 1.11.1 did not report with this OpenSSL.
    private let libssh2HostKeys = [
        "ssh-ed25519-cert-v01@openssh.com", "ecdsa-sha2-nistp256-cert-v01@openssh.com",
        "ecdsa-sha2-nistp384-cert-v01@openssh.com", "ecdsa-sha2-nistp521-cert-v01@openssh.com",
        "rsa-sha2-512-cert-v01@openssh.com", "rsa-sha2-256-cert-v01@openssh.com",
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
        "rsa-sha2-512", "rsa-sha2-256", "ssh-rsa", "ssh-rsa-cert-v01@openssh.com", "ssh-dss",
    ]

    /// What is offered keeps 1.11.1's order, ECDSA first: every host key
    /// stored so far was chosen by it, a host's row keeps one key, and the
    /// other order would raise "host key changed" on servers that have not.
    func testTheHostKeysAreOfferedInTheOrderTheStoredKeysWereChosenBy() {
        let offered = SSHAlgorithms.preference(
            supported: SSHAlgorithms.inHostKeyOrder(libssh2HostKeys),
            legacy: SSHAlgorithms.legacyHostKeys, allowLegacy: false
        )
        XCTAssertEqual(offered, [
            "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
            "ecdsa-sha2-nistp256-cert-v01@openssh.com", "ecdsa-sha2-nistp384-cert-v01@openssh.com",
            "ecdsa-sha2-nistp521-cert-v01@openssh.com",
            "ssh-ed25519", "ssh-ed25519-cert-v01@openssh.com",
            "rsa-sha2-512", "rsa-sha2-256", "rsa-sha2-512-cert-v01@openssh.com", "rsa-sha2-256-cert-v01@openssh.com",
        ])
    }

    /// libssh2's development branch orders its key exchanges "by strength",
    /// ecdh-nistp521 first; we put them in OpenSSH 10's order, Android's since
    /// its 1.25.0, with the NIST-curve ML-KEM hybrids never offered.
    func testTheKeyExchangesGoInOpenSSHsOrder() {
        let libssh2Master = [
            "mlkem1024nistp384-sha384", "mlkem768nistp256-sha256", "mlkem768x25519-sha256",
            "ecdh-sha2-nistp521", "ecdh-sha2-nistp384", "ecdh-sha2-nistp256",
            "curve25519-sha256", "curve25519-sha256@libssh.org",
            "diffie-hellman-group18-sha512", "diffie-hellman-group16-sha512",
            "diffie-hellman-group14-sha256", "diffie-hellman-group-exchange-sha256",
            "diffie-hellman-group14-sha1", "diffie-hellman-group1-sha1",
            "diffie-hellman-group-exchange-sha1",
            "ext-info-c", "kex-strict-c-v00@openssh.com",
        ]
        let offered = SSHAlgorithms.preference(
            supported: SSHAlgorithms.inKeyExchangeOrder(libssh2Master),
            legacy: SSHAlgorithms.legacyKeyExchanges, allowLegacy: false
        )
        XCTAssertEqual(offered, [
            "mlkem768x25519-sha256",
            "curve25519-sha256", "curve25519-sha256@libssh.org",
            "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521",
            "diffie-hellman-group-exchange-sha256",
            "diffie-hellman-group16-sha512", "diffie-hellman-group18-sha512",
            "diffie-hellman-group14-sha256",
            "ext-info-c", "kex-strict-c-v00@openssh.com",
        ])
    }

    /// The reason this libssh2 is here.
    func testThisBuildHasThePostQuantumExchange() {
        let supported = SSHAlgorithms.supportedByThisBuild(.keyExchange)
        print("KEX SUPPORTED: \(supported)")
        XCTAssertTrue(supported.contains("mlkem768x25519-sha256"), "\(supported)")
    }

    /// The strings in Android's `SshManager.applyLegacyCiphers`, copied as they
    /// are there.
    func testTheLegacySetsAreAndroids() {
        XCTAssertEqual(SSHAlgorithms.legacyCiphers, Set("aes128-cbc,aes192-cbc,aes256-cbc,3des-cbc".split(separator: ",").map(String.init)))
        XCTAssertEqual(
            SSHAlgorithms.legacyKeyExchanges,
            Set("diffie-hellman-group14-sha1,diffie-hellman-group-exchange-sha1,diffie-hellman-group1-sha1".split(separator: ",").map(String.init))
        )
        XCTAssertEqual(SSHAlgorithms.legacyHostKeys, ["ssh-dss"])
    }

    func testByDefaultNoCBCCipherIsOffered() {
        let offered = SSHAlgorithms.preference(supported: libssh2Ciphers, legacy: SSHAlgorithms.legacyCiphers, allowLegacy: false)
        XCTAssertEqual(offered, [
            "chacha20-poly1305@openssh.com",
            "aes256-gcm@openssh.com", "aes128-gcm@openssh.com",
            "aes256-ctr", "aes192-ctr", "aes128-ctr",
        ])
    }

    /// The four Android adds, at the back and in libssh2's order — and nothing
    /// Android does not have.
    func testTheLegacyOptionAddsExactlyAndroidsCiphers() {
        let offered = SSHAlgorithms.preference(supported: libssh2Ciphers, legacy: SSHAlgorithms.legacyCiphers, allowLegacy: true)
        XCTAssertEqual(Array(offered.suffix(4)), ["aes256-cbc", "aes192-cbc", "aes128-cbc", "3des-cbc"])
        for name in ["blowfish-cbc", "cast128-cbc", "arcfour", "arcfour128", "rijndael-cbc@lysator.liu.se"] {
            XCTAssertFalse(offered.contains(name), "\(name) is offered with the legacy option")
        }
    }

    /// `ssh-rsa` and its certificate were offered — the certificate even without
    /// the option. Android's JSch offers neither.
    func testSHA1RSAHostKeysAreNeverOffered() {
        for allowLegacy in [false, true] {
            let offered = SSHAlgorithms.preference(supported: libssh2HostKeys, legacy: SSHAlgorithms.legacyHostKeys, allowLegacy: allowLegacy)
            XCTAssertFalse(offered.contains("ssh-rsa"), "allowLegacy = \(allowLegacy)")
            XCTAssertFalse(offered.contains("ssh-rsa-cert-v01@openssh.com"), "allowLegacy = \(allowLegacy)")
            XCTAssertTrue(offered.contains("rsa-sha2-256"), "RSA keys must still work, signed with SHA-2")
        }
    }

    /// This build has DSA, and it is offered only with the option — the
    /// Android rule.
    func testDSAIsLegacyOnly() {
        for allowLegacy in [false, true] {
            let offered = SSHAlgorithms.preference(supported: libssh2HostKeys, legacy: SSHAlgorithms.legacyHostKeys, allowLegacy: allowLegacy)
            XCTAssertEqual(offered.contains("ssh-dss"), allowLegacy)
        }
    }

    /// The lists above are what the shipped libssh2 really reports. If an update
    /// changes them, this fails — which is the moment to decide where each new
    /// name belongs, rather than having it offered by default without anyone
    /// choosing to.
    func testTheFixturesAreWhatThisBuildReports() {
        XCTAssertEqual(SSHAlgorithms.supportedByThisBuild(.cipher), libssh2Ciphers)
        XCTAssertEqual(SSHAlgorithms.supportedByThisBuild(.hostKey), libssh2HostKeys)
    }

    /// Every name the lists mention exists in this build, so none of them is a
    /// typo that silently filters nothing. With 1.11.1 `ssh-dss` was the one
    /// absence; this build has it.
    func testEveryLegacyNameIsOneLibssh2Knows() {
        let known = Set(SSHAlgorithms.supportedByThisBuild(.cipher))
            .union(SSHAlgorithms.supportedByThisBuild(.hostKey))
            .union(SSHAlgorithms.supportedByThisBuild(.keyExchange))
        let legacy = SSHAlgorithms.legacyCiphers.union(SSHAlgorithms.legacyKeyExchanges).union(SSHAlgorithms.legacyHostKeys)
        XCTAssertEqual(legacy.subtracting(known), [])
    }

    func testTheNeverOfferedAndLegacySetsDoNotOverlap() {
        let legacy = SSHAlgorithms.legacyCiphers.union(SSHAlgorithms.legacyKeyExchanges).union(SSHAlgorithms.legacyHostKeys)
        XCTAssertTrue(legacy.isDisjoint(with: SSHAlgorithms.neverOffered))
    }
}
