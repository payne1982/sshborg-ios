# libssh2, from its development branch

An experiment, on the `V1_DEV_LIBSSH2` branch: libssh2 built from upstream
`master` at **2f9e833ec463c6d12ca48916b6aada9fb121e140** (29/12/2026) instead of
the 1.11.1 release that `Lakr233/libssh2-spm` 2.0.3 vendors, for the one thing
no release has yet — the hybrid post-quantum key exchange
`mlkem768x25519-sha256` (upstream #1644, April 2026), which needs OpenSSL 3.5
or newer and gets it from `../openssl`, built here from the official
release.

`Vendor/libssh2` is `git archive` of that commit's `src`, `include`, `COPYING`
and `RELEASE-NOTES`, unmodified. `Package.swift` is libssh2-spm's, with the
build-time switches that the next release turns off turned back on, so nothing
a 1.11.1 build could reach becomes unreachable. `LICENSE` is libssh2-spm's
(MIT); libssh2 itself is BSD, in `Vendor/libssh2/COPYING`.
