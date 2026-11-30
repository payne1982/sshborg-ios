// SPDX-License-Identifier: GPL-3.0-or-later

import Network
import XCTest

@testable import SSHBorg

/// Exercises local port forwarding against a real server.
///
/// The rule points at the server's own SSH port, so a full SSH session can be
/// opened *through* the forward. That proves the tunnel carries a real protocol
/// in both directions, which reading a banner would not.
final class PortForwardingIntegrationTests: XCTestCase {

    private typealias Target = SSHTestCredentials.Target

    private func target() throws -> Target {
        guard let target = SSHTestCredentials.target() else {
            throw XCTSkip(SSHTestCredentials.skipReason)
        }
        return target
    }

    private func params(_ target: Target) -> SSHConnectionParams {
        var params = SSHConnectionParams(
            hostname: target.host,
            port: target.port,
            username: target.username,
            auth: .password(target.password)
        )
        params.hostKeyPolicy = .acceptOnce
        params.connectTimeout = 15
        return params
    }

    /// A high port unlikely to be taken, different per test run.
    private func ephemeralPort() -> Int {
        Int.random(in: 42_000...52_000)
    }

    func testForwardCarriesAFullSSHSession() async throws {
        let target = try target()
        let localPort = ephemeralPort()

        let rule = PortForwarding(
            bindAddress: "127.0.0.1",
            bindPort: localPort,
            targetHost: "127.0.0.1",
            targetPort: target.port
        )

        let forwarder = try await PortForwarder.start([rule], params: params(target))
        defer { forwarder.stop() }

        // Give the listener a moment to reach .ready.
        try await Task.sleep(nanoseconds: 500_000_000)

        let listening = forwarder.status.first { $0.rule.bindPort == localPort }
        XCTAssertEqual(listening?.isListening, true, "listener did not start: \(listening?.failure ?? "no reason given")")

        // Now connect to the local end of the tunnel as if it were the server.
        var throughTunnel = params(target)
        throughTunnel.hostname = "127.0.0.1"
        throughTunnel.port = localPort

        let session = try await SSHSession.connect(throughTunnel)
        defer { session.disconnect() }

        let channel = try await session.openShell(columns: 80, rows: 24)
        defer { channel.close() }

        // Split by empty quotes in what is typed, so the echo of the command
        // line reads `FORWARD''ED_x` and only the shell's own output contains
        // the marker. Counting occurrences instead is not safe: a PTY echoes
        // the line and the shell redraws it, so the marker can appear twice
        // before the command has run — which is exactly how the agent
        // forwarding tests came to read the prompt instead of the output.
        let id = UUID().uuidString.prefix(8)
        let marker = "FORWARDED_\(id)"
        channel.send(Data("echo FORWARD''ED_\(id)\n".utf8))

        var output = ""
        let collector = Task { () -> String in
            var text = ""
            for await chunk in channel.output {
                text += String(decoding: chunk, as: UTF8.self)
                if text.contains(marker) { return text }
            }
            return text
        }
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 30_000_000_000)
            collector.cancel()
        }
        output = await collector.value
        watchdog.cancel()

        XCTAssertTrue(output.contains(marker), "nothing came back through the forwarded port:\n\(output)")
    }

    /// Several rules must all come up, not just the first.
    func testSeveralRulesListenAtOnce() async throws {
        let target = try target()
        let first = ephemeralPort()
        let second = first + 1

        let rules = [first, second].map {
            PortForwarding(bindAddress: "127.0.0.1", bindPort: $0, targetHost: "127.0.0.1", targetPort: target.port)
        }

        let forwarder = try await PortForwarder.start(rules, params: params(target))
        defer { forwarder.stop() }

        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(forwarder.status.filter(\.isListening).count, 2)
    }

    /// A port an app may not bind must be reported, not silently dropped: the
    /// user needs to know the rule is not in effect.
    func testPrivilegedPortIsReportedAsFailed() async throws {
        let target = try target()
        let rule = PortForwarding(
            bindAddress: "127.0.0.1",
            bindPort: 80, // below 1024, refused to an unprivileged process
            targetHost: "127.0.0.1",
            targetPort: target.port
        )

        let forwarder = try await PortForwarder.start([rule], params: params(target))
        defer { forwarder.stop() }

        try await Task.sleep(nanoseconds: 1_000_000_000)

        let status = try XCTUnwrap(forwarder.status.first)
        XCTAssertFalse(status.isListening, "port 80 should not have been bound")
    }

    func testStopReleasesTheListeners() async throws {
        let target = try target()
        let localPort = ephemeralPort()
        let rule = PortForwarding(
            bindAddress: "127.0.0.1",
            bindPort: localPort,
            targetHost: "127.0.0.1",
            targetPort: target.port
        )

        let forwarder = try await PortForwarder.start([rule], params: params(target))
        try await Task.sleep(nanoseconds: 500_000_000)
        forwarder.stop()
        try await Task.sleep(nanoseconds: 500_000_000)

        // Binding the same port again is the real proof it was released.
        let second = try await PortForwarder.start([rule], params: params(target))
        defer { second.stop() }
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(second.status.first?.isListening, true, "the port was not released by stop()")
    }

    // MARK: - -R

    /// The whole round, with nothing but the app's own two directions: the
    /// test talks to a `-L` port here, which the server carries to the port it
    /// is listening on for a `-R` rule, which comes back to an echo server on
    /// this device. What is sent must come back, so both directions carry
    /// bytes both ways.
    func testARemoteRuleBringsTheServersConnectionsBackHere() async throws {
        let target = try target()
        let echo = try EchoServer()
        defer { echo.stop() }
        let echoPort = try await echo.port()

        let serverPort = ephemeralPort()
        let remote = PortForwarding(
            bindAddress: nil, bindPort: serverPort,
            targetHost: "127.0.0.1", targetPort: echoPort,
            direction: .remote
        )
        let back = try await PortForwarder.start([remote], params: params(target))
        defer { back.stop() }
        try await waitUntilListening(back)

        let localPort = ephemeralPort()
        let local = PortForwarding(
            bindAddress: "127.0.0.1", bindPort: localPort,
            targetHost: "127.0.0.1", targetPort: serverPort
        )
        let there = try await PortForwarder.start([local], params: params(target))
        defer { there.stop() }
        try await waitUntilListening(there)

        let marker = "ROUND_\(UUID().uuidString.prefix(8))"
        let answer = try await Self.exchange(Data(marker.utf8), withPort: localPort)

        XCTAssertEqual(String(decoding: answer, as: UTF8.self), marker)
    }

    /// A port the server will not give us is that rule's failure, reported,
    /// and nobody else's.
    func testARemoteRuleTheServerRefusesIsReportedAndTheOthersStillOpen() async throws {
        let target = try target()
        let refused = PortForwarding(
            bindAddress: nil, bindPort: 22, // sshd already holds it
            targetHost: "127.0.0.1", targetPort: 1,
            direction: .remote
        )
        let fine = PortForwarding(
            bindAddress: "127.0.0.1", bindPort: ephemeralPort(),
            targetHost: "127.0.0.1", targetPort: target.port
        )

        let forwarder = try await PortForwarder.start([refused, fine], params: params(target))
        defer { forwarder.stop() }

        let deadline = Date().addingTimeInterval(15)
        var statuses: [PortForwarder.Status] = []
        while Date() < deadline {
            statuses = forwarder.status
            if statuses.contains(where: { $0.rule == refused && $0.failure != nil }) { break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        let refusal = try XCTUnwrap(statuses.first { $0.rule == refused })
        XCTAssertFalse(refusal.isListening)
        XCTAssertNotNil(refusal.failure, "a refused -R rule was not reported")
        XCTAssertEqual(statuses.first { $0.rule == fine }?.isListening, true)
    }

    private func waitUntilListening(
        _ forwarder: PortForwarder,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if forwarder.status.allSatisfy(\.isListening), !forwarder.status.isEmpty { return }
            if let failure = forwarder.status.compactMap(\.failure).first {
                return XCTFail("a rule failed: \(failure)", file: file, line: line)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("the rules never came up: \(forwarder.status)", file: file, line: line)
    }

    /// Connects, sends `data`, and returns what comes back once that many
    /// bytes have.
    private static func exchange(_ data: Data, withPort port: Int) async throws -> Data {
        let connection = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp
        )
        let queue = DispatchQueue(label: "test.exchange")
        connection.start(queue: queue)
        defer { connection.cancel() }

        connection.send(content: data, completion: .contentProcessed { _ in })

        var received = Data()
        let deadline = Date().addingTimeInterval(20)
        while received.count < data.count, Date() < deadline {
            let chunk: Data? = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, done, error in
                    if let error { return continuation.resume(throwing: error) }
                    continuation.resume(returning: (chunk?.isEmpty ?? true) && done ? nil : chunk)
                }
            }
            guard let chunk else { break }
            received.append(chunk)
        }
        return received
    }
}

/// Sends back whatever it is sent. Stands for a service on the phone's side of
/// a `-R` rule.
private final class EchoServer: @unchecked Sendable {

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.echo")

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            Self.echo(connection)
        }
        listener.start(queue: queue)
    }

    func port() async throws -> Int {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let port = listener.port, port.rawValue != 0 { return Int(port.rawValue) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw XCTSkip("the echo server never got a port")
    }

    func stop() {
        listener.cancel()
    }

    private static func echo(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
            if let data, !data.isEmpty {
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
            if done || error != nil {
                connection.cancel()
            } else {
                echo(connection)
            }
        }
    }
}
