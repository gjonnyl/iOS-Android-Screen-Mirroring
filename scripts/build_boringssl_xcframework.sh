#!/usr/bin/env bash
set -euo pipefail

# Builds AdbBoringSSL.xcframework from pinned Google BoringSSL source commit
# (exact commit locked in 00_源代码校验清单.json: 9cffd74fdb65c69506a0ce1b19420a67ad0cb19e)
# Includes macOS / Xcode 26.5 / CMake 4.5+ permanent compatibility fixes:
# - GitHub mirror primary shallow fetch with googlesource fallback
# - Clean cmake cache + -DCMAKE_POLICY_VERSION_MINIMUM=3.5
# - iOS cross-compile -DCMAKE_SYSTEM_PROCESSOR & -DCMAKE_MACOSX_BUNDLE=OFF
# - Dual-path libssl.a / libcrypto.a auto-detection (root & ssl/crypto subdirs)

BORINGSSL_COMMIT="9cffd74fdb65c69506a0ce1b19420a67ad0cb19e"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.build_boringssl"
OUT_XCFRAMEWORK="$ROOT_DIR/OptionalBoringSSL/AdbBoringSSL.xcframework"

command -v cmake >/dev/null || { echo "Error: cmake is required (brew install cmake ninja)"; exit 1; }
command -v ninja >/dev/null || { echo "Error: ninja is required (brew install ninja)"; exit 1; }
command -v xcodebuild >/dev/null || { echo "Error: Xcode command line tools required on macOS"; exit 1; }

mkdir -p "$WORK_DIR"
BORINGSSL_SRC="$WORK_DIR/boringssl"
if [ ! -d "$BORINGSSL_SRC/.git" ]; then
  rm -rf "$BORINGSSL_SRC"
  mkdir -p "$BORINGSSL_SRC"
  cd "$BORINGSSL_SRC"
  git init
  git remote add github https://github.com/google/boringssl.git
  git remote add upstream https://boringssl.googlesource.com/boringssl
  echo "==> Fetching pinned BoringSSL commit $BORINGSSL_COMMIT (GitHub primary, googlesource fallback)..."
  if ! git fetch --depth 1 github "$BORINGSSL_COMMIT"; then
    echo "GitHub fetch failed, falling back to boringssl.googlesource.com..."
    git fetch --depth 1 upstream "$BORINGSSL_COMMIT"
  fi
  git checkout FETCH_HEAD
else
  cd "$BORINGSSL_SRC"
  if [ "$(git rev-parse HEAD 2>/dev/null || true)" != "$BORINGSSL_COMMIT" ]; then
    git remote set-url github https://github.com/google/boringssl.git 2>/dev/null || git remote add github https://github.com/google/boringssl.git
    git remote set-url upstream https://boringssl.googlesource.com/boringssl 2>/dev/null || git remote add upstream https://boringssl.googlesource.com/boringssl
    if ! git fetch --depth 1 github "$BORINGSSL_COMMIT"; then
      git fetch --depth 1 upstream "$BORINGSSL_COMMIT"
    fi
    git checkout FETCH_HEAD
  fi
fi

# 1. Host macOS native build & cryptographic self-test of AdbBoringSSLBridge.c
echo "==> Running host macOS native BoringSSL C bridge self-test..."
HOST_BUILD="$WORK_DIR/build_host_macos"
rm -rf "$HOST_BUILD"
cmake -S "$BORINGSSL_SRC" -B "$HOST_BUILD" -G Ninja \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF
cmake --build "$HOST_BUILD" --target ssl crypto

HOST_SSL_LIB="$HOST_BUILD/libssl.a"; [ -f "$HOST_SSL_LIB" ] || HOST_SSL_LIB="$HOST_BUILD/ssl/libssl.a"
HOST_CRYPTO_LIB="$HOST_BUILD/libcrypto.a"; [ -f "$HOST_CRYPTO_LIB" ] || HOST_CRYPTO_LIB="$HOST_BUILD/crypto/libcrypto.a"
[ -f "$HOST_SSL_LIB" ] && [ -f "$HOST_CRYPTO_LIB" ] || { echo "Error: Host libssl.a/libcrypto.a not found in $HOST_BUILD"; exit 1; }

cat > "$HOST_BUILD/selftest_main.c" << 'EOF'
#include <stdio.h>
#include "AdbBoringSSLBridge.h"
int main(void) {
    if (adb_boringssl_self_test() != 1) {
        fprintf(stderr, "FAIL: adb_boringssl_self_test() failed!\n");
        return 1;
    }
    printf("PASS: adb_boringssl_self_test() verified BoringSSL SPAKE2 Alice<->Bob agreement!\n");
    return 0;
}
EOF

clang -O2 \
  -I"$BORINGSSL_SRC/include" \
  -I"$ROOT_DIR/OptionalBoringSSL/CBridge" \
  "$ROOT_DIR/OptionalBoringSSL/CBridge/AdbBoringSSLBridge.c" \
  "$HOST_BUILD/selftest_main.c" \
  "$HOST_SSL_LIB" \
  "$HOST_CRYPTO_LIB" \
  -lc++ -o "$HOST_BUILD/selftest_bin"
"$HOST_BUILD/selftest_bin"

# 2. Build iOS device slice (iphoneos arm64)
build_slice() {
  local SDK="$1"
  local ARCH="$2"
  local BUILD_DIR="$WORK_DIR/build_${SDK}_${ARCH}"
  local SYSROOT
  SYSROOT="$(xcrun --sdk "$SDK" --show-sdk-path)"

  rm -rf "$BUILD_DIR"
  cmake -S "$BORINGSSL_SRC" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_SYSTEM_PROCESSOR="$ARCH" \
    -DCMAKE_MACOSX_BUNDLE=OFF \
    -DCMAKE_OSX_SYSROOT="$SYSROOT" \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF

  cmake --build "$BUILD_DIR" --target ssl crypto

  local SSL_LIB="$BUILD_DIR/libssl.a"; [ -f "$SSL_LIB" ] || SSL_LIB="$BUILD_DIR/ssl/libssl.a"
  local CRYPTO_LIB="$BUILD_DIR/libcrypto.a"; [ -f "$CRYPTO_LIB" ] || CRYPTO_LIB="$BUILD_DIR/crypto/libcrypto.a"
  [ -f "$SSL_LIB" ] && [ -f "$CRYPTO_LIB" ] || { echo "Error: iOS libssl.a/libcrypto.a not found in $BUILD_DIR"; exit 1; }

  local BRIDGE_OBJ="$BUILD_DIR/AdbBoringSSLBridge.o"
  xcrun --sdk "$SDK" clang -arch "$ARCH" -miphoneos-version-min=16.0 -O2 \
    -I"$BORINGSSL_SRC/include" \
    -I"$ROOT_DIR/OptionalBoringSSL/CBridge" \
    -c "$ROOT_DIR/OptionalBoringSSL/CBridge/AdbBoringSSLBridge.c" \
    -o "$BRIDGE_OBJ"

  local COMBINED_LIB="$BUILD_DIR/libAdbBoringSSL.a"
  libtool -static -o "$COMBINED_LIB" \
    "$BRIDGE_OBJ" \
    "$SSL_LIB" \
    "$CRYPTO_LIB"
}

build_slice "iphoneos" "arm64"

HEADERS_DIR="$WORK_DIR/headers"
rm -rf "$HEADERS_DIR" "$OUT_XCFRAMEWORK"
mkdir -p "$HEADERS_DIR"
cp "$ROOT_DIR/OptionalBoringSSL/CBridge/AdbBoringSSLBridge.h" "$HEADERS_DIR/"
cat > "$HEADERS_DIR/module.modulemap" << 'EOF'
module AdbBoringSSL {
    header "AdbBoringSSLBridge.h"
    export *
}
EOF

xcodebuild -create-xcframework \
  -library "$WORK_DIR/build_iphoneos_arm64/libAdbBoringSSL.a" \
  -headers "$HEADERS_DIR" \
  -output "$OUT_XCFRAMEWORK"

echo "✓ Built & verified $OUT_XCFRAMEWORK (BoringSSL commit $BORINGSSL_COMMIT)"
