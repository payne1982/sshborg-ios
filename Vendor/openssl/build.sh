#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds libssl.xcframework — OpenSSL for the iPhone and the simulator — from
# the official release tarball. Run it on a Mac with Xcode, from anywhere:
#
#     Vendor/openssl/build.sh
#
# It writes Vendor/openssl/libssl.xcframework, which Package.swift next to it
# serves to libssh2 and to the app. See README.md for why this exists and how
# to move to a new OpenSSL.

set -euo pipefail

# The release, and the SHA-256 of its tarball. The hash was checked against
# the release's PGP signature (gpg --verify), made by the OpenSSL signing
# subkey C46ED3F2CBEFDA1FDAADA44264ED7B1DCCE71CB2 of
#   B146 647E 45A7 B339 47AB  226B 2A2C 87D1 6169 2D40  OpenSSL <openssl@openssl.org>
# which is itself signed by the previous release key
#   BA54 73A2 B058 7B07 FB27  CF2D 2160 94DF D0CB 81EF
# Both are in https://openssl-library.org/source/pubkeys.asc.
VERSION=4.1.1
SHA256=cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62
SIGNING_KEY=B146647E45A7B33947AB226B2A2C87D161692D40

# The app's deployment target.
MIN_IOS=16.0

# OpenSSL's own iOS targets, assembly included. The options are openssl-spm's,
# which the app shipped with until 1.7.0, except that it added no-asm: no
# command-line tools, no tests, no shared libraries, and no async (iOS has no
# makecontext).
OPTIONS="no-shared no-async no-apps no-tests no-docs"

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/libssl.xcframework"
WORK="$(mktemp -d -t sshborg-openssl)"
trap 'rm -rf "$WORK"' EXIT

TARBALL="openssl-$VERSION.tar.gz"
URL="https://github.com/openssl/openssl/releases/download/openssl-$VERSION/$TARBALL"

echo "==> downloading $TARBALL"
curl -sSfL -o "$WORK/$TARBALL" "$URL"

ACTUAL="$(shasum -a 256 "$WORK/$TARBALL" | awk '{print $1}')"
if [[ "$ACTUAL" != "$SHA256" ]]; then
    echo "!! SHA-256 mismatch: expected $SHA256, got $ACTUAL" >&2
    exit 1
fi
echo "==> SHA-256 matches"

# The signature too, where gpg is installed and already trusts the key.
# Without gpg the pinned hash above is what vouches for the tarball.
if command -v gpg >/dev/null 2>&1 && gpg --list-keys "$SIGNING_KEY" >/dev/null 2>&1; then
    curl -sSfL -o "$WORK/$TARBALL.asc" "$URL.asc"
    gpg --verify "$WORK/$TARBALL.asc" "$WORK/$TARBALL"
    echo "==> PGP signature verified"
else
    echo "==> no gpg with the OpenSSL key here; relying on the pinned SHA-256"
fi

# build <target> <sdk> <min-version flag> <slice dir>
build() {
    local target=$1 sdk=$2 minflag=$3 slice=$4
    echo "==> $target"
    rm -rf "$WORK/src"
    mkdir -p "$WORK/src"
    tar xzf "$WORK/$TARBALL" -C "$WORK/src" --strip-components 1
    (
        cd "$WORK/src"
        ./Configure "$target" $OPTIONS "$minflag=$MIN_IOS" \
            --prefix="$WORK/$slice" --libdir=lib > "$WORK/$slice.configure.log"
        make -j"$(sysctl -n hw.ncpu)" build_libs > "$WORK/$slice.make.log" 2>&1
        make install_dev > "$WORK/$slice.install.log"
    )
    # One archive, as openssl-spm shipped it: libssl and libcrypto merged.
    libtool -static -o "$WORK/$slice/libssl-merged.a" \
        "$WORK/$slice/lib/libssl.a" "$WORK/$slice/lib/libcrypto.a"
}

build ios64-xcrun               iphoneos        -mios-version-min           device
build iossimulator-arm64-xcrun  iphonesimulator -mios-simulator-version-min sim-arm64
build iossimulator-x86_64-xcrun iphonesimulator -mios-simulator-version-min sim-x86_64

# The headers are generated per target. The two simulator slices share one set
# in the xcframework, so they have to agree; the device has its own.
if ! diff -r "$WORK/sim-arm64/include" "$WORK/sim-x86_64/include" > /dev/null; then
    echo "!! the arm64 and x86_64 simulator headers differ:" >&2
    diff -r "$WORK/sim-arm64/include" "$WORK/sim-x86_64/include" >&2 || true
    exit 1
fi

mkdir -p "$WORK/sim"
lipo -create "$WORK/sim-arm64/libssl-merged.a" "$WORK/sim-x86_64/libssl-merged.a" \
    -output "$WORK/sim/libssl.a"
mv "$WORK/device/libssl-merged.a" "$WORK/device/libssl.a"

# Headers the way openssl-spm 3.6 laid them out: an openssl/ folder, so C sees
# <openssl/evp.h>, and a module map naming every header, so Swift sees the
# module `libssl`.
headers() {
    local from=$1 to=$2
    mkdir -p "$to"
    cp -R "$from/include/openssl" "$to/"
    {
        echo "module libssl {"
        (cd "$to" && find openssl -name '*.h' | LC_ALL=C sort) | while read -r h; do
            echo "    header \"$h\""
        done
        echo "    export *"
        echo "}"
    } > "$to/module.modulemap"
}
headers "$WORK/device" "$WORK/device/headers"
headers "$WORK/sim-arm64" "$WORK/sim/headers"

rm -rf "$OUT"
xcodebuild -create-xcframework \
    -library "$WORK/device/libssl.a" -headers "$WORK/device/headers" \
    -library "$WORK/sim/libssl.a" -headers "$WORK/sim/headers" \
    -output "$OUT" > /dev/null

echo "==> $OUT"
for lib in "$OUT"/*/libssl.a; do
    lipo -info "$lib"
done
