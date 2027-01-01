// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// What this session settled on, on demand: the title bar's ⋮, one entry.
/// Android's `ConnectionPanel` (`835f6cda`), row for row.
///
/// A panel somebody opens and not a notice that arrives: on a good connection
/// there is nothing to do about any of it. The one line a person can act on is
/// the first — *post-quantum* or *classical* — because the answer to
/// "classical" is to update that server's sshd.
///
/// Not written into the terminal, the easiest place and the one forbidden one:
/// over mosh anything we paint ourselves makes the far end's picture of the
/// screen false.
///
/// One row fewer than Android's: **Strict KEX**. libssh2 negotiates it when the
/// server offers it, but keeps the answer in a private field with no accessor,
/// and a row that could only ever say "?" is worse than none.
struct ConnectionPanel: View {

    let negotiated: SSHSession.Negotiated
    let overMosh: Bool
    let onDismiss: () -> Void

    @State private var didCopy = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(rows, id: \.label) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.label)
                            .font(.subheadline.weight(.bold))
                        Text(row.value)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
                // Said only where it is true: the UDP half has no handshake of
                // its own to show.
                if overMosh {
                    Text(.connectionMoshNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(Text(.connectionTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: didCopy ? .actionCopied : .actionCopy)) {
                        UIPasteboard.general.string = Self.asText(rows)
                        didCopy = true
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: .actionClose), action: onDismiss)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    struct Row {
        let label: String
        let value: String
    }

    var rows: [Row] { Self.rows(for: negotiated) }

    static func rows(for negotiated: SSHSession.Negotiated) -> [Row] {
        let verdict = String(localized: negotiated.isPostQuantum ? .connectionPostQuantum : .connectionClassical)
        return [
            Row(label: String(localized: .connectionKeyExchange),
                value: "\(negotiated.keyExchange ?? "?")  (\(verdict))"),
            Row(label: String(localized: .connectionHostKey), value: negotiated.hostKey ?? "?"),
            Row(label: String(localized: .connectionEncryption),
                value: sameOrBoth(negotiated.cipherClientToServer, negotiated.cipherServerToClient)),
            Row(label: String(localized: .connectionIntegrity), value: integrity(negotiated)),
        ]
    }

    /// An AEAD cipher carries its own integrity. libssh2 still reports the MAC
    /// it negotiated beside one — JSch reports none, which is how Android tells
    /// — so it is told here from the cipher, whose name says which kind it is.
    static func integrity(_ negotiated: SSHSession.Negotiated) -> String {
        let aead = [negotiated.cipherClientToServer, negotiated.cipherServerToClient]
            .compactMap { $0 }
            .allSatisfy { $0.hasPrefix("chacha20-poly1305") || $0.contains("-gcm") }
        if aead, negotiated.cipherServerToClient != nil {
            return String(localized: .connectionIntegrityAead)
        }
        return sameOrBoth(negotiated.macClientToServer, negotiated.macServerToClient)
    }

    /// One value when both directions agreed, which is the normal case, and
    /// both when they did not — from the server first, as Android writes it.
    static func sameOrBoth(_ toServer: String?, _ fromServer: String?) -> String {
        switch (toServer, fromServer) {
        case (nil, nil): "?"
        case let (to, from) where to == from: to ?? "?"
        case let (to, from): "\(from ?? "?") / \(to ?? "?")"
        }
    }

    static func asText(_ rows: [Row]) -> String {
        rows.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
    }
}
