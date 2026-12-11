#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GO_DIR="$ROOT_DIR/go_core"
BUILD_DIR="$GO_DIR/build/ios"
HEADERS_DIR="$BUILD_DIR/headers"
OUT_XCFW="$ROOT_DIR/ios_app/Frameworks/PveBridge.xcframework"

# 1. Bundle offline noVNC + xterm.js assets into go_core before go:embed builds.
bash "$ROOT_DIR/scripts/fetch_web_assets.sh"

# 2. Clean previous output.
rm -rf "$BUILD_DIR" "$OUT_XCFW"
mkdir -p "$HEADERS_DIR" "$(dirname "$OUT_XCFW")"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
CC_PATH="$(xcrun --sdk iphoneos --find clang)"

echo "Building go_core for iOS arm64 (SDK: $SDK_PATH)..."
pushd "$GO_DIR" >/dev/null
go mod tidy

BUILD_TAGS="ios"
if [ "${USE_MIN_TSNET_TAGS:-0}" = "1" ]; then
  EXTRA_TAGS="$(go run tailscale.com/cmd/featuretags --min --tsnet 2>/dev/null | tr -d '\r\n' || true)"
  if [ -n "$EXTRA_TAGS" ]; then
    BUILD_TAGS="ios,$EXTRA_TAGS"
  fi
fi
echo "Using Go build tags: $BUILD_TAGS"

CGO_ENABLED=1 \
GOOS=ios \
GOARCH=arm64 \
CC="$CC_PATH" \
CGO_CFLAGS="-isysroot $SDK_PATH -arch arm64 -miphoneos-version-min=16.0" \
CGO_LDFLAGS="-isysroot $SDK_PATH -arch arm64 -miphoneos-version-min=16.0" \
  go build \
  -trimpath \
  -tags="$BUILD_TAGS" \
  -ldflags="-s -w" \
  -buildmode=c-archive \
  -o "$BUILD_DIR/libpvebridge.a" \
  ./cmd/bridge
popd >/dev/null

cp "$BUILD_DIR/libpvebridge.h" "$HEADERS_DIR/libpvebridge.h"
cat > "$HEADERS_DIR/module.modulemap" <<'EOF'
module PveBridge {
    header "libpvebridge.h"
    export *
}
EOF

echo "Packaging PveBridge.xcframework..."
xcodebuild -create-xcframework \
  -library "$BUILD_DIR/libpvebridge.a" \
  -headers "$HEADERS_DIR" \
  -output "$OUT_XCFW"

echo "Successfully created $OUT_XCFW"
