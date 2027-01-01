// SPDX-License-Identifier: GPL-3.0-or-later

import CSSH2
import Foundation

/// One-time global initialisation. A Swift global `let` is lazy and runs exactly
/// once, which is precisely libssh2's contract for `libssh2_init`.
private let libssh2Bootstrap: Int32 = libssh2_init(0)

/// An authenticated SSH session.
///
/// libssh2 is a blocking C library and a session is not thread-safe, so every
/// call for a given session is funnelled through one private serial queue and
/// the public API is `async` wrappers over it. This is deliberately not an
/// `actor`: blocking a cooperative-pool thread inside an actor would starve
/// Swift concurrency, whereas a dedicated queue is allowed to block.
///
/// Ported from the Android `SshManager`, minus the jump-host chain and port
/// forwarding, which arrive in phase 7.
///
/// `@unchecked Sendable` is accurate rather than a shortcut: every mutable
/// property is only ever touched from `queue`, and the keepalive timer fires on
/// that same queue. The compiler cannot see that invariant, so it is asserted
/// here and must be preserved by anything added later — if you introduce a
/// property, it belongs behind `queue` too.
final class SSHSession: @unchecked Sendable {

    /// The key the server presented, for the caller to persist on first connect.
    let hostKey: HostKeyInfo

    let hostname: String

    /// The address the socket is connected to, numerically, or nil for a session
    /// that travels through a tunnel — where the descriptor is a local pair and
    /// the real peer is the chain's first hop.
    ///
    /// Read once, at connect, and kept: see ``SSHSocket/peerAddress(of:)`` for
    /// what it is for. Mosh is the only caller, and it is only ever used on a
    /// direct session, so the nil case is honest rather than a gap.
    let dialledAddress: String?

    private let queue: DispatchQueue
    private var session: OpaquePointer?
    private var socket: Int32
    private var keepAliveTimer: DispatchSourceTimer?

    /// Weak so that a channel the caller has dropped does not keep living, but
    /// tracked so teardown can stop it before the session handle goes away.
    private weak var shellChannel: SSHShellChannel?

    /// A session channel with nothing running on it, read so that the
    /// connection is. See ``keepReadingWithoutAShell()``.
    private var idleChannel: OpaquePointer?

    /// The tunnel this session travels through, when it is behind jump hosts.
    /// Retained so the whole chain below stays alive, and torn down after it.
    private var tunnel: SSHTunnel?

    /// Serves this session's forwarded agent, when the host asked for one.
    private var agentForwarder: AgentForwarder?

    /// Owns the object in libssh2's abstract pointer. Released only after
    /// `libssh2_session_free`, because a callback can fire until then.
    private var context: Unmanaged<SSHSessionContext>?

    /// Host keys seen for the first time on a hop, for the caller to store.
    /// Empty on a direct connection.
    private(set) var newJumpHostKeys: [JumpHostKey] = []

    /// A hop's key, paired with the host record it came from when there is one.
    struct JumpHostKey: Equatable {
        let hostId: Int64?
        let knownHostsLine: String
    }

    private init(
        session: OpaquePointer,
        socket: Int32,
        hostKey: HostKeyInfo,
        hostname: String,
        dialledAddress: String?,
        queue: DispatchQueue,
        tunnel: SSHTunnel? = nil,
        context: Unmanaged<SSHSessionContext>? = nil,
        agentForwarder: AgentForwarder? = nil
    ) {
        self.session = session
        self.socket = socket
        self.hostKey = hostKey
        self.hostname = hostname
        self.dialledAddress = dialledAddress
        self.queue = queue
        self.tunnel = tunnel
        self.context = context
        self.agentForwarder = agentForwarder
    }

    deinit {
        // Tear down without hopping queues: by deinit nothing else can be using
        // these handles.
        keepAliveTimer?.cancel()
        shellChannel?.teardownOnQueue()
        agentForwarder?.stopOnQueue()
        if let idleChannel { libssh2_channel_free(idleChannel) }
        if let session {
            libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "closing", "")
            libssh2_session_free(session)
        }
        context?.release()
        context = nil
        if socket >= 0 { close(socket) }
        tunnel?.close()
    }

    // MARK: - Connecting

    /// Opens a TCP connection, performs the handshake, checks the host key and
    /// authenticates.
    ///
    /// Throws ``SSHError/unknownHostKey(_:)`` or ``SSHError/hostKeyMismatch(_:)``
    /// *before* sending any credentials, so a rejected key never leaks a
    /// password to the wrong server.
    static func connect(_ params: SSHConnectionParams) async throws -> SSHSession {
        let queue = DispatchQueue(label: "com.sshborg.ssh.\(params.hostname)")
        // A reconnection can reuse the parameters; its trace starts empty, so
        // it never shows the previous attempt's negotiation.
        params.handshakeTrace.reset()

        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try makeChain(params, queue: queue))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Builds the jump-host chain, then the target session at the end of it.
    ///
    /// Every session in the chain shares one queue: a hop is only ever driven
    /// from inside the next session's socket callbacks, so putting them on
    /// separate queues would mean two threads inside libssh2 at once.
    private static func makeChain(_ params: SSHConnectionParams, queue: DispatchQueue) throws -> SSHSession {
        guard !params.jumpHosts.isEmpty else {
            return try makeSession(params, queue: queue, tunnel: nil)
        }

        var tunnel: SSHTunnel?
        var realSocket: Int32 = -1
        var collectedKeys: [JumpHostKey] = []

        // Unwind everything built so far if a later hop fails, rather than
        // leaking a half-built chain of live connections.
        func abandon() {
            tunnel?.close()
            tunnel = nil
        }

        for (index, hop) in params.jumpHosts.enumerated() {
            var hopParams = SSHConnectionParams(
                hostname: hop.host,
                port: hop.port,
                // A hop with no username of its own reuses the target's, which
                // is what an ssh_config ProxyJump does.
                username: hop.username ?? params.username,
                auth: hop.auth ?? params.auth
            )
            // One attempt, one trace: a chain that fails at a hop says so.
            hopParams.handshakeTrace = params.handshakeTrace
            // A key the person approved for this machine during this
            // connection comes first, and must match exactly: it is the answer to
            // a question about *this* hop, and it may be the approval of a key
            // that has changed, which the stored one would refuse.
            //
            // Then a stored key, which must match. Without either, the hop is
            // asked about: its unknown key raises its own question, with its own
            // fingerprint, and the next attempt carries the answer here. It used
            // to inherit "the target was accepted" instead, which meant one yes
            // covered every unpinned machine on the way, whatever they presented.
            let marker = KnownHostsLine.marker(host: hop.host, port: hop.port)
            if let approved = params.approvedHostKeys[marker] {
                hopParams.hostKeyPolicy = .requireMatch(approved)
            } else if let entry = hop.knownHostsEntry, !entry.isEmpty {
                hopParams.hostKeyPolicy = .requireMatch(entry)
            } else {
                hopParams.hostKeyPolicy = params.hostKeyPolicy == .acceptOnce
                    ? .acceptOnce
                    : .promptIfUnknown
            }
            hopParams.allowLegacyCiphers = params.allowLegacyCiphers
            hopParams.connectTimeout = params.connectTimeout

            let hopSession: SSHSession
            do {
                hopSession = try makeSession(hopParams, queue: queue, tunnel: tunnel)
            } catch {
                abandon()
                throw error
            }

            if index == 0 { realSocket = hopSession.socket }

            // Unpinned hops, and a hop whose key the person approved here —
            // which for a pinned hop means a key that *changed*, and was accepted
            // as the new one. Accepting it has to replace the old: otherwise the
            // next connection finds the old key stored, the new one presented,
            // and asks the same question again, which is what it used to do here
            // and still does on Android.
            if hop.knownHostsEntry?.isEmpty ?? true || params.approvedHostKeys[marker] != nil {
                collectedKeys.append(
                    JumpHostKey(hostId: hop.hostId, knownHostsLine: hopSession.hostKey.knownHostsLine)
                )
            }

            // Aim at the next hop, or at the real target after the last one.
            let isLast = index == params.jumpHosts.count - 1
            let nextHost = isLast ? params.hostname : params.jumpHosts[index + 1].host
            let nextPort = isLast ? params.port : params.jumpHosts[index + 1].port

            do {
                guard let raw = hopSession.session else { throw SSHError.notConnected }
                tunnel = try SSHTunnel.open(
                    through: hopSession,
                    raw: raw,
                    to: nextHost,
                    port: nextPort,
                    realSocket: realSocket
                )
            } catch {
                hopSession.disconnect()
                abandon()
                throw error
            }
        }

        do {
            let target = try makeSession(params, queue: queue, tunnel: tunnel)
            target.newJumpHostKeys = collectedKeys
            return target
        } catch {
            abandon()
            throw error
        }
    }

    /// The whole blocking connection sequence. Runs on `queue`.
    private static func makeSession(
        _ params: SSHConnectionParams,
        queue: DispatchQueue,
        tunnel: SSHTunnel?
    ) throws -> SSHSession {
        guard libssh2Bootstrap == 0 else {
            throw SSHError.library(code: libssh2Bootstrap, message: "libssh2_init failed")
        }

        // Behind a tunnel there is no socket of our own: we wait on the real one
        // at the bottom of the chain, which is where tunnelled bytes arrive.
        let ownsSocket = tunnel == nil
        let socket: Int32
        if let tunnel {
            socket = tunnel.realSocket
        } else {
            socket = try SSHSocket.connect(
                host: params.hostname,
                port: params.port,
                timeout: params.connectTimeout,
                preferring: params.addressPreference
            )
        }

        // `libssh2_session_init` is a function-like macro and so is invisible to
        // Swift; the `_ex` form it expands to is the real symbol. The same is
        // true of most of the libssh2 API, hence the `_ex` calls throughout.
        guard let session = libssh2_session_init_ex(nil, nil, nil, nil) else {
            if ownsSocket { close(socket) }
            throw SSHError.library(code: 0, message: "could not allocate session")
        }

        // One context per session, shared by the tunnel and the agent — see
        // ``SSHSessionContext`` for why they cannot each have their own.
        let context = SSHSessionContext.attach(to: session)

        var succeeded = false
        defer {
            if !succeeded {
                libssh2_session_free(session)
                context.release()
                if ownsSocket { close(socket) }
            }
        }

        // Off unless asked for: tracing prints every packet to stderr, which is
        // useful for a day and unacceptable in a shipped build. Enable with
        // SSHBORG_LIBSSH2_TRACE=1 in the test environment.
        if ProcessInfo.processInfo.environment["SSHBORG_LIBSSH2_TRACE"] == "1" {
            libssh2_trace(session, LIBSSH2_TRACE_CONN | LIBSSH2_TRACE_ERROR)
        }

        libssh2_session_set_blocking(session, 1)
        libssh2_session_set_timeout(session, Int(params.connectTimeout * 1000))
        // Must be attached before the handshake: it is the first thing to put
        // bytes on the wire.
        tunnel?.attach(to: session, context: context.takeUnretainedValue())
        SSHAlgorithms.applyPreferences(
            to: session, allowLegacy: params.allowLegacyCiphers, trace: params.handshakeTrace
        )

        let handshake = libssh2_session_handshake(session, socket)
        // Read whatever the handshake got as far as, before a failure frees the
        // session: the server's version line, and what was agreed.
        recordHandshake(of: session, in: params.handshakeTrace)
        guard handshake == 0 else {
            throw SSHError.fromSession(session, fallback: "handshake failed")
        }

        let hostKey = try readHostKey(session: session, host: params.hostname, port: params.port)
        try verify(hostKey: hostKey, policy: params.hostKeyPolicy)
        try authenticate(session: session, params: params, context: context.takeUnretainedValue())

        // Set up after authentication: an agent is only ever asked for anything
        // once a channel exists, and a key that fails to load should not be a
        // reason the connection itself fails.
        let agentForwarder = makeAgentForwarder(
            params: params,
            session: session,
            queue: queue,
            context: context.takeUnretainedValue()
        )

        let sshSession = SSHSession(
            session: session,
            socket: ownsSocket ? socket : -1,
            hostKey: hostKey,
            hostname: params.hostname,
            dialledAddress: ownsSocket ? SSHSocket.peerAddress(of: socket) : nil,
            queue: queue,
            tunnel: tunnel,
            context: context,
            agentForwarder: agentForwarder
        )
        sshSession.startKeepAlive(interval: params.keepAliveInterval)

        succeeded = true
        return sshSession
    }

    // MARK: - Agent forwarding

    /// Loads the identities the agent will serve and installs the callback.
    ///
    /// A key that cannot be read is dropped rather than fatal: it would be a
    /// poor trade to refuse a connection because one of several stored keys has
    /// an algorithm this build cannot sign with. The remote `ssh-add -l` shows
    /// what did load, which is where the user would look anyway.
    private static func makeAgentForwarder(
        params: SSHConnectionParams,
        session: OpaquePointer,
        queue: DispatchQueue,
        context: SSHSessionContext
    ) -> AgentForwarder? {
        guard params.agentForwarding else { return nil }

        let identities = params.agentIdentities.compactMap { identity in
            try? SSHSigner.make(
                privateKeyPEM: identity.privateKeyPEM,
                passphrase: identity.passphrase,
                comment: identity.comment.isEmpty ? nil : identity.comment
            )
        }

        let forwarder = AgentForwarder(
            agent: SSHAgent(identities: identities),
            queue: queue
        )
        forwarder.install(on: session, context: context)
        return forwarder
    }

    // MARK: - Host key

    /// The handshake trace's second half, with JSch's labels: what the server
    /// calls itself, and each algorithm agreed as far as the handshake got.
    private static func recordHandshake(of session: OpaquePointer, in trace: HandshakeTrace) {
        if let banner = libssh2_session_banner_get(session) {
            trace.add("Remote version string: \(String(cString: banner))")
        }
        let agreed: [(Int32, String)] = [
            (LIBSSH2_METHOD_KEX, "kex: algorithm: "),
            (LIBSSH2_METHOD_HOSTKEY, "kex: host key algorithm: "),
            (LIBSSH2_METHOD_CRYPT_SC, "kex: server->client cipher: "),
            (LIBSSH2_METHOD_CRYPT_CS, "kex: client->server cipher: "),
        ]
        for (method, label) in agreed {
            if let name = libssh2_session_methods(session, method) {
                trace.add(label + String(cString: name))
            }
        }
    }

    private static func readHostKey(session: OpaquePointer, host: String, port: Int) throws -> HostKeyInfo {
        var length = 0
        var type: Int32 = 0
        guard let blobPointer = libssh2_session_hostkey(session, &length, &type), length > 0 else {
            throw SSHError.library(code: 0, message: "the server presented no host key")
        }

        let blob = Data(bytes: blobPointer, count: length)

        return HostKeyInfo(
            marker: KnownHostsLine.marker(host: host, port: port),
            algorithm: algorithmName(forHostKeyType: type),
            base64Key: blob.base64EncodedString(),
            fingerprint: KnownHostsLine.fingerprint(forKeyBlob: blob)
        )
    }

    private static func algorithmName(forHostKeyType type: Int32) -> String {
        switch type {
        case LIBSSH2_HOSTKEY_TYPE_RSA: "ssh-rsa"
        case LIBSSH2_HOSTKEY_TYPE_DSS: "ssh-dss"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_ED25519: "ssh-ed25519"
        default: "unknown"
        }
    }

    private static func verify(hostKey: HostKeyInfo, policy: HostKeyPolicy) throws {
        switch policy {
        case .acceptOnce:
            return
        case .promptIfUnknown:
            throw SSHError.unknownHostKey(hostKey)
        case .requireMatch(let storedLine):
            switch KnownHostsLine.verdict(
                storedLine: storedLine,
                algorithm: hostKey.algorithm,
                base64Key: hostKey.base64Key
            ) {
            case .pinned: return
            case .changed: throw SSHError.hostKeyMismatch(hostKey)
            case .new: throw SSHError.unknownHostKey(hostKey)
            }
        }
    }

    // MARK: - Authentication

    private static func authenticate(
        session: OpaquePointer,
        params: SSHConnectionParams,
        context: SSHSessionContext
    ) throws {
        let username = params.username

        switch params.auth {
        case .deferred:
            try askTheCaller(session: session, username: username)

        case .password(let password):
            try authenticateWithPassword(
                session: session,
                username: username,
                password: password,
                context: context
            )

        case .publicKey(let privateKeyPEM, let passphrase):
            let result = username.withCString { user in
                privateKeyPEM.withCString { key in
                    withOptionalCString(passphrase) { secret in
                        // A null public key tells libssh2 to derive it from the
                        // private key, which is what we always want here: the
                        // stored record only carries the private half.
                        libssh2_userauth_publickey_frommemory(
                            session,
                            user, strlen(user),
                            nil, 0,
                            key, strlen(key),
                            secret
                        )
                    }
                }
            }
            guard result == 0 else {
                throw SSHError.fromSession(session, fallback: "key rejected")
            }
        }

        guard libssh2_userauth_authenticated(session) == 1 else {
            throw SSHError.authenticationFailed("the server did not accept the credentials")
        }
    }

    /// Stops the connection to ask for a password, with whatever the server said
    /// on the way in.
    ///
    /// The one round trip here is the `none` request every client makes to learn
    /// what a server will accept, and it is also what carries the banner:
    /// libssh2 only keeps one if it arrives in answer to that request, which is
    /// where OpenSSH sends it. So the list and the banner come together or not
    /// at all.
    ///
    /// Three outcomes, and only the last is the ordinary one. A server that
    /// accepts `none` has already let us in and is left alone. A server that
    /// offers no password method is a dead end, and saying so is better than
    /// asking for something it will refuse — a host configured here for a
    /// password but set to `publickey` on the far side used to answer the typed
    /// password with "Authentication failed (username/password)", which reads
    /// like a typo.
    private static func askTheCaller(session: OpaquePointer, username: String) throws {
        let offered = offeredAuthMethods(session: session, username: username)
        let banner = serverBanner(session: session)

        if libssh2_userauth_authenticated(session) == 1 { return }

        let answersAPassword = offered.isEmpty
            || offered.contains("password")
            || offered.contains("keyboard-interactive")
        guard answersAPassword else {
            throw SSHError.authenticationFailed(
                "This server does not accept passwords. It offers: \(offered.sorted().joined(separator: ", "))."
            )
        }

        throw SSHError.needsPassword(banner: banner)
    }

    /// What the server said before letting anyone in, or nil.
    ///
    /// Available only after the auth list has been asked for, which is the
    /// moment libssh2 captures it. The string belongs to the session and is
    /// freed with it, so it is copied out here.
    private static func serverBanner(session: OpaquePointer) -> String? {
        var raw: UnsafeMutablePointer<CChar>?
        guard libssh2_userauth_banner(session, &raw) == 0, let raw else { return nil }
        return Banner.readable(String(cString: raw))
    }

    /// Authenticates with a password, by whichever method the server offers.
    ///
    /// A password reaches a server two different ways, and which one works is the
    /// server's choice, not ours:
    ///
    /// - **`password`**, the dedicated method. Plenty of servers disable it with
    ///   `PasswordAuthentication no`.
    /// - **`keyboard-interactive`**, a generic prompt exchange. This is what PAM
    ///   answers, it is enabled by default on OpenSSH, and it is what the
    ///   `ssh` command falls back to — which is why typing a password at the
    ///   command line works on servers where `password` is off.
    ///
    /// Only supporting the first meant the app could not log in with a password
    /// to a common configuration, and libssh2 reports it as
    /// "Authentication failed (username/password)" — a message that reads like a
    /// wrong password and sends you looking in the wrong place. Found by pointing
    /// the integration tests at a real server instead of a local sshd.
    private static func authenticateWithPassword(
        session: OpaquePointer,
        username: String,
        password: String,
        context: SSHSessionContext
    ) throws {
        let offered = offeredAuthMethods(session: session, username: username)

        if offered.isEmpty || offered.contains("password") {
            let result = username.withCString { user in
                password.withCString { secret in
                    libssh2_userauth_password_ex(
                        session,
                        user, UInt32(strlen(user)),
                        secret, UInt32(strlen(secret)),
                        nil
                    )
                }
            }
            if result == 0 { return }

            // A server can advertise `password` and still refuse it. Falling
            // through to the other method costs one round trip and rescues that
            // case; if there is nothing to fall through to, report this failure.
            guard offered.contains("keyboard-interactive") else {
                throw SSHError.fromSession(session, fallback: "password rejected")
            }
        }

        guard offered.contains("keyboard-interactive") else {
            throw SSHError.authenticationFailed(
                "This server does not accept passwords. It offers: \(offered.sorted().joined(separator: ", "))."
            )
        }

        context.keyboardInteractivePassword = password
        // Cleared as soon as the exchange is over: nothing else needs it, and a
        // password sitting in a long-lived object is worth avoiding.
        defer { context.keyboardInteractivePassword = nil }

        let result = username.withCString { user in
            libssh2_userauth_keyboard_interactive_ex(
                session,
                user, UInt32(strlen(user)),
                keyboardInteractiveResponder
            )
        }
        guard result == 0 else {
            throw SSHError.fromSession(session, fallback: "password rejected")
        }
    }

    /// The authentication methods the server will consider for this user.
    ///
    /// Costs one round trip: libssh2 asks with a `none` request, which every
    /// server answers with its list. An empty result means the server accepted
    /// `none` — rare, and treated as "try what we have".
    private static func offeredAuthMethods(session: OpaquePointer, username: String) -> Set<String> {
        let list = username.withCString { user in
            libssh2_userauth_list(session, user, UInt32(strlen(user)))
        }
        guard let list else { return [] }

        return Set(
            String(cString: list)
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        )
    }

    // MARK: - Shell

    /// Opens an interactive shell with a PTY attached.
    func openShell(
        term: String = "xterm-256color",
        columns: Int = 80,
        rows: Int = 24
    ) async throws -> SSHShellChannel {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let session = self.session else {
                    continuation.resume(throwing: SSHError.notConnected)
                    return
                }

                do {
                    let channel = try SSHShellChannel(
                        session: session,
                        queue: self.queue,
                        owner: self,
                        term: term,
                        columns: columns,
                        rows: rows,
                        requestAgentForwarding: self.agentForwarder != nil
                    )
                    self.shellChannel = channel
                    continuation.resume(returning: channel)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Running one command

    /// Runs `command` on the far end and gives back what it said.
    ///
    /// One exec channel, which is a different thing from the shell: no pty, no
    /// terminal, and the session it runs on is **left open** — which is the
    /// whole point for the only caller there is. `MoshBootstrap` starts a
    /// `mosh-server` with this and then goes on using the same SSH connection
    /// for SFTP, the agent and the port forwardings, where the stock mosh
    /// client closes it and loses all three.
    ///
    /// `stopWhen` is asked after every read and ends the call early. Waiting for
    /// the channel to close would otherwise mean waiting for whatever was
    /// started to let go of it, and a daemon never does: the handover line is
    /// the first thing `mosh-server` prints and the only thing we are there for.
    ///
    /// Standard error is **merged** into standard output, in the order the far
    /// end wrote them. It used to be read only once standard output had ended,
    /// and an audit on 29/10/2026 saw why that is not safe: a process that fills
    /// the error stream before finishing the other one waits for us to read it,
    /// while we wait for it to finish. One stream cannot do that.
    ///
    /// And the call has a deadline of its own and a ceiling on what it keeps.
    /// `timeout` used to be libssh2's, which is per operation — so something
    /// that printed steadily and never said the line we were waiting for kept
    /// the call alive indefinitely, and kept everything it said.
    func execute(
        _ command: String,
        timeout: TimeInterval = 20,
        stopWhen: (@Sendable (String) -> Bool)? = nil
    ) async throws -> (output: String, exitStatus: Int32) {
        try await withRawSession { raw in
            // The session's own timeout, for as long as this takes. Restored
            // afterwards: a long bootstrap must not leave every later call
            // waiting that long before it gives up.
            let previous = libssh2_session_get_timeout(raw)
            libssh2_session_set_timeout(raw, Int(timeout * 1000))
            defer { libssh2_session_set_timeout(raw, previous) }

            // libssh2's own defaults for a session channel, which the
            // `libssh2_channel_open_session` macro would have supplied.
            guard let channel = libssh2_channel_open_ex(
                raw, "session", 7, 2 * 1024 * 1024, 32_768, nil, 0
            ) else {
                throw SSHError.fromSession(raw, fallback: "could not open an exec channel")
            }
            defer { libssh2_channel_free(channel) }

            // The error stream into the output one: see above.
            libssh2_channel_handle_extended_data2(channel, LIBSSH2_CHANNEL_EXTENDED_DATA_MERGE)

            // Asked for here as the shell asks for it, and for the same reason:
            // this command is the one that starts `mosh-server`, so the agent
            // the session forwards has to be in *its* environment, or the shell
            // mosh runs never has an `SSH_AUTH_SOCK` — and the `ssh` line typed
            // into a bastion is exactly the place the phone's keys are wanted.
            // A server that refuses forwarding is not worth failing over: the
            // command still runs, without an agent.
            if self.agentForwarder != nil {
                _ = libssh2_channel_request_auth_agent(channel)
            }

            let started = command.withCString { line in
                libssh2_channel_process_startup(
                    channel, "exec", 4, line, UInt32(strlen(line))
                )
            }
            guard started == 0 else {
                throw SSHError.fromSession(raw, fallback: "could not run \(command)")
            }

            var said = ""
            var kept = 0
            var ended = false
            var buffer = [CChar](repeating: 0, count: 4096)
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)

            while true {
                guard DispatchTime.now().uptimeNanoseconds < deadline else {
                    throw SSHError.timedOut
                }
                let count = libssh2_channel_read_ex(channel, 0, &buffer, buffer.count)
                if count > 0 {
                    kept += Int(count)
                    guard kept <= Self.executeOutputLimit else {
                        throw SSHError.library(
                            code: 0,
                            message: "\(command) printed more than \(Self.executeOutputLimit / 1024) KB "
                                + "without finishing"
                        )
                    }
                    said += String(
                        decoding: buffer[0..<Int(count)].map { UInt8(bitPattern: $0) }, as: UTF8.self
                    )
                    if stopWhen?(said) == true { return (said, 0) }
                    continue
                }
                if count == 0 {
                    ended = true
                    break
                }
                if count == Int(LIBSSH2_ERROR_EAGAIN) { continue }
                throw SSHError.fromSession(raw, fallback: "reading from \(command)")
            }

            // The exit status needs the channel *closed*, not merely at the end
            // of its output: the server sends `exit-status` as a channel request
            // of its own, and libssh2 has it only once it has processed that.
            // Measured on 28/10/2026 — reading to EOF and asking straight away
            // returned 0 for a command the shell had refused to find, which is
            // the one answer that means "it worked".
            //
            // Only on the path where the output has ended, which is the only
            // path where it can be had: a channel we left early belongs to
            // something still running, and closing it would mean waiting for a
            // daemon to let go.
            guard ended else { return (said, 0) }
            libssh2_channel_close(channel)
            return (said, libssh2_channel_get_exit_status(channel))
        }
    }

    /// How much one ``execute(_:timeout:stopWhen:)`` keeps before giving up.
    /// The handover is one line; a screenful of a login banner is a few
    /// kilobytes; anything past this is a command that is not going to say what
    /// we are waiting for.
    static let executeOutputLimit = 64 * 1024

    /// How far the forwarded agent got, or `nil` when forwarding is off.
    /// Exists for diagnosis: a failure on the far end is silent from here.
    var agentDiagnostics: AgentForwarder.Diagnostics? {
        agentForwarder?.diagnostics
    }

    /// Whether the connection is still usable, asked rather than assumed.
    ///
    /// iOS suspends an app within about thirty seconds of it leaving the screen,
    /// and the far end drops the connection while nothing here is running to
    /// notice. On returning, the session looks connected because no read has
    /// failed yet. A keepalive is the cheapest question that gets a real answer:
    /// it goes on the wire, so a dead link reports itself immediately instead of
    /// at the first keystroke the user types.
    func isAlive() async -> Bool {
        let alive = try? await withRawSession { raw -> Bool in
            var secondsToNext: Int32 = 0
            let result = libssh2_keepalive_send(raw, &secondsToNext)
            // EAGAIN only means the socket is busy, which is not a failure: the
            // session goes non-blocking once a shell is open.
            return result == 0 || result == LIBSSH2_ERROR_EAGAIN
        }
        return alive ?? false
    }

    // MARK: - Raw access

    /// Runs `body` on the session's serial queue with the libssh2 handle.
    ///
    /// This is the seam SFTP is built on. It is deliberately the only way to
    /// reach the raw pointer: the queue is what makes a libssh2 session safe to
    /// touch, and handing the pointer out unguarded would break that.
    ///
    /// Note the session is in blocking mode until a shell is opened on it, and
    /// SFTP therefore uses a connection of its own — the same arrangement the
    /// Android app has, where `openSftp` builds its own session.
    func withRawSession<T: Sendable>(
        _ body: @escaping @Sendable (OpaquePointer) throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let session = self?.session else {
                    continuation.resume(throwing: SSHError.notConnected)
                    return
                }
                do {
                    continuation.resume(returning: try body(session))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// What the handshake settled on, read from libssh2 rather than assumed
    /// from what was offered. Android's `Negotiated` (`b1887b6a`).
    struct Negotiated: Equatable, Sendable {
        var keyExchange: String?
        var hostKey: String?
        var cipherClientToServer: String?
        var cipherServerToClient: String?
        var macClientToServer: String?
        var macServerToClient: String?

        /// Whether the key exchange resists a quantum computer: a hybrid with
        /// ML-KEM or Streamlined NTRU Prime beside its X25519.
        var isPostQuantum: Bool {
            guard let keyExchange else { return false }
            return keyExchange.hasPrefix("mlkem") || keyExchange.hasPrefix("sntrup")
        }

        /// One line for a bug report: the two things a diagnosis asks about.
        /// Android's `oneLine()`.
        var oneLine: String {
            "\(keyExchange ?? "?") / \(cipherServerToClient ?? "?")"
        }
    }

    func negotiated() async -> Negotiated? {
        try? await withRawSession { session in
            func method(_ type: Int32) -> String? {
                libssh2_session_methods(session, type).map { String(cString: $0) }
            }
            return Negotiated(
                keyExchange: method(LIBSSH2_METHOD_KEX),
                hostKey: method(LIBSSH2_METHOD_HOSTKEY),
                cipherClientToServer: method(LIBSSH2_METHOD_CRYPT_CS),
                cipherServerToClient: method(LIBSSH2_METHOD_CRYPT_SC),
                macClientToServer: method(LIBSSH2_METHOD_MAC_CS),
                macServerToClient: method(LIBSSH2_METHOD_MAC_SC)
            )
        }
    }

    /// Frees a channel whose Swift object has gone without being closed.
    ///
    /// On the queue, like every other libssh2 call, and only while this session
    /// is still alive: once `libssh2_session_free` has run it has already freed
    /// every channel it owned, and freeing one again trips libssh2's own
    /// assertion. The `nil` check is reliable precisely because both this and
    /// the teardown run on the same serial queue.
    func freeChannelOnQueue(_ channel: OpaquePointer) {
        queue.async { [self] in
            guard session != nil else { return }
            libssh2_channel_free(channel)
        }
    }

    // MARK: - Reading with no shell

    /// Keeps the connection read once mosh has the terminal.
    ///
    /// libssh2 has no thread of its own: what arrives on the connection is
    /// processed only while somebody reads a channel, and a read of any channel
    /// processes all of it. Over SSH the shell's pump is that somebody. Under
    /// mosh the screen comes by UDP and no channel is open, so nothing was read
    /// at all — and the channel the server opens back to us for each question to
    /// the forwarded agent sat unanswered, which is an `ssh` typed into a bastion
    /// hanging at the agent. Reported from the phone on 30/10/2026; the server's
    /// own keepalives went unanswered the same way.
    ///
    /// So a session channel is opened with nothing asked of it — no shell, no
    /// command — and read at the shell's idle pace. It never carries a byte; the
    /// reads are for the connection under it. The agent's channels, once taken,
    /// are serviced by ``AgentForwarder``'s own pump. A server that refuses the
    /// channel costs only the agent, which is what it cost before.
    func keepReadingWithoutAShell() {
        queue.async { [self] in
            guard let session, idleChannel == nil, shellChannel == nil else { return }
            // While still blocking, as the shell is opened.
            guard let channel = libssh2_channel_open_ex(
                session, "session", 7, 2 * 1024 * 1024, 32_768, nil, 0
            ) else {
                NSLog("SSHSession: no idle channel, the agent will not answer under mosh")
                return
            }
            idleChannel = channel
            libssh2_session_set_blocking(session, 0)
            readIdleChannel()
        }
    }

    private func readIdleChannel() {
        guard session != nil, let channel = idleChannel else { return }
        var buffer = [CChar](repeating: 0, count: 256)
        let count = libssh2_channel_read_ex(channel, 0, &buffer, buffer.count)
        // A dead connection is mosh's to notice, by its own silence; this only
        // stops asking.
        guard count >= 0 || count == Int(LIBSSH2_ERROR_EAGAIN) else {
            libssh2_channel_free(channel)
            idleChannel = nil
            return
        }
        queue.asyncAfter(deadline: .now() + Self.idleReadInterval) { [weak self] in
            self?.readIdleChannel()
        }
    }

    /// The shell pump's slowest pace: the longest an agent question waits for
    /// its channel to be noticed.
    static let idleReadInterval: TimeInterval = 0.25

    // MARK: - Keepalive

    /// Matches the Android configuration: a keepalive every 30 seconds, with the
    /// server asked to reply so a dead link is noticed rather than lingering.
    private func startKeepAlive(interval: TimeInterval) {
        guard let session, interval > 0 else { return }
        libssh2_keepalive_config(session, 1, UInt32(interval))

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let session = self?.session else { return }
            var secondsToNext: Int32 = 0
            // Once a shell is open the session is non-blocking, so this can
            // return EAGAIN. That is harmless: the next tick sends it.
            _ = libssh2_keepalive_send(session, &secondsToNext)
        }
        timer.resume()
        keepAliveTimer = timer
    }

    // MARK: - Teardown

    func disconnect() {
        queue.async { [self] in
            keepAliveTimer?.cancel()
            keepAliveTimer = nil

            // Stop the channel first: once the session is freed and the socket
            // closed, any pump still scheduled would be operating on dangling
            // handles.
            shellChannel?.teardownOnQueue()
            shellChannel = nil

            // Agent channels are the server's, not ours, and outlive the shell:
            // they have to go before the session that owns them.
            agentForwarder?.stopOnQueue()
            agentForwarder = nil

            if let idleChannel { libssh2_channel_free(idleChannel) }
            idleChannel = nil

            if let session {
                libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "closing", "")
                libssh2_session_free(session)
                self.session = nil
            }
            // Only now: until the session is freed, libssh2 could still call a
            // callback that reaches through this pointer.
            context?.release()
            context = nil
            if socket >= 0 {
                close(socket)
                socket = -1
            }
            // After this session's own handles, never before: the chain below
            // is what its bytes were travelling through.
            tunnel?.close()
            tunnel = nil
        }
    }
}

/// Answers a keyboard-interactive challenge with the stored password.
///
/// libssh2 allocates the response array and frees each `text` itself, using the
/// deallocator the session was created with — `libssh2_session_init_ex(nil, …)`
/// means plain `free`, so the buffers here must come from `malloc`. Handing it a
/// Swift-owned pointer would be freed twice.
///
/// **Known limitation:** every prompt after the first is answered with an empty
/// string. A single "Password:" prompt is the case this exists for; a server
/// asking for a one-time code as a second prompt needs to put that question in
/// front of the user, which the connection API has no way to do yet. Answering
/// them all with the password would be worse than failing, because it would send
/// the password where a code was asked for.
private let keyboardInteractiveResponder: @convention(c) (
    UnsafePointer<CChar>?, Int32,
    UnsafePointer<CChar>?, Int32,
    Int32,
    UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?,
    UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Void = { _, _, _, _, promptCount, _, responses, abstract in
    guard let responses, promptCount > 0 else { return }

    let password = SSHSessionContext.from(abstract)?.keyboardInteractivePassword ?? ""

    for index in 0..<Int(promptCount) {
        let answer = index == 0 ? password : ""
        let bytes = Array(answer.utf8)

        // One extra byte for the terminator: libssh2 passes the length, but some
        // servers and every debugger read it as a C string.
        guard let buffer = malloc(bytes.count + 1) else {
            responses[index].text = nil
            responses[index].length = 0
            continue
        }
        if !bytes.isEmpty {
            bytes.withUnsafeBytes { _ = memcpy(buffer, $0.baseAddress!, bytes.count) }
        }
        buffer.advanced(by: bytes.count).assumingMemoryBound(to: CChar.self).pointee = 0

        responses[index].text = buffer.assumingMemoryBound(to: CChar.self)
        responses[index].length = UInt32(bytes.count)
    }
}

/// Calls `body` with a C string, or with `nil` when there is nothing to pass.
private func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let string else { return body(nil) }
    return string.withCString(body)
}
