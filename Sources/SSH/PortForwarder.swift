// SPDX-License-Identifier: GPL-3.0-or-later

import CSSH2
import Foundation
import Network

/// Port forwarding: the `-L` and `-R` of the command line.
///
/// `-L` listens on the device and tunnels whatever connects to it out through
/// the SSH session, so `localhost:8080` on the phone reaches a service that is
/// only visible from the server. `-R` is the other way round: the server
/// listens, and what connects there is dialled from the phone — a machine on
/// the phone's network, reached from the server. Android's `573a45c`.
///
/// Each rule answers for itself. One that cannot listen is recorded as failed
/// and the others, and the terminal, carry on: a tunnel that does not open
/// must not take the connection with it.
///
/// It runs on a connection of its own rather than sharing the terminal's. The
/// terminal's session goes non-blocking once a shell is open and its read pump
/// backs off to a quarter of a second when idle; a forwarded connection would
/// inherit that latency, which is fine for a keystroke and not fine for a
/// database. Android attaches forwarding to the shell session instead, so a
/// server's logs will show one more connection here than there.
final class PortForwarder: @unchecked Sendable {

    /// What a caller can observe about one rule.
    struct Status: Identifiable, Equatable {
        let rule: PortForwarding
        var isListening: Bool
        var failure: String?

        var id: String { rule.spec }
    }

    private let session: SSHSession
    private let queue: DispatchQueue
    private var listeners: [NWListener] = []
    /// The loops waiting on the server's listeners, one per `-R` rule. The
    /// listeners themselves go with the session.
    private var remoteLoops: [Task<Void, Never>] = []
    private var statuses: [Status] = []
    private let lock = NSLock()

    private init(session: SSHSession, queue: DispatchQueue) {
        self.session = session
        self.queue = queue
    }

    /// Opens its own connection and starts listening for every rule.
    static func start(_ rules: [PortForwarding], params: SSHConnectionParams) async throws -> PortForwarder {
        let session = try await SSHSession.connect(params)

        // Everything past the handshake is driven from the listener callbacks,
        // which must never block waiting for the network.
        try await session.withRawSession { raw in
            libssh2_session_set_blocking(raw, 0)
        }

        let forwarder = PortForwarder(
            session: session,
            queue: DispatchQueue(label: "com.sshborg.forward.\(params.hostname)")
        )
        for rule in rules {
            forwarder.listen(rule)
        }
        return forwarder
    }

    var status: [Status] {
        lock.lock()
        defer { lock.unlock() }
        return statuses
    }

    // MARK: - Listening

    private func listen(_ rule: PortForwarding) {
        switch rule.direction {
        case .local: listenHere(rule)
        case .remote: listenThere(rule)
        }
    }

    /// `-L`: a listener on the phone.
    private func listenHere(_ rule: PortForwarding) {
        var status = Status(rule: rule, isListening: false, failure: nil)

        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: rule.bindPort)), rule.bindPort > 0 else {
            status.failure = "\(rule.bindPort) is not a usable port."
            record(status)
            return
        }

        // No address is loopback, never every interface. `*` is how ssh
        // writes "all of them", and it is taken here as it is there.
        let address = rule.bindAddress ?? "127.0.0.1"

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        // Binding to a specific address is what "bindAddress" means; without
        // this a rule for 127.0.0.1 would also accept from the network.
        //
        // The port goes in exactly one place. Setting requiredLocalEndpoint
        // *and* passing `on:` states it twice and Network rejects the pair with
        // EINVAL, which is what the first run of these tests produced.
        let bindsToOneAddress = address != "0.0.0.0" && address != "*" && !address.isEmpty
        if bindsToOneAddress {
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(address),
                port: port
            )
        }

        let listener: NWListener
        do {
            listener = bindsToOneAddress
                ? try NWListener(using: parameters)
                : try NWListener(using: parameters, on: port)
        } catch {
            // The usual cause is a port already taken, or one below 1024 that
            // an unprivileged app may not bind.
            status.failure = error.localizedDescription
            record(status)
            return
        }

        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.record(Status(rule: rule, isListening: true, failure: nil))
            case .failed(let error):
                self?.record(Status(rule: rule, isListening: false, failure: error.localizedDescription))
            case .cancelled:
                self?.record(Status(rule: rule, isListening: false, failure: nil))
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, for: rule)
        }

        listener.start(queue: queue)
        listeners.append(listener)
        record(status)
    }

    private func record(_ status: Status) {
        lock.lock()
        defer { lock.unlock() }

        if let index = statuses.firstIndex(where: { $0.id == status.id }) {
            statuses[index] = status
        } else {
            statuses.append(status)
        }
    }

    // MARK: - Forwarding one connection

    private func accept(_ connection: NWConnection, for rule: PortForwarding) {
        connection.start(queue: queue)

        Task { [session, queue] in
            do {
                // On a non-blocking session, opening a channel returns NULL with
                // EAGAIN until the exchange completes — it is not a refusal, and
                // treating it as one closed every forwarded connection before a
                // single byte moved.
                let channel = try await Self.openChannel(
                    on: session,
                    to: rule.targetHost,
                    port: rule.targetPort
                )

                ForwardedConnection(
                    connection: connection,
                    channel: channel,
                    session: session,
                    queue: queue
                ).run()
            } catch {
                // Nothing useful to tell the app: the peer simply sees the
                // connection close, which is what it would see if the remote
                // service were down.
                connection.cancel()
            }
        }
    }

    /// Opens a `direct-tcpip` channel, retrying while libssh2 reports EAGAIN.
    private static func openChannel(
        on session: SSHSession,
        to host: String,
        port: Int,
        timeout: TimeInterval = 10
    ) async throws -> ForwardedChannel {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            let outcome = try await session.withRawSession { raw -> ForwardedChannel? in
                if let channel = host.withCString({ target in
                    libssh2_channel_direct_tcpip_ex(raw, target, Int32(port), "127.0.0.1", 0)
                }) {
                    return ForwardedChannel(pointer: channel)
                }
                // Only EAGAIN is worth another attempt; a refusal is final.
                guard libssh2_session_last_errno(raw) == LIBSSH2_ERROR_EAGAIN else {
                    throw SSHError.fromSession(
                        raw,
                        fallback: "the server refused a tunnel to \(host):\(port)"
                    )
                }
                return nil
            }

            if let outcome { return outcome }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        throw SSHError.timedOut
    }

    // MARK: - The other way round

    /// `-R`: asks the server to listen, then waits for what arrives there.
    private func listenThere(_ rule: PortForwarding) {
        record(Status(rule: rule, isListening: false, failure: nil))

        let loop = Task { [weak self, session] in
            let listener: ServerListener
            do {
                listener = try await Self.openServerListener(on: session, for: rule)
            } catch {
                self?.record(Status(rule: rule, isListening: false, failure: error.localizedDescription))
                return
            }
            self?.record(Status(rule: rule, isListening: true, failure: nil))
            await self?.acceptFromServer(listener, for: rule)
        }

        lock.lock()
        remoteLoops.append(loop)
        lock.unlock()
    }

    /// What libssh2 sends as the address to listen on. A rule naming none is
    /// `localhost`, which is also what OpenSSH's client sends: libssh2 left to
    /// itself would send `0.0.0.0` and ask for every interface. `*` is the
    /// empty string, OpenSSH's way of asking for all of them — and whether the
    /// server grants it is its own `GatewayPorts`, not our decision.
    static func serverBindAddress(for rule: PortForwarding) -> String {
        switch rule.bindAddress {
        case nil: "localhost"
        case "*"?, ""?: ""
        case let address?: address
        }
    }

    private static func openServerListener(
        on session: SSHSession,
        for rule: PortForwarding,
        timeout: TimeInterval = 10
    ) async throws -> ServerListener {
        let address = serverBindAddress(for: rule)
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            let outcome = try await session.withRawSession { raw -> ServerListener? in
                var bound: Int32 = 0
                if let listener = address.withCString({ host in
                    libssh2_channel_forward_listen_ex(raw, host, Int32(rule.bindPort), &bound, 16)
                }) {
                    return ServerListener(pointer: listener)
                }
                guard libssh2_session_last_errno(raw) == LIBSSH2_ERROR_EAGAIN else {
                    throw SSHError.fromSession(
                        raw,
                        fallback: "the server would not listen on port \(rule.bindPort)"
                    )
                }
                return nil
            }

            if let outcome { return outcome }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        throw SSHError.timedOut
    }

    /// Polls for connections the server accepted, since libssh2 has nothing to
    /// wake us with. Quickly just after one, backing off to a quarter of a
    /// second while nothing comes — a new connection waiting that long is
    /// unnoticeable, a loop spinning on an idle session is not.
    private func acceptFromServer(_ listener: ServerListener, for rule: PortForwarding) async {
        let quickest: UInt64 = 10_000_000
        let slowest: UInt64 = 250_000_000
        var delay = quickest

        while !Task.isCancelled {
            let accepted: ForwardedChannel?
            do {
                accepted = try await session.withRawSession { raw -> ForwardedChannel? in
                    if let channel = libssh2_channel_forward_accept(listener.pointer) {
                        return ForwardedChannel(pointer: channel)
                    }
                    guard libssh2_session_last_errno(raw) == LIBSSH2_ERROR_EAGAIN else {
                        throw SSHError.fromSession(raw, fallback: "the server stopped listening")
                    }
                    return nil
                }
            } catch {
                // The session has gone, or the server dropped the listener.
                // Stopping is not a failure to report.
                let failure = Task.isCancelled ? nil : error.localizedDescription
                record(Status(rule: rule, isListening: false, failure: failure))
                return
            }

            guard let accepted else {
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, slowest)
                continue
            }
            delay = quickest
            dial(rule, carrying: accepted)
        }
    }

    /// Connects from the phone to the rule's target and pumps the channel the
    /// server handed us through it. A target that refuses simply closes the
    /// channel, which is what the far end would see if the service were down.
    private func dial(_ rule: PortForwarding, carrying channel: ForwardedChannel) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: rule.targetPort)), rule.targetPort > 0 else {
            Task { [session] in
                try? await session.withRawSession { _ in
                    libssh2_channel_close(channel.pointer)
                    libssh2_channel_free(channel.pointer)
                }
            }
            return
        }

        let connection = NWConnection(host: NWEndpoint.Host(rule.targetHost), port: port, using: .tcp)
        connection.start(queue: queue)
        ForwardedConnection(connection: connection, channel: channel, session: session, queue: queue).run()
    }

    // MARK: - Teardown

    func stop() {
        listeners.forEach { $0.cancel() }
        listeners.removeAll()

        lock.lock()
        let loops = remoteLoops
        remoteLoops.removeAll()
        lock.unlock()
        loops.forEach { $0.cancel() }

        // The server's listeners go with the session: `libssh2_session_free`
        // cancels every one still open, on the same queue as everything else.
        session.disconnect()

        lock.lock()
        statuses = statuses.map { Status(rule: $0.rule, isListening: false, failure: $0.failure) }
        lock.unlock()
    }
}

/// The libssh2 channel pointer, boxed so it can cross into `@Sendable` closures.
/// It is only ever touched inside `withRawSession`, which serialises onto the
/// session's queue.
private struct ForwardedChannel: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// A listener the server holds for us, boxed for the same reason as
/// ``ForwardedChannel``. Freed with the session, never on its own.
private struct ServerListener: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// Pumps one accepted connection in both directions until either end closes.
private final class ForwardedConnection: @unchecked Sendable {

    private let connection: NWConnection
    private let channel: ForwardedChannel
    private let session: SSHSession
    private let queue: DispatchQueue
    private var isFinished = false

    init(connection: NWConnection, channel: ForwardedChannel, session: SSHSession, queue: DispatchQueue) {
        self.connection = connection
        self.channel = channel
        self.session = session
        self.queue = queue
    }

    func run() {
        receiveFromLocal()
        pumpFromRemote()
    }

    /// Local app to server.
    private func receiveFromLocal() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                let channel = self.channel
                Task { [self] in
                    try? await self.session.withRawSession { _ in
                        var sent = 0
                        data.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                            while sent < data.count {
                                let written = libssh2_channel_write_ex(
                                    channel.pointer, 0, base + sent, data.count - sent
                                )
                                if written > 0 { sent += written; continue }
                                // EAGAIN here is rare for the sizes involved;
                                // anything else means the tunnel is gone.
                                break
                            }
                        }
                    }
                }
            }

            if isComplete || error != nil {
                finish()
            } else {
                receiveFromLocal()
            }
        }
    }

    /// Server to local app. Polls, because a libssh2 channel has nothing to
    /// wake us with.
    private func pumpFromRemote() {
        let channel = self.channel

        Task { [self] in
            var idleDelay: UInt64 = 5_000_000 // 5ms while busy

            while !self.isFinished {
                let chunk: Data? = try? await self.session.withRawSession { _ -> Data? in
                    var buffer = [UInt8](repeating: 0, count: 32 * 1024)
                    let read = buffer.withUnsafeMutableBytes { raw in
                        libssh2_channel_read_ex(
                            channel.pointer, 0,
                            raw.baseAddress!.assumingMemoryBound(to: CChar.self),
                            raw.count
                        )
                    }
                    if read > 0 { return Data(buffer[0..<Int(read)]) }
                    if read == Int(LIBSSH2_ERROR_EAGAIN) { return Data() }
                    if read == 0 {
                        // Same trap as in SSHShellChannel: zero means "nothing
                        // for this channel just now" as well as EOF, so only
                        // `channel_eof` may end the connection. Empty Data here
                        // means "try again", not "no bytes ever".
                        return libssh2_channel_eof(channel.pointer) == 1 ? nil : Data()
                    }
                    return nil // a real error
                }

                guard let chunk else { break }

                if chunk.isEmpty {
                    // Back off while quiet, but never past 50ms: this carries
                    // interactive traffic, not bulk transfer.
                    try? await Task.sleep(nanoseconds: idleDelay)
                    idleDelay = min(idleDelay * 2, 50_000_000)
                } else {
                    idleDelay = 5_000_000
                    self.connection.send(content: chunk, completion: .contentProcessed { _ in })
                }
            }

            self.finish()
        }
    }

    private func finish() {
        guard !isFinished else { return }
        isFinished = true

        connection.cancel()
        let channel = channel
        Task { [session] in
            try? await session.withRawSession { _ in
                libssh2_channel_close(channel.pointer)
                libssh2_channel_free(channel.pointer)
            }
        }
    }
}
