// swift-tools-version:5.9
// SPDX-License-Identifier: GPL-3.0-or-later
//
// OpenSSL, built here from the official release by build.sh, for libssh2 and
// for the app. The same package shape openssl-spm had — product and Swift
// module `OpenSSL`, re-exporting the C module `libssl` — so nothing that
// imports it had to change. See README.md.

import PackageDescription

let package = Package(
    name: "OpenSSL",
    products: [
        .library(name: "OpenSSL", targets: ["OpenSSL"]),
    ],
    targets: [
        .target(name: "OpenSSL", dependencies: ["libssl"]),
        // Not in git: build.sh makes it. A checkout without it fails here,
        // at package resolution, rather than somewhere in libssh2.
        .binaryTarget(name: "libssl", path: "libssl.xcframework"),
    ]
)
