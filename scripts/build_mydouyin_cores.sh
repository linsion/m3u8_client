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

find_android_ndk_clang() {
  local triple="$1"
  local api="${ANDROID_API:-21}"
  local ndk_dir="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
  if [[ -z "$ndk_dir" && -n "${ANDROID_HOME:-}" && -d "$ANDROID_HOME/ndk" ]]; then
    ndk_dir="$(find "$ANDROID_HOME/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1 || true)"
  fi
  if [[ -z "$ndk_dir" && -n "${ANDROID_SDK_ROOT:-}" && -d "$ANDROID_SDK_ROOT/ndk" ]]; then
    ndk_dir="$(find "$ANDROID_SDK_ROOT/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1 || true)"
  fi
  if [[ -z "$ndk_dir" || ! -d "$ndk_dir/toolchains/llvm/prebuilt" ]]; then
    return 1
  fi
  local host_dir
  host_dir="$(find "$ndk_dir/toolchains/llvm/prebuilt" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
  local clang_path="$host_dir/bin/${triple}${api}-clang"
  if [[ -x "$clang_path" ]]; then
    echo "$clang_path"
    return 0
  fi
  return 1
}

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
  local cgo_enabled="0"
  local extra_env=()
  if [[ "$goos" == "android" ]]; then
    case "$goarch" in
      arm64)
        out_file="./android/app/src/main/jniLibs/arm64-v8a/libmydouyinweb.so"
        ;;
      arm)
        out_file="./android/app/src/main/jniLibs/armeabi-v7a/libmydouyinweb.so"
        local arm_cc=""
        if arm_cc="$(find_android_ndk_clang armv7a-linux-androideabi)"; then
          cgo_enabled="1"
          extra_env+=("CC=$arm_cc" "GOARM=7")
        else
          echo "Skipping android/arm: Android NDK clang (armv7a-linux-androideabi) not found."
          return 0
        fi
        ;;
      amd64)
        out_file="./android/app/src/main/jniLibs/x86_64/libmydouyinweb.so"
        local amd64_cc=""
        if amd64_cc="$(find_android_ndk_clang x86_64-linux-android)"; then
          cgo_enabled="1"
          extra_env+=("CC=$amd64_cc")
        else
          echo "Skipping android/amd64: Android NDK clang (x86_64-linux-android) not found."
          return 0
        fi
        ;;
    esac
    mkdir -p "$(dirname "$out_file")"
  fi
  local web_ver
  web_ver="$(awk -F '"' '/"version"/ {print $4; exit}' "$SRC_DIR/mygo.json" 2>/dev/null || echo "dev")"
  echo "Building $out_file (version=$web_ver, cgo=$cgo_enabled) ..."
  (
    cd "$SRC_DIR"
    env CGO_ENABLED="$cgo_enabled" GOOS="$goos" GOARCH="$goarch" ${extra_env[@]+"${extra_env[@]}"} \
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
