// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How to authenticate to a host. Mirrors the Android `SshAuth` sealed interface.
enum SSHAuth: Equatable {
    case password(String)
    case publicKey(privateKeyPEM: String, passphrase: String? = nil)

    /// Nothing in hand: the password has to be asked for.
    ///
    /// A connection made with this stops once the server has said who it is and
    /// what it will accept, and reports back with ``SSHError/needsPassword(banner:)``
    /// — carrying the banner, which is the only reason the stop exists. A
    /// banner arrives *during* authentication, so a prompt raised before the
    /// connect has nothing to show; asking from here also means the host is
    /// known to be reachable before anyone types anything.
    ///
    /// Android calls this `SshAuth.Interactive` and keeps the connection open,
    /// asking from inside it through a JSch callback. This stops and is retried
    /// instead, which is the same shape the host key question already has here
    /// — see ``HostKeyPolicy`` for why: the SSH layer stays free of reentrancy
    /// into the UI, and both outcomes stay testable. The cost is one extra
    /// handshake per answer, the same one the host key question already pays.
    ///
    /// A hop with no credentials of its own inherits this, as it inherits a
    /// password, so a chain whose bastion asks is answered the same way: the
    /// question is raised for whichever server asks first, and the answer is
    /// then used by every hop.
    case deferred
}

/// One key a forwarded agent will offer and sign with.
///
/// Kept separate from ``SSHAuth/publicKey(privateKeyPEM:passphrase:)`` because
/// the two are different decisions: the auth key proves who you are to *this*
/// server, while these are the keys you are willing to let that server borrow.
struct AgentIdentity: Equatable {
    var privateKeyPEM: String
    var passphrase: String?

    /// Shown by `ssh-add -l` on the far end. Falls back to the comment stored
    /// in the key file when empty.
    var comment: String = ""
}

/// One forwarding rule, `-L` or `-R`. Android's `573a45c`.
///
/// One end listens on ``bindAddress``:``bindPort``, and whatever arrives there
/// is carried to ``targetHost``:``targetPort``, dialled from the *other* end.
/// Which end is which is ``direction``, and that is the whole difference.
///
/// A `nil` ``bindAddress`` means loopback at the listening end: 127.0.0.1 on
/// the phone for `-L`, and for `-R` whatever the server makes of `localhost`,
/// which is also what sshd does with a rule naming no address. Never "every
/// interface" by default: a rule written in four words must not be what opens
/// a port to the network around it. `0.0.0.0` or `*` is how somebody asks.
struct PortForwarding: Equatable {

    enum Direction: Equatable {
        /// `-L`: the phone listens, the server dials out.
        case local
        /// `-R`: the server listens, the phone dials out.
        case remote
    }

    var bindAddress: String?
    var bindPort: Int
    var targetHost: String
    var targetPort: Int
    var direction: Direction = .local

    /// The rule as ssh would write it, which is how it is shown back: the
    /// person reading a failure wrote it in this syntax.
    var spec: String {
        let flag = direction == .local ? "-L" : "-R"
        let bind = bindAddress.map { "\($0):" } ?? ""
        return "\(flag) \(bind)\(bindPort):\(targetHost):\(targetPort)"
    }
}

/// A single hop in a ProxyJump chain.
struct JumpHost: Equatable {
    var host: String
    var port: Int = 22

    /// `nil` means the target host's username is reused for this hop.
    var username: String?

    /// `known_hosts` line for this hop: `nil` on first connect.
    var knownHostsEntry: String?

    /// Explicit credentials for this hop. `nil` means the target host's
    /// credentials are reused, which is the simple-mode behaviour.
    var auth: SSHAuth?

    /// ID of the ``Host`` record this hop came from, in host-list mode, so a
    /// newly seen host key can be written back to that host's own record.
    var hostId: Int64?
}

/// What to do about the server's host key.
///
/// The Android app asks the user through a callback in the middle of the
/// connection. Here the connection instead fails with
/// ``SSHError/unknownHostKey(_:)`` or ``SSHError/hostKeyMismatch(_:)``, the UI
/// decides, and the connection is retried with ``acceptOnce``. That keeps the
/// SSH layer free of reentrancy into the UI, and makes both outcomes testable.
enum HostKeyPolicy: Equatable {
    /// Fail unless the presented key matches this stored `known_hosts` line.
    case requireMatch(String)

    /// Nothing stored yet: report the key back through
    /// ``SSHError/unknownHostKey(_:)`` so the user can check the fingerprint.
    ///
    /// This is the default, and it deliberately does not trust on first use.
    /// Android shows a confirmation on the first connection too, and silently
    /// pinning whatever answers first would make the whole `known_hosts`
    /// mechanism decorative.
    case promptIfUnknown

    /// Accept whatever key is presented, once.
    ///
    /// ⚠️ **The app does not use this any more**, and that is the point of
    /// ``SSHConnectionParams/approvedHostKeys``: "the person said yes" used to
    /// be passed down as this, which accepted *any* key on the retry — not the
    /// one they had been shown — and was inherited by every unpinned hop of a
    /// chain and by the port forwarder's second connection. Found by an audit on
    /// 29/10/2026. Kept for the integration tests, which connect to a test host
    /// nobody has pinned.
    case acceptOnce
}

/// Everything needed to open an SSH connection. Mirrors `SshConnectionParams`.
struct SSHConnectionParams {
    var hostname: String
    var port: Int = 22
    var username: String
    var auth: SSHAuth
    var hostKeyPolicy: HostKeyPolicy = .promptIfUnknown
    var agentForwarding: Bool = false

    /// Keys the forwarded agent offers. Ignored unless ``agentForwarding``.
    ///
    /// The SSH layer does not read the key store itself — the caller passes in
    /// whichever identities the user has, already unlocked. An agent with no
    /// identities is still useful: `SSH_AUTH_SOCK` exists on the far end and
    /// answers "no keys", which is a truthful answer and not a broken socket.
    var agentIdentities: [AgentIdentity] = []

    /// Ordered jump hosts to tunnel through before reaching the target.
    var jumpHosts: [JumpHost] = []

    /// Local forwarding rules to activate once connected.
    var portForwardings: [PortForwarding] = []

    /// Appends legacy/weak algorithms to the negotiation list, for old servers.
    var allowLegacyCiphers: Bool = false

    /// Which address family to try first. Only a mosh host asks for one — see
    /// ``SSHSocket/AddressPreference``.
    var addressPreference: SSHSocket.AddressPreference = .auto

    /// Keys the person has been shown and said yes to during this connection,
    /// by `known_hosts` marker: which machine, and exactly which key.
    ///
    /// Per machine because a chain has several, and each unknown one raises its
    /// own question — so approving the target's key is not approving a hop's,
    /// and approving key A is not approving key B. Every attempt that follows
    /// requires the approved key exactly, for the target here and for each hop in
    /// ``SSHSession``, and so does any further connection built from these
    /// params, such as the port forwarder's.
    var approvedHostKeys: [String: String] = [:]

    /// How long to wait for the TCP connection and the SSH handshake.
    var connectTimeout: TimeInterval = 20

    /// Interval between keepalive packets. Matches the Android
    /// `ServerAliveInterval` of 30 seconds.
    var keepAliveInterval: TimeInterval = 30

    /// What the handshake of this attempt proposed, heard and agreed, for the
    /// detail of a connection that never opened. A new one with every set of
    /// parameters, so it can never show another attempt's negotiation; the
    /// hops of a chain share their target's. See ``HandshakeTrace``.
    var handshakeTrace = HandshakeTrace()
}

// MARK: - Parsing

extension PortForwarding {

    /// Parses the host's forwarding field: one rule per line, in ssh's own
    /// syntax.
    ///
    ///     8080:localhost:80              -L, listening on 127.0.0.1 here
    ///     -L 0.0.0.0:8080:localhost:80   the same, open to the phone's network
    ///     -R 9000:localhost:8080         the server listens, and reaches this phone
    ///     -R *:9000:localhost:8080       the same, on whatever the server allows
    ///
    /// The prefix is optional and `-L` is what a line without one has always
    /// meant, so every rule written before `-R` existed parses as it did.
    ///
    /// A line that cannot be read is skipped rather than refused, as on
    /// Android: the field is free text, and a half-typed rule must not be able
    /// to stop a connection. What that costs — a rule doing nothing — is why
    /// each rule that is read reports what became of it.
    static func parseList(_ raw: String?) -> [PortForwarding] {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        return raw.split(whereSeparator: \.isNewline).compactMap { line in
            var spec = line.trimmingCharacters(in: .whitespaces)
            var direction = Direction.local
            let prefix = spec.prefix(2).uppercased()
            if prefix == "-L" || prefix == "-R" {
                direction = prefix == "-R" ? .remote : .local
                spec = String(spec.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard !spec.isEmpty else { return nil }

            let parts = spec.split(separator: ":", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let bind: String?
            let rest: [String]
            switch parts.count {
            case 3:
                bind = nil
                rest = parts
            case 4:
                bind = parts[0].isEmpty ? nil : parts[0]
                rest = Array(parts.dropFirst())
            default:
                return nil
            }

            guard let bindPort = Int(rest[0]), let targetPort = Int(rest[2]), !rest[1].isEmpty else {
                return nil
            }
            return PortForwarding(
                bindAddress: bind,
                bindPort: bindPort,
                targetHost: rest[1],
                targetPort: targetPort,
                direction: direction
            )
        }
    }
}

extension JumpHost {

    /// Parses a jump-host string such as `"user@host1:22,host2"` together with a
    /// newline-delimited blob of stored `known_hosts` lines.
    ///
    /// Each token is `[user@]host[:port]`; user and port are optional.
    /// Mirrors `parseJumpHosts` on Android, including its rule that a trailing
    /// `:something` is only treated as a port when it is a valid port number, so
    /// that plain hostnames are never mangled.
    static func parseList(_ raw: String?, knownHostKeys blob: String?) -> [JumpHost] {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        let keysByHost = KnownHostsLine.indexByHostPort(blob)

        return raw.split(separator: ",").compactMap { token in
            let trimmed = token.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }

            var username: String?
            var hostPort = trimmed
            if let atIndex = trimmed.firstIndex(of: "@") {
                let name = String(trimmed[trimmed.startIndex..<atIndex])
                username = name.isEmpty ? nil : name
                hostPort = String(trimmed[trimmed.index(after: atIndex)...])
            }

            var host = hostPort
            var port = 22
            if let colonIndex = hostPort.lastIndex(of: ":") {
                let suffix = String(hostPort[hostPort.index(after: colonIndex)...])
                if let parsed = Int(suffix), (1...65535).contains(parsed) {
                    host = String(hostPort[hostPort.startIndex..<colonIndex])
                    port = parsed
                }
            }
            guard !host.isEmpty else { return nil }

            return JumpHost(
                host: host,
                port: port,
                username: username,
                knownHostsEntry: keysByHost["\(host):\(port)"]
            )
        }
    }
}
