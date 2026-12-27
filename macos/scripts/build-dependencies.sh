#!/usr/bin/env bash
# GitHub macOS runners ship bottles built for the runner OS, newer than our deployment target.
set -euo pipefail
: "${DORMCAST_DEPS:?Set DORMCAST_DEPS to a dedicated absolute build directory}"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CFLAGS="-O2 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
export CXXFLAGS="$CFLAGS"
prefix="$DORMCAST_DEPS"
jobs="$(sysctl -n hw.logicalcpu)"
mkdir -p "$prefix/licenses"
cd "$(mktemp -d)"
curl -fsSL --retry 3 -o opus.tar.gz https://ftp.osuosl.org/pub/xiph/releases/opus/opus-1.6.1.tar.gz ||
    curl -fsSL --retry 3 -o opus.tar.gz https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz
echo "6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1  opus.tar.gz" | shasum -a 256 -c -
tar xzf opus.tar.gz
(
    cd opus-1.6.1
    ./configure --prefix="$prefix" --disable-shared --enable-static --disable-doc --disable-extra-programs
    make -s -j"$jobs"
    make -s install
    cp COPYING "$prefix/licenses/Opus.txt"
)
curl -fsSL --retry 3 -o openssl.tar.gz https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz
echo "809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03  openssl.tar.gz" | shasum -a 256 -c -
tar xzf openssl.tar.gz
(
    cd openssl-3.5.10
    ./Configure darwin64-arm64-cc no-shared no-tests no-docs --prefix="$prefix" --libdir=lib
    make -s -j"$jobs" build_libs
    make -s install_dev
    cp LICENSE.txt "$prefix/licenses/OpenSSL.txt"
)
