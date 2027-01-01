// swift-tools-version:6.0

// SSHBorg: Lakr233/libssh2-spm 2.0.3's manifest, with libssh2 taken from its
// development branch instead of the 1.11.1 release — commit 2f9e833
// (29/12/2026) — for the hybrid post-quantum key exchange
// mlkem768x25519-sha256, which no release has yet. See README.md here.

import PackageDescription

let package = Package(
    name: "CSSH2",
    platforms: [
        .iOS(.v12),
        .macOS(.v10_13),
        .tvOS(.v12),
        .watchOS(.v5),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "CSSH2", targets: ["CSSH2"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Lakr233/openssl-spm.git", from: "4.1.1"),
    ],
    targets: [
        .target(
            name: "CSSH2",
            dependencies: [
                .product(name: "OpenSSL", package: "openssl-spm"),
            ],
            path: "Vendor/libssh2",
            exclude: [
                "src/CMakeLists.txt",
                "src/Makefile.am",
                "src/Makefile.inc",
                "src/libssh2.rc",
                "src/libssh2_config_cmake.h.in",
                "src/HACKING-CRYPTO.md",
            ],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                // SSHBorg: everything 1.11.1 had on, back on. The next
                // libssh2 release turns these off at build time; this app
                // decides what to offer in SSHAlgorithms, and the legacy
                // switch relies on the SHA-1 exchanges, the CBC ciphers and
                // the old MACs still being there to ask for.
                .define("LIBSSH2_RSA_SHA1_ENABLE"),
                .define("LIBSSH2_KEX_SHA1_ENABLE"),
                .define("LIBSSH2_DSA_ENABLE"),
                .define("LIBSSH2_HMAC_SHA1_ENABLE"),
                .define("LIBSSH2_MD5_ENABLE"),
                .define("LIBSSH2_MD5_PEM_ENABLE"),
                .define("LIBSSH2_3DES_ENABLE"),
                .define("LIBSSH2_HMAC_RIPEMD_ENABLE"),
                .define("LIBSSH2_BLOWFISH_ENABLE"),
                .define("LIBSSH2_RC4_ENABLE"),
                .define("LIBSSH2_CAST_ENABLE"),

                // Crypto backend. openssl-spm 4.x packages OpenSSL as
                // libssl.framework, so <openssl/evp.h> has to be forwarded to
                // <libssl/openssl/evp.h>; the headers doing that are here.
                .headerSearchPath("openssl-framework-headers"),
                .define("HAVE_LIBSSL"),
                .define("LIBSSH2_OPENSSL"),

                // Compression support
                .define("HAVE_LIBZ"),
                .define("LIBSSH2_HAVE_ZLIB"),

                // Standard C headers
                .define("STDC_HEADERS"),
                .define("HAVE_STDLIB_H"), // Added
                .define("HAVE_STDIO_H"),
                .define("HAVE_INTTYPES_H"),
                .define("HAVE_UNISTD_H"),

                // Memory functions
                .define("HAVE_ALLOCA"),
                .define("HAVE_ALLOCA_H"),
                // REMOVED: HAVE_MEMSET_S (causes compilation errors)

                // Network headers
                .define("HAVE_ARPA_INET_H"),
                .define("HAVE_NETINET_IN_H"),
                .define("HAVE_SYS_SOCKET_H"),
                .define("HAVE_SYS_UN_H"),

                // System headers
                .define("HAVE_SYS_IOCTL_H"),
                .define("HAVE_SYS_PARAM_H"),
                .define("HAVE_SYS_SELECT_H"),
                .define("HAVE_SYS_TIME_H"),
                .define("HAVE_SYS_UIO_H"),

                // I/O and time functions
                .define("HAVE_GETTIMEOFDAY"),
                .define("HAVE_SELECT"),
                .define("HAVE_SNPRINTF"),
                .define("HAVE_STRTOLL"),

                // Non-blocking socket support
                .define("HAVE_O_NONBLOCK"),
                .define("HAVE_FIONBIO"), // Added
            ],
            linkerSettings: [
                .linkedLibrary("z"), // Added - explicit zlib linking
            ]
        ),
    ],
    cLanguageStandard: .c11 // Changed from cxxLanguageStandard
)
