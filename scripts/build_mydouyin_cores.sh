#!/usr/bin/env bash
set -euo pipefail

# Cross-platform builder for MyDouyin backend binaries consumed by m3u8_client.
# Requires Go 1.27.3+ (matching github.com/linsion/MyDouyin go.mod).
#
# Usage:
#   ./scripts/build_mydouyin_cores.sh [path-to-MyDouyin-repo] [output-dir]
#   MYDOUYIN_TARGETS="darwin/arm64 linux/amd64 windows/amd64" ./scripts/build_mydouyin_cores.sh

SRC_DIR="${1:-../MyDouyin}"
OUT_DIR="${2:-./dist/mydouyin}"
TARGETS="${MYDOUYIN_TARGETS:-darwin/arm64 darwin/amd64 linux/amd64 linux/arm64 windows/amd64 windows/arm64}"

if [[ ! -f "$SRC_DIR/go.mod" ]]; then
  echo "Error: MyDouyin repo not found at '$SRC_DIR'."
  echo "Clone first: git clone https://github.com/linsion/MyDouyin \"$SRC_DIR\""
  exit 1
fi

GO_VER="$(go version 2>/dev/null || true)"
if [[ -z "$GO_VER" ]]; then
  echo "Error: Go toolchain not found in PATH."
  exit 1
fi
echo "Using $GO_VER"

REQUIRED_GO="$(awk '/^go /{print $2}' "$SRC_DIR/go.mod")"
echo "MyDouyin requires Go >= $REQUIRED_GO"

mkdir -p "$OUT_DIR"

build_target() {
  local pkg="$1"
  local bin_base="$2"
  local goos="$3"
  local goarch="$4"
  local ext=""
  if [[ "$goos" == "windows" ]]; then
    ext=".exe"
  fi
  local out_file="$OUT_DIR/${bin_base}-${goos}-${goarch}${ext}"
  if [[ "$goos" == "android" && "$goarch" == "arm64" ]]; then
    out_file="./android/app/src/main/jniLibs/arm64-v8a/libmydouyinweb.so"
    mkdir -p "$(dirname "$out_file")"
  fi
  local web_ver
  web_ver="$(awk -F '"' '/"version"/ {print $4; exit}' "$SRC_DIR/mygo.json" 2>/dev/null || echo "dev")"
  echo "Building $out_file (version=$web_ver) ..."
  (
    cd "$SRC_DIR"
    CGO_ENABLED=0 GOOS="$goos" GOARCH="$goarch" \
      go build -tags mydouyin_web -trimpath \
      -ldflags="-s -w -X douyin/internal/webclient.Version=${web_ver}" \
      -o "$(cd "$OLDPWD" && pwd)/$out_file" "$pkg"
  )
}

for target in $TARGETS; do
  goos="${target%/*}"
  goarch="${target#*/}"
  if [[ "$goos" == "ios" && "$goarch" == "arm64" ]]; then
    echo "Building iOS embedded c-archive (libmydouyinweb.a) ..."
    IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
    IOS_CC="$(xcrun --sdk iphoneos --find clang)"
    WEB_VER="$(awk -F '"' '/"version"/ {print $4; exit}' "$SRC_DIR/mygo.json" 2>/dev/null || echo "dev")"
    mkdir -p "$SRC_DIR/cmd/mydouyin-ios-bridge"
    cp "./scripts/mydouyin_ios_bridge.go" "$SRC_DIR/cmd/mydouyin-ios-bridge/main.go"
    (
      cd "$SRC_DIR"
      CGO_ENABLED=1 GOOS=ios GOARCH=arm64 \
        CC="$IOS_CC" \
        CGO_CFLAGS="-isysroot $IOS_SDK -arch arm64 -miphoneos-version-min=15.0 -fembed-bitcode=off" \
        CGO_LDFLAGS="-isysroot $IOS_SDK -arch arm64 -miphoneos-version-min=15.0" \
        go build -buildmode=c-archive -tags mydouyin_web -trimpath \
        -ldflags="-s -w -X douyin/internal/webclient.Version=${WEB_VER}" \
        -o "$(cd "$OLDPWD" && pwd)/ios/Runner/libmydouyinweb.a" ./cmd/mydouyin-ios-bridge
    )
    cat > "./ios/Flutter/MyDouyinLocal.xcconfig" << 'EOF'
OTHER_LDFLAGS = $(inherited) -force_load $(SRCROOT)/Runner/libmydouyinweb.a -lresolv -framework Security -framework CoreFoundation -Wl,-exported_symbol,_MyDouyinStartLocal -Wl,-exported_symbol,_MyDouyinStopLocal -Wl,-exported_symbol,_MyDouyinIsRunning -Wl,-exported_symbol,_MyDouyinFreeString
EOF
    continue
  fi
  build_target "./cmd/mydouyin-web" "mydouyin-web" "$goos" "$goarch"
done

echo "Done! Binaries written to $OUT_DIR"
echo ""
echo "Optional mobile/TV embedded cores (requires Go >= $REQUIRED_GO + gomobile/NDK/Xcode):"
echo "  Android / Android TV (.aar): cd \"$SRC_DIR\" && gomobile bind -target=android -o tvcore.aar ./cmd/tvcore"
echo "  iOS / iPadOS (.xcframework): cd \"$SRC_DIR\" && gomobile bind -target=ios -o ioscore.xcframework ./cmd/ioscore"
