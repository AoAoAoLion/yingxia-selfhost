#!/usr/bin/env bash
# Build an unsigned device app (or unsigned macOS test app). Device IPA sync settings
# are applied by configure-selfhost-ipa.py to the packaging copy, not passed to Xcode.
set -euo pipefail

DEST=${1:-tvOS}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
step() { printf '\n== %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

case "$DEST" in
  tvOS) SDK=appletvos; RUNTIME_TARGET=tvos; TARGET='generic/platform=tvOS' ;;
  iOS) SDK=iphoneos; RUNTIME_TARGET=ios; TARGET='generic/platform=iOS' ;;
  macOS) SDK=macosx; TARGET='platform=macOS' ;;
  *) die "usage: $0 [tvOS|iOS|macOS]" ;;
esac

step "preflight"
for tool in xcodebuild xcodegen xcrun mvn python3 cmake; do
  command -v "$tool" >/dev/null 2>&1 || die "missing $tool"
done
xcodebuild -version
xcrun --sdk "$SDK" --show-sdk-version
if [ -z "${JAVA_HOME:-}" ]; then
  JAVA_HOME=$(/usr/libexec/java_home -v 19 2>/dev/null || /usr/libexec/java_home -v 21 2>/dev/null) || die "JDK 19 or 21 is required"
  export JAVA_HOME
fi

step "Java host"
Scripts/build-java-host.sh
# XcodeGen generates the Mac target alongside the device schemes and needs its resource directories.
step "desktop Node and CPython hosts"
Scripts/build-script-host.sh
Scripts/build-python-host.sh
if [ "$DEST" != "macOS" ]; then
  step "device Java runtime"
  RUNTIME_DIR="build/AppleRuntime/$SDK"
  if [ "${USE_PACKAGED_RUNTIMES:-0}" != 1 ] || [ ! -f "$RUNTIME_DIR/lib/libTVAppleRuntime.a" ]; then
    Scripts/package-apple-runtime.sh "$RUNTIME_TARGET"
  fi
  Scripts/check-apple-runtime.sh "$RUNTIME_DIR"
  step "device Python runtime"
  if [ "${USE_PACKAGED_RUNTIMES:-0}" != 1 ] || [ ! -f "build/ApplePython/$SDK/Frameworks/Python.framework/Python" ]; then
    Scripts/build-apple-python.sh "$RUNTIME_TARGET"
  fi
  step "device Node runtime"
  Scripts/fetch-node-mobile.sh
fi

step "media frameworks"
# MPV builds FFmpeg and libass first. SwiftPM also needs SherpaOnnx's XCFramework path to exist.
Scripts/build-apple-mpv.sh
Scripts/build-apple-sherpa-onnx.sh

step "Xcode project"
xcodegen generate

step "building TVBox-$DEST (unsigned)"
# Upstream Release configuration requires the upstream publisher's private-script vault.
# Build Debug for personal sideloading without that vault or provisioned signing identities.
xcodebuild \
  -project TVBox.xcodeproj \
  -scheme "TVBox-$DEST" \
  -configuration Debug \
  -destination "$TARGET" \
  -derivedDataPath "build/self-$DEST" \
  CODE_SIGNING_ALLOWED=NO \
  build

PRODUCT=$(find "build/self-$DEST/Build/Products" -maxdepth 2 -name '*.app' -print -quit)
[ -n "$PRODUCT" ] || die "build finished but no .app was found under build/self-$DEST/Build/Products"
printf 'Unsigned product: %s\n' "$PRODUCT"
