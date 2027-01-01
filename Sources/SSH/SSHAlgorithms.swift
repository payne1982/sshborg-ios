// SPDX-License-Identifier: GPL-3.0-or-later

import CSSH2
import Foundation

/// Chooses which key exchange, host key and cipher algorithms to offer.
///
/// The algorithm names are never hard-coded as a whole list: they are read back
/// from libssh2 with `libssh2_session_supported_algs`, then split into what is
/// offered by default, what only the "legacy ciphers" option adds, and what is
/// never offered. That way every name handed to `libssh2_session_method_pref`
/// is guaranteed to exist in this build.
///
/// The result matches the Android app exactly, where JSch's default lists
/// already leave these algorithms out and `applyLegacyCiphers` appends a fixed
/// set back. Until 13/09/2026 this file said it matched and did not: the legacy
/// option also enabled `ssh-rsa` host keys and three ciphers Android never
/// offers, and two algorithms slipped past the filter to be offered by default.
/// The website's guide describes one list for both apps, and now it is true.
enum SSHAlgorithms {

    /// CBC ciphers and 3DES, added only for hosts with the legacy option on.
    /// The same four as Android's `applyLegacyCiphers`.
    static let legacyCiphers: Set<String> = [
        "aes128-cbc",
        "aes192-cbc",
        "aes256-cbc",
        "3des-cbc",
    ]

    /// SHA-1 key exchanges, added only with the legacy option on.
    static let legacyKeyExchanges: Set<String> = [
        "diffie-hellman-group14-sha1",
        "diffie-hellman-group-exchange-sha1",
        "diffie-hellman-group1-sha1",
    ]

    /// DSA host keys, added only with the legacy option on.
    ///
    /// Inert with libssh2 1.11.1, which reported no `ssh-dss` with this OpenSSL.
    /// The development branch built here reports it, with `LIBSSH2_DSA_ENABLE`
    /// on, so a DSA-only server becomes reachable with the option — as it
    /// always was on Android. Untested against a server: OpenSSH 10 removed DSA.
    static let legacyHostKeys: Set<String> = [
        "ssh-dss",
    ]

    /// Algorithms libssh2 knows and this app never offers, legacy option or not.
    ///
    /// None of them is in JSch's lists, so offering them would make a host
    /// reachable from one app and not from the other.
    ///
    /// - The ciphers are also unlikely to work at all here: libssh2 lists them
    ///   because OpenSSL was built with them, but OpenSSL 3 keeps Blowfish, CAST
    ///   and RC4 in its legacy provider, which nothing loads, so a server that
    ///   picked one would fail the handshake.
    /// - `rijndael-cbc@lysator.liu.se` is aes256-cbc under an old name, and was
    ///   offered by default because it was in neither list.
    /// - `ssh-rsa` host keys are RSA signed with SHA-1; the SHA-2 forms
    ///   (`rsa-sha2-256`, `rsa-sha2-512`) are what modern servers use, and JSch
    ///   offers only those. The certificate form was offered by default too.
    static let neverOffered: Set<String> = [
        "blowfish-cbc",
        "cast128-cbc",
        "arcfour",
        "arcfour128",
        "arcfour256",
        "rijndael-cbc@lysator.liu.se",
        "ssh-rsa",
        "ssh-rsa-cert-v01@openssh.com",
        // The post-quantum hybrids on NIST curves that libssh2 adds beside
        // mlkem768x25519. Neither OpenSSH nor JSch has them, so no server a
        // person is likely to meet speaks them, and offering them first — as
        // libssh2's own order does — buys nothing but a difference from
        // Android's list.
        "mlkem768nistp256-sha256",
        "mlkem1024nistp384-sha384",
    ]

    /// The key exchanges in OpenSSH 10's own order, which is Android's list
    /// name for name since its 1.25.0 (`05d45d7e`). What libssh2 supports is
    /// put in this order; anything it has and this list does not goes after,
    /// in libssh2's order.
    ///
    /// Needed since libssh2's development branch ordered its list "by
    /// strength" (#2757, 10/12/2026): `ecdh-sha2-nistp521` first, so a server
    /// without ML-KEM would have settled on it instead of the curve25519 that
    /// 1.11.1 — whose list was this one, less the post-quantum entries — and
    /// OpenSSH both pick. libssh2 has no sntrup761; the names are here so the
    /// list is OpenSSH's, and drop out because libssh2 does not report them.
    static let keyExchangeOrder: [String] = [
        "mlkem768x25519-sha256",
        "sntrup761x25519-sha512",
        "sntrup761x25519-sha512@openssh.com",
        "curve25519-sha256",
        "curve25519-sha256@libssh.org",
        "ecdh-sha2-nistp256",
        "ecdh-sha2-nistp384",
        "ecdh-sha2-nistp521",
        "diffie-hellman-group-exchange-sha256",
        "diffie-hellman-group16-sha512",
        "diffie-hellman-group18-sha512",
        "diffie-hellman-group14-sha256",
    ]

    /// `supported` in ``keyExchangeOrder``'s order, the rest after it.
    static func inKeyExchangeOrder(_ supported: [String]) -> [String] {
        ordered(supported, by: keyExchangeOrder)
    }

    /// The host key algorithms in libssh2 1.11.1's order, ECDSA first, which
    /// is what every host key this app has stored so far was chosen by.
    ///
    /// libssh2's development branch proposes certificates and then ed25519
    /// first, as OpenSSH does. Harmless for a new host, and a false alarm for
    /// every known one: a host's row keeps **one** key line, so a server that
    /// has both an ECDSA and an ed25519 key — most of them — would present the
    /// other one, and ``SSHSession`` would show the red "host key changed"
    /// panel for a server that has not changed at all. Kept as it was until
    /// the stored key's own algorithm can be put first, which is what OpenSSH
    /// itself does.
    static let hostKeyOrder: [String] = [
        "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
        "ecdsa-sha2-nistp256-cert-v01@openssh.com", "ecdsa-sha2-nistp384-cert-v01@openssh.com",
        "ecdsa-sha2-nistp521-cert-v01@openssh.com",
        "ssh-ed25519", "ssh-ed25519-cert-v01@openssh.com",
        "rsa-sha2-512", "rsa-sha2-256", "rsa-sha2-512-cert-v01@openssh.com", "rsa-sha2-256-cert-v01@openssh.com",
        "ssh-rsa", "ssh-rsa-cert-v01@openssh.com",
    ]

    static func inHostKeyOrder(_ supported: [String]) -> [String] {
        ordered(supported, by: hostKeyOrder)
    }

    /// `supported` in `order`'s order, with what the order does not name
    /// after it in libssh2's own.
    private static func ordered(_ supported: [String], by order: [String]) -> [String] {
        order.filter(supported.contains) + supported.filter { !order.contains($0) }
    }

    /// Applies the preference lists to a session. Must be called *before* the
    /// handshake, which is when libssh2 sends its algorithm proposal.
    ///
    /// Returns what was proposed for the key exchange and the ciphers, for the
    /// handshake trace; and notes there, as JSch does, when the post-quantum
    /// exchange this build is meant to have is missing — the only visible sign
    /// of a silent downgrade.
    @discardableResult
    static func applyPreferences(
        to session: OpaquePointer, allowLegacy: Bool, trace: HandshakeTrace? = nil
    ) -> (keyExchanges: String?, ciphers: String?) {
        let kex = apply(to: session, method: LIBSSH2_METHOD_KEX, legacy: legacyKeyExchanges, allowLegacy: allowLegacy)
        apply(to: session, method: LIBSSH2_METHOD_HOSTKEY, legacy: legacyHostKeys, allowLegacy: allowLegacy)
        let ciphers = apply(to: session, method: LIBSSH2_METHOD_CRYPT_CS, legacy: legacyCiphers, allowLegacy: allowLegacy)
        apply(to: session, method: LIBSSH2_METHOD_CRYPT_SC, legacy: legacyCiphers, allowLegacy: allowLegacy)

        if let trace {
            if let kex { trace.add("client proposal: KEX algorithms: \(kex)") }
            if let ciphers { trace.add("client proposal: ciphers c2s: \(ciphers)") }
            if !(kex ?? "").split(separator: ",").contains("mlkem768x25519-sha256") {
                trace.add("mlkem768x25519-sha256 is not available.")
            }
        }
        return (kex, ciphers)
    }

    /// What to propose, given what libssh2 supports.
    ///
    /// libssh2 returns its list in its own preference order; that order is kept,
    /// the legacy entries go to the back when allowed, and the never-offered ones
    /// are dropped either way.
    static func preference(supported: [String], legacy: Set<String>, allowLegacy: Bool) -> [String] {
        let usable = supported.filter { !neverOffered.contains($0) }
        let modern = usable.filter { !legacy.contains($0) }
        let deprecated = usable.filter { legacy.contains($0) }
        return allowLegacy ? modern + deprecated : modern
    }

    @discardableResult
    private static func apply(
        to session: OpaquePointer,
        method: Int32,
        legacy: Set<String>,
        allowLegacy: Bool
    ) -> String? {
        var supported = supportedAlgorithms(session: session, method: method)
        guard !supported.isEmpty else { return nil }
        if method == LIBSSH2_METHOD_KEX { supported = inKeyExchangeOrder(supported) }
        if method == LIBSSH2_METHOD_HOSTKEY { supported = inHostKeyOrder(supported) }

        let preference = preference(supported: supported, legacy: legacy, allowLegacy: allowLegacy)

        // Never propose an empty list: that would fail the handshake outright.
        // It cannot happen with the libssh2 this app ships, which always has
        // modern algorithms for every method.
        guard !preference.isEmpty else { return nil }

        let list = preference.joined(separator: ",")
        _ = list.withCString {
            libssh2_session_method_pref(session, method, $0)
        }
        return list
    }

    enum Method {
        case keyExchange, hostKey, cipher

        fileprivate var libssh2Method: Int32 {
            switch self {
            case .keyExchange: LIBSSH2_METHOD_KEX
            case .hostKey: LIBSSH2_METHOD_HOSTKEY
            case .cipher: LIBSSH2_METHOD_CRYPT_CS
            }
        }
    }

    /// What this build of libssh2 supports, read from a session that never
    /// connects. For the tests, which cannot see libssh2's constants, and for
    /// checking that the names in the lists above are the library's own.
    static func supportedByThisBuild(_ method: Method) -> [String] {
        guard libssh2_init(0) == 0 else { return [] }
        defer { libssh2_exit() }
        guard let session = libssh2_session_init_ex(nil, nil, nil, nil) else { return [] }
        defer { libssh2_session_free(session) }
        return supportedAlgorithms(session: session, method: method.libssh2Method)
    }

    /// Algorithm names this build of libssh2 actually supports, in its own
    /// preference order.
    static func supportedAlgorithms(session: OpaquePointer, method: Int32) -> [String] {
        var list: UnsafeMutablePointer<UnsafePointer<CChar>?>?
        let count = libssh2_session_supported_algs(session, method, &list)
        guard count > 0, let list else { return [] }

        defer { libssh2_free(session, UnsafeMutableRawPointer(list)) }

        return (0..<Int(count)).compactMap { index in
            list[index].map { String(cString: $0) }
        }
    }
}
