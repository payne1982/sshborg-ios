// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

@testable import SSHBorg

/// What a connection that never opened is allowed to say about its handshake,
/// and what it must not. Android's `HandshakeTraceTest` (`b49effec`).
final class HandshakeTraceTests: XCTestCase {

    func testAnEmptyTraceAddsNothing() {
        let trace = HandshakeTrace()
        XCTAssertNil(trace.text)
        XCTAssertEqual(trace.appended(to: "refused"), "refused")
    }

    func testItIsCappedAndJoinedUnderTheError() {
        let trace = HandshakeTrace()
        for i in 1...20 { trace.add("line \(i)") }
        trace.add(String(repeating: "x", count: 900))
        let lines = try? XCTUnwrap(trace.text).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines?.first, "──── handshake ────")
        XCTAssertEqual(lines?.count, 1 + HandshakeTrace.maxLines)
        XCTAssertEqual(lines?.last?.count, HandshakeTrace.maxLineLength)
        XCTAssertTrue(trace.appended(to: "boom").hasPrefix("boom\n\n──── handshake ────\n"))

        trace.reset()
        XCTAssertNil(trace.text, "a new attempt showed the last one's negotiation")
    }

    /// Against a real server: what we proposed, what it calls itself, what was
    /// agreed — and nothing naming the host or the user, because the trace is
    /// written to be pasted into a public issue.
    func testARealHandshakeLeavesItsTraceAndNoNames() async throws {
        guard let target = SSHTestCredentials.target() else { throw XCTSkip(SSHTestCredentials.skipReason) }
        var params = SSHConnectionParams(
            hostname: target.host, port: target.port, username: target.username, auth: .password(target.password)
        )
        params.hostKeyPolicy = .acceptOnce
        let session = try await SSHSession.connect(params)
        session.disconnect()

        let text = try XCTUnwrap(params.handshakeTrace.text)
        print("TRACE:\n\(text)")
        XCTAssertTrue(text.contains("client proposal: KEX algorithms: mlkem768x25519-sha256,"), text)
        XCTAssertTrue(text.contains("client proposal: ciphers c2s: "), text)
        XCTAssertTrue(text.contains("Remote version string: SSH-2.0-"), text)
        XCTAssertTrue(text.contains("kex: algorithm: mlkem768x25519-sha256"), text)
        XCTAssertTrue(text.contains("kex: server->client cipher: "), text)
        XCTAssertFalse(text.contains("is not available"), "this build lost its post-quantum exchange:\n\(text)")
        XCTAssertFalse(text.contains(target.host), "the trace names the host")
        XCTAssertFalse(text.contains(target.username), "the trace names the user")
    }

    /// A connection that never reached a server has no trace, so its detail
    /// is the error alone rather than an empty handshake block.
    func testNoServerMeansNoTrace() async throws {
        guard let target = SSHTestCredentials.target() else { throw XCTSkip(SSHTestCredentials.skipReason) }
        // Port 1 refuses at once: no handshake.
        var params = SSHConnectionParams(
            hostname: target.host, port: 1, username: target.username, auth: .password(target.password)
        )
        params.connectTimeout = 5
        do {
            _ = try await SSHSession.connect(params)
            XCTFail("port 1 answered")
        } catch {
            XCTAssertNil(params.handshakeTrace.text, "a connection that never reached a server has a trace")
        }
    }
}
