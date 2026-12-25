#!/usr/bin/env bash
set -euo pipefail

# Builds official scrcpy-server v5.2 (Android 17 / API 37.2 CINNAMON_BUN + Vivo/iQOO audio workarounds)
# directly from the preserved 03_scrcpy_Official source archive and installs it into ScrcpyKit-120Hz Resources.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OFFICIAL_SCRCPY_DIR="${1:-$ROOT_DIR/../originals_extracted/03_scrcpy_Official}"

if [ ! -d "$OFFICIAL_SCRCPY_DIR/server" ]; then
  echo "Error: Could not find official scrcpy source at: $OFFICIAL_SCRCPY_DIR"
  exit 1
fi

echo "==> Building scrcpy-server v5.2 from $OFFICIAL_SCRCPY_DIR ..."
cd "$OFFICIAL_SCRCPY_DIR"
./gradlew :server:assembleRelease

BUILT_APK="$OFFICIAL_SCRCPY_DIR/server/build/outputs/apk/release/server-release-unsigned.apk"
if [ ! -f "$BUILT_APK" ]; then
  echo "Error: Expected server APK not found at $BUILT_APK"
  exit 1
fi

SHA="$(shasum -a 256 "$BUILT_APK" | awk '{print $1}')"
echo "==> Built scrcpy-server-v5.2 SHA-256: $SHA"

cp "$BUILT_APK" "$ROOT_DIR/Sources/ScrcpyKit/Resources/scrcpy-server-v5.2.jar"
cp "$BUILT_APK" "$ROOT_DIR/Sources/ScrcpyApp/Resources/scrcpy-server-v5.2.jar"

echo "✓ Installed scrcpy-server-v5.2.jar into Sources/ScrcpyKit/Resources and Sources/ScrcpyApp/Resources."
echo "  Note: ScrcpyServerCatalog automatically detects v5.2 and matches CLI version '5.2'."
