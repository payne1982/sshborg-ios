// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

@testable import SSHBorg

/// A first connection to a host asks two questions in a row, and each answer
/// costs a connection. What this pins is their order, and that answering one
/// does not throw away the answer to the other.
///
/// The order changed on 19/10/2026, with the server's banner. It used to be the
/// password first and the host key second, and the problem then was the one this
/// file was opened for: trusting the key called `connect(acceptHostKey:)`, which
/// carries no password, so the attempt fell back to "nothing to authenticate
/// with" and returned to the password prompt — indistinguishable from a rejected
/// password, and reported as exactly that.
///
/// Now the key comes first, because the password is asked for by the server from
/// inside the connection — the only moment its banner exists — and nothing is
/// sent to a server whose key has not been accepted. The carry runs the other
/// way with it: the accepted key has to survive the password prompt, or the
/// second attempt arrives at an unknown key and asks about the same fingerprint
/// again. The key is only written down once a session is up.
///
/// Needs a real server whose key is *not* already pinned, which is why it lives
/// with the integration tests and skips with them.
@MainActor
final class FirstConnectionQuestionsTests: XCTestCase {

    private var database: AppDatabase!
    private var hosts: HostRepository!
    private var keys: SSHKeyRepository!
    private var target: SSHTestCredentials.Target!

    override func setUpWithError() throws {
        guard let target = SSHTestCredentials.target() else {
            throw XCTSkip(SSHTestCredentials.skipReason)
        }
        self.target = target
        database = try AppDatabase.makeInMemory()
        hosts = HostRepository(database)
        keys = SSHKeyRepository(database)
    }

    /// The host is stored with no password and no key, so the server has to ask
    /// — and with no `knownHostsEntry`, so the key is asked about too.
    private func makeSession() async throws -> TerminalSession {
        var host = Host(
            label: "unpinned",
            hostname: target.host,
            username: target.username
        )
        host.port = target.port
        let saved = try await hosts.save(host)
        return TerminalSession(host: saved, hosts: hosts, keys: keys)
    }

    func testTheKeyIsAskedFirstAndStaysAcceptedAcrossThePasswordPrompt() async throws {
        let session = try await makeSession()

        await session.connect()
        guard case .needsHostKeyApproval = session.phase else {
            return XCTFail("expected the host key prompt first, got \(session.phase)")
        }

        // Trusting it gets as far as authentication, where the server asks.
        await session.connect(acceptHostKey: true)
        guard case .needsPassword = session.phase else {
            return XCTFail("expected the password prompt second, got \(session.phase)")
        }

        // The whole point: no key is accepted here, because the password panel
        // has none to accept — and the key is still not stored, since no session
        // has come up yet.
        await session.connect(password: target.password)

        if case .needsHostKeyApproval = session.phase {
            XCTFail("the key accepted a moment ago was thrown away by the password prompt")
        }
        guard case .connected = session.phase else {
            return XCTFail("expected a connected session, got \(session.phase)")
        }

        session.disconnect()
    }

    /// A host whose only stored key is of another algorithm is asked about as
    /// a new key, not shown the red "changed" panel — `ssh`'s and Android's
    /// reading. After accepting, both lines are kept: the stored one says
    /// nothing false about the other algorithm.
    func testAKeyOfAnotherAlgorithmIsANewQuestionAndBothAreKept() async throws {
        var probeParams = SSHConnectionParams(
            hostname: target.host, port: target.port, username: target.username, auth: .password(target.password)
        )
        probeParams.hostKeyPolicy = .acceptOnce
        let probe = try await SSHSession.connect(probeParams)
        let presented = probe.hostKey.algorithm
        probe.disconnect()

        let marker = KnownHostsLine.marker(host: target.host, port: target.port)
        let otherLine = presented == "ssh-ed25519"
            ? "\(marker) ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBA=="
            : "\(marker) ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHRoZSBvdGhlciBhbGdvcml0aG0ncyBrZXkhISE="
        var host = Host(label: "two keys", hostname: target.host, username: target.username)
        host.port = target.port
        host.knownHostsEntry = otherLine
        let saved = try await hosts.save(host)

        let session = TerminalSession(host: saved, hosts: hosts, keys: keys)
        await session.connect()
        guard case .needsHostKeyApproval(let info, let isChange) = session.phase else {
            return XCTFail("a key nothing was stored for was not asked about: \(session.phase)")
        }
        XCTAssertFalse(isChange, "a key of another algorithm was shown as a changed key")
        XCTAssertEqual(info.algorithm, presented)

        await session.connect(acceptHostKey: true)
        if case .needsPassword = session.phase { await session.connect(password: target.password) }
        guard case .connected = session.phase else {
            return XCTFail("accepting the new key did not connect: \(session.phase)")
        }
        session.disconnect()

        let entry = try await hosts.fetch(id: saved.id!)?.knownHostsEntry ?? ""
        XCTAssertTrue(entry.contains(otherLine), "the other algorithm's line was dropped: \(entry)")
        XCTAssertTrue(entry.contains(info.knownHostsLine), "the accepted key was not stored: \(entry)")
    }

    /// A key that has changed, accepted, **replaces** the old one: the next
    /// connection asks nothing.
    ///
    /// It used to connect once and leave the old key stored, so every later
    /// connection found the old key, was presented the new one, and asked the same
    /// question again — and Android, on 29/10/2026, still does. The stored key
    /// here is the right machine with a key it does not have, which is what a
    /// rebuilt server looks like from this side.
    func testAcceptingAChangedKeyReplacesTheOldOne() async throws {
        var host = Host(label: "rebuilt", hostname: target.host, username: target.username)
        host.port = target.port
        let marker = KnownHostsLine.marker(host: target.host, port: target.port)
        // The key before the rebuild: the algorithm the server presents, with
        // a key it does not have. The same algorithm, because a key of another
        // one is a new identity rather than a changed one, and is asked about
        // as new — `KnownHostsLine.verdict`.
        var probeParams = SSHConnectionParams(
            hostname: target.host, port: target.port, username: target.username, auth: .password(target.password)
        )
        probeParams.hostKeyPolicy = .acceptOnce
        let probe = try await SSHSession.connect(probeParams)
        var before = try XCTUnwrap(Data(base64Encoded: probe.hostKey.base64Key))
        before[before.count - 1] ^= 0xFF
        host.knownHostsEntry = "\(marker) \(probe.hostKey.algorithm) \(before.base64EncodedString())"
        probe.disconnect()
        let saved = try await hosts.save(host)

        let first = TerminalSession(host: saved, hosts: hosts, keys: keys)
        await first.connect()
        guard case .needsHostKeyApproval(let info, let isChange) = first.phase else {
            return XCTFail("a changed key was not asked about: \(first.phase)")
        }
        XCTAssertTrue(isChange, "a changed key was presented as a new one")

        await first.connect(acceptHostKey: true)
        if case .needsPassword = first.phase { await first.connect(password: target.password) }
        guard case .connected = first.phase else {
            return XCTFail("accepting the changed key did not connect: \(first.phase)")
        }
        first.disconnect()

        let stored = try await hosts.fetch(id: saved.id!)
        let entry = stored?.knownHostsEntry ?? ""
        XCTAssertTrue(
            KnownHostsLine.matches(storedLine: entry, algorithm: info.algorithm, base64Key: info.base64Key),
            "the accepted key was not stored: \(entry)"
        )
        // Contained, not equal, as a line for another algorithm would be kept
        // beside the accepted one, as Android's `KnownHosts.replacing` keeps it —
        // accepting one key says nothing about the others.
        XCTAssertTrue(entry.contains(info.knownHostsLine), entry)

        // And the next connection is not asked again.
        let second = TerminalSession(host: try XCTUnwrap(stored), hosts: hosts, keys: keys)
        await second.connect(password: target.password)
        if case .needsHostKeyApproval = second.phase {
            XCTFail("the key accepted a moment ago was asked about again")
        }
        guard case .connected = second.phase else {
            return XCTFail("the second connection did not come up: \(second.phase)")
        }
        second.disconnect()
    }

    /// The **same tab**, reconnecting, is not asked again — for a key trusted the
    /// first time, and for a changed key accepted in its place.
    ///
    /// The tab used to keep the row it was opened with, so a reconnect was
    /// checked against the key that row held: none, which asked again about the
    /// key trusted a minute before; or the old one, which asked about the
    /// accepted key as a change — and would still have trusted the old key had it
    /// come back. The test above opens a second tab, which reads the row afresh,
    /// so it could not see this. Found by an audit on 30/10/2026.
    func testTheSameTabReconnectsWithTheKeyItAccepted() async throws {
        let marker = KnownHostsLine.marker(host: target.host, port: target.port)
        let stale = "\(marker) ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHRoZSBrZXkgYmVmb3JlIHRoZSByZWJ1aWxkISEh"

        for (label, pinned) in [("new", nil), ("changed", stale)] as [(String, String?)] {
            var host = Host(label: label, hostname: target.host, username: target.username)
            host.port = target.port
            host.knownHostsEntry = pinned
            let tab = TerminalSession(host: try await hosts.save(host), hosts: hosts, keys: keys)

            await tab.connect()
            guard case .needsHostKeyApproval = tab.phase else {
                return XCTFail("\(label): the key was not asked about: \(tab.phase)")
            }
            await tab.connect(acceptHostKey: true)
            if case .needsPassword = tab.phase { await tab.connect(password: target.password) }
            guard case .connected = tab.phase else {
                return XCTFail("\(label): accepting the key did not connect: \(tab.phase)")
            }
            tab.disconnect()

            await tab.connect(password: target.password)
            if case .needsHostKeyApproval = tab.phase {
                XCTFail("\(label): the same tab asked again about the key it had accepted")
            }
            guard case .connected = tab.phase else {
                return XCTFail("\(label): the reconnect did not come up: \(tab.phase)")
            }
            tab.disconnect()
        }
    }

    /// The file browser, the same way.
    func testTheSameFileBrowserReconnectsWithTheKeyItAccepted() async throws {
        var host = Host(label: "files", hostname: target.host, username: target.username)
        host.port = target.port
        let files = SFTPModel(host: try await hosts.save(host), hosts: hosts, keys: keys)

        await files.connect()
        guard case .needsHostKeyApproval = files.phase else {
            return XCTFail("the key was not asked about: \(files.phase)")
        }
        await files.connect(acceptHostKey: true)
        if case .needsPassword = files.phase { await files.connect(password: target.password) }
        guard case .browsing = files.phase else {
            return XCTFail("accepting the key did not connect: \(files.phase)")
        }
        files.disconnect()

        await files.connect(password: target.password)
        if case .needsHostKeyApproval = files.phase {
            XCTFail("the same file browser asked again about the key it had accepted")
        }
        guard case .browsing = files.phase else {
            return XCTFail("the reconnect did not come up: \(files.phase)")
        }
        files.disconnect()
    }
}
