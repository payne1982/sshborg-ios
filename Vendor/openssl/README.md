# OpenSSL, built from the official release

Until 1.7.0 the app took OpenSSL from
[`Lakr233/openssl-spm`](https://github.com/Lakr233/openssl-spm): a binary
xcframework built by that project's CI and downloaded by SwiftPM. SwiftPM
checks its checksum, which stops the file being swapped after publication,
but nothing tied the binary to OpenSSL's sources — and OpenSSL is where the
SSH keys, the agent's RSA signatures and mosh's encryption all happen. This
package builds it here instead, from the tarball OpenSSL signs.

## Building

On a Mac with Xcode:

```bash
Vendor/openssl/build.sh
```

It downloads the release, refuses it unless its SHA-256 matches the one pinned
in the script, verifies the PGP signature as well when `gpg` has the OpenSSL
key, and builds `libssl.xcframework` here: arm64 for the iPhone, arm64 and
x86_64 for the simulator, deployment target iOS 16.0. The xcframework is not
in git; Xcode fails at package resolution until the script has run.

The shape is the one openssl-spm 3.6 had, so nothing that imports it changed:
`libssl.a` (libssl and libcrypto merged), an `openssl/` header folder that C
reaches as `<openssl/evp.h>`, a module `libssl`, and the Swift product
`OpenSSL` that re-exports it.

Options are OpenSSL's own `ios64-xcrun` and `iossimulator-*-xcrun` targets
with `no-shared no-async no-apps no-tests no-docs` — openssl-spm's, less its
`no-asm`, so AES, SHA-2 and ChaCha20 use the ARMv8 instructions.

## Moving to a new release

1. Download `openssl-X.Y.Z.tar.gz` and `.asc` from
   <https://github.com/openssl/openssl/releases>, and the keys from
   <https://openssl-library.org/source/pubkeys.asc>.
2. `gpg --verify openssl-X.Y.Z.tar.gz.asc openssl-X.Y.Z.tar.gz` must say
   *Good signature*, from a key whose fingerprint that page lists — a new
   key should be signed by the previous one (`gpg --check-sigs`).
3. Put the version, the tarball's `sha256sum` and the signing key's
   fingerprint in `build.sh`, and the version in `StackCheckTests`.
4. Run `build.sh`, then the whole test suite.

## Licence

OpenSSL 3 and later are under the Apache License 2.0; the licence text is in
each release tarball (`LICENSE.txt`).
