#!/usr/bin/env bash
set -euo pipefail

# Reproducible macOS build script for ScrcpyKit-120Hz v2.3.0
# Modes:
#   ./scripts/build_ipa_macos.sh --mode unsigned [--enable-boringssl]
#   ./scripts/build_ipa_macos.sh --mode self-sign --team-id YOUR_APPLE_TEAM_ID [--bundle-id com.yourname.scrcpy120] [--enable-boringssl]

MODE="unsigned"
TEAM_ID=""
BUNDLE_ID="com.scrcpy.ios.app"
ENABLE_BORINGSSL="${ENABLE_BORINGSSL:-0}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --team-id) TEAM_ID="$2"; shift 2 ;;
    --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
    --enable-boringssl) ENABLE_BORINGSSL=1; shift ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
mkdir -p "$BUILD_DIR"

chmod +x "$ROOT_DIR/scripts/"*.sh

echo "==> Environment versions:"
xcodebuild -version
swift --version

XCODEGEN_SPEC="project.yml"
if [ "$ENABLE_BORINGSSL" = "1" ]; then
  echo "==> Building verified AdbBoringSSL.xcframework for standalone on-device SPAKE2/STLS..."
  "$ROOT_DIR/scripts/build_boringssl_xcframework.sh"
  XCODEGEN_SPEC="project.boringssl.yml"
fi

if command -v xcodegen >/dev/null 2>&1; then
  echo "==> Generating ScrcpyiOS.xcodeproj from $XCODEGEN_SPEC..."
  (cd "$ROOT_DIR" && xcodegen generate --spec "$XCODEGEN_SPEC")
elif [ "$ENABLE_BORINGSSL" = "1" ]; then
  echo "Error: xcodegen is required when --enable-boringssl is set (brew install xcodegen)"
  exit 1
fi

echo "==> Running Swift automated test suite (ScrcpyTests + XCTest)..."
(cd "$ROOT_DIR" && swift run ScrcpyTests)
(cd "$ROOT_DIR" && swift test)

verify_built_app() {
  local APP_PATH="$1"
  echo "==> Verifying Info.plist ProMotion & Bonjour keys inside built .app:"
  /usr/libexec/PlistBuddy -c "Print :CADisableMinimumFrameDurationOnPhone" "$APP_PATH/Info.plist"
  /usr/libexec/PlistBuddy -c "Print :CADisableMinimumFrameDuration" "$APP_PATH/Info.plist"
  /usr/libexec/PlistBuddy -c "Print :NSBonjourServices" "$APP_PATH/Info.plist"

  if [ "$ENABLE_BORINGSSL" = "1" ]; then
    echo "==> Verifying real BoringSSL SPAKE2/TLS symbols/strings linked into ScrcpyApp binary (Release-strip safe):"
    local FOUND_SYMBOLS
    FOUND_SYMBOLS="$((nm -gU "$APP_PATH/ScrcpyApp" 2>/dev/null || true; strings "$APP_PATH/ScrcpyApp" 2>/dev/null || true) \
      | grep -E "adb_boringssl_self_test|adb_tls_export_keying_material|adb_spake2_create_client|adb pair client" \
      | head -n 10 || true)"
    if [ -z "$FOUND_SYMBOLS" ]; then
      echo "ERROR: Required AdbBoringSSL C bridge symbols/markers were NOT found in ScrcpyApp binary!"
      exit 1
    fi
    echo "$FOUND_SYMBOLS"
    echo "✓ Confirmed AdbBoringSSL C bridge linkage in executable."
  fi
}

if [ "$MODE" = "unsigned" ]; then
  echo "==> Archiving Release iOS app (UNSIGNED — MUST be legally self-signed before installing on stock iPhone)..."
  xcodebuild -project "$ROOT_DIR/ScrcpyiOS.xcodeproj" \
    -scheme ScrcpyApp \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "$BUILD_DIR/ScrcpyKit-120Hz.xcarchive" \
    archive \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY=""

  APP_BUNDLE="$BUILD_DIR/ScrcpyKit-120Hz.xcarchive/Products/Applications/ScrcpyApp.app"
  verify_built_app "$APP_BUNDLE"

  rm -rf "$BUILD_DIR/Payload" "$BUILD_DIR/ScrcpyKit-120Hz-v2.3.0-UNSIGNED.ipa"
  mkdir -p "$BUILD_DIR/Payload"
  cp -R "$APP_BUNDLE" "$BUILD_DIR/Payload/"
  (cd "$BUILD_DIR" && zip -qry ScrcpyKit-120Hz-v2.3.0-UNSIGNED.ipa Payload)

  shasum -a 256 "$BUILD_DIR/ScrcpyKit-120Hz-v2.3.0-UNSIGNED.ipa" | tee "$BUILD_DIR/ScrcpyKit-120Hz-v2.3.0-UNSIGNED.ipa.sha256"
  echo "⚠️  NOTE: ScrcpyKit-120Hz-v2.3.0-UNSIGNED.ipa is UNSIGNED and CANNOT be installed directly on stock iOS until legally self-signed."

elif [ "$MODE" = "self-sign" ]; then
  if [ -z "$TEAM_ID" ]; then
    echo "Error: --team-id YOUR_APPLE_TEAM_ID is required for --mode self-sign"
    exit 1
  fi

  echo "==> Archiving & exporting legally self-signed Release IPA for Team $TEAM_ID ($BUNDLE_ID)..."
  xcodebuild -project "$ROOT_DIR/ScrcpyiOS.xcodeproj" \
    -scheme ScrcpyApp \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "$BUILD_DIR/ScrcpyKit-120Hz-Signed.xcarchive" \
    archive \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
    CODE_SIGN_STYLE=Automatic \
    CODE_SIGNING_ALLOWED=YES \
    CODE_SIGNING_REQUIRED=YES \
    -allowProvisioningUpdates

  verify_built_app "$BUILD_DIR/ScrcpyKit-120Hz-Signed.xcarchive/Products/Applications/ScrcpyApp.app"

  cat > "$BUILD_DIR/ExportOptions.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>development</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>stripSwiftSymbols</key>
    <true/>
</dict>
</plist>
EOF

  xcodebuild -exportArchive \
    -archivePath "$BUILD_DIR/ScrcpyKit-120Hz-Signed.xcarchive" \
    -exportPath "$BUILD_DIR/export" \
    -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist" \
    -allowProvisioningUpdates

  SIGNED_IPA="$(find "$BUILD_DIR/export" -name '*.ipa' | head -n 1)"
  cp "$SIGNED_IPA" "$BUILD_DIR/ScrcpyKit-120Hz-v2.3.0-SelfSigned.ipa"
  shasum -a 256 "$BUILD_DIR/ScrcpyKit-120Hz-v2.3.0-SelfSigned.ipa" | tee "$BUILD_DIR/ScrcpyKit-120Hz-v2.3.0-SelfSigned.ipa.sha256"
  echo "✓ Legally self-signed IPA ready: $BUILD_DIR/ScrcpyKit-120Hz-v2.3.0-SelfSigned.ipa"
else
  echo "Error: Unsupported mode '$MODE' (expected 'unsigned' or 'self-sign')"
  exit 1
fi
