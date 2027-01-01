# libssh2, from its development branch

An experiment, on the `V1_DEV_LIBSSH2` branch: libssh2 built from upstream
`master` at **2f9e833ec463c6d12ca48916b6aada9fb121e140** (29/12/2026) instead of
the 1.11.1 release that `Lakr233/libssh2-spm` 2.0.3 vendors, for the one thing
no release has yet — the hybrid post-quantum key exchange
`mlkem768x25519-sha256` (upstream #1644, April 2026), which needs OpenSSL 3.5
or newer and gets it from `openssl-spm` 4.1.

`Vendor/libssh2` is `git archive` of that commit's `src`, `include`, `COPYING`
and `RELEASE-NOTES`, unmodified. The one addition is
`Vendor/libssh2/openssl-framework-headers`: openssl-spm 4.x ships OpenSSL as
`libssl.framework` (3.6 was a bare static library with an `openssl/` header
folder), and a framework's headers are reached as `<libssl/openssl/evp.h>`,
not the `<openssl/evp.h>` libssh2 writes. Each file there forwards one of the
13 headers libssh2 includes; a new `#include <openssl/...>` upstream needs one
more. `Package.swift` is libssh2-spm's, with the
build-time switches that the next release turns off turned back on, so nothing
a 1.11.1 build could reach becomes unreachable. `LICENSE` is libssh2-spm's
(MIT); libssh2 itself is BSD, in `Vendor/libssh2/COPYING`.
