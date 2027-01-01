// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What the two sides were choosing during one connection attempt, for the
/// copyable detail of a connection that never opened. Android's
/// `SshDiagnostics.handshakeTrace` (`b49effec`).
///
/// A session that opens and later drops can say what it agreed on (the ⋮
/// panel, and its lost-connection detail). One that fails during the handshake
/// had nothing to show but an error — exactly the case where the algorithms
/// are the question.
///
/// The lines carry Android's labels, JSch's own wording, so a trace pasted from
/// either app reads the same. What is kept is a short fixed set, because the
/// trace is written to be pasted into a public issue: what was negotiated, and
/// nothing about who with — no host name, no user, nothing from the
/// authentication.
///
/// Android's trace also has the **server's** proposals. libssh2 keeps those to
/// itself, so here there is what we offered, what the server calls itself,
/// and what was agreed as far as it got.
///
/// One per attempt rather than one for the app, as Android's is: tabs here
/// reconnect together when the app comes back, and a shared trace would mix
/// their handshakes. Shared across the hops of a chain, which are one attempt.
final class HandshakeTrace: @unchecked Sendable {

    private let lock = NSLock()
    private var lines: [String] = []

    /// Android's limits: sixteen lines of five hundred characters.
    static let maxLines = 16
    static let maxLineLength = 500

    func add(_ line: String) {
        lock.withLock {
            lines.append(String(line.prefix(Self.maxLineLength)))
            if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
        }
    }

    /// Empties it, at the start of an attempt.
    func reset() {
        lock.withLock { lines.removeAll() }
    }

    /// The trace, or nil when nothing was recorded — a connection that never
    /// reached a server.
    var text: String? {
        lock.withLock {
            lines.isEmpty ? nil : "──── handshake ────\n" + lines.joined(separator: "\n")
        }
    }

    /// An error's detail with the trace under it, as Android joins them.
    func appended(to detail: String) -> String {
        guard let text else { return detail }
        return detail.isEmpty ? text : detail + "\n\n" + text
    }
}
