#!/usr/bin/env bash
# One command from a clone to a Yingxia build that syncs with your own server.
#
#   SYNC_SERVER=https://mydom547.mooo.com/yx-sync SYNC_TOKEN=... Scripts/build-self.sh tvOS
#
# tvOS | iOS | macOS. Steps are idempotent (the upstream scripts skip finished work), so a failed run
# can simply be repeated. The build is unsigned on purpose: it proves the tree compiles, then Xcode
# signs and installs it to the device with your Apple account.
set -euo pipefail

DEST=${1:-tvOS}
: "${SYNC_SERVER:?set SYNC_SERVER to the yingxia-sync base URL, e.g. https://host/yx-sync}"
: "${SYNC_TOKEN:?set SYNC_TOKEN to the bearer token of the yingxia-sync server}"

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

step() { printf '\n== %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- preflight -------------------------------------------------------------------------------
step "preflight"
for tool in xcodebuild xcodegen mvn python3; do
  command -v "$tool" >/dev/null 2>&1 || die "missing $tool (xcodegen/maven: brew install xcodegen maven)"
done
xcodebuild -version | head -1

if [ -z "${JAVA_HOME:-}" ]; then
  if /usr/libexec/java_home -v 19 >/dev/null 2>&1; then
    JAVA_HOME=$(/usr/libexec/java_home -v 19)
  else
    # A newer JDK builds the Java host fine (the host targets an older release), so fall back rather than stop.
    JAVA_HOME=$(/usr/libexec/java_home 2>/dev/null || true)
    [ -n "$JAVA_HOME" ] && warn "JDK 19 not found; using $JAVA_HOME"
  fi
  [ -n "${JAVA_HOME:-}" ] || die "no JDK found (brew install openjdk@19)"
  export JAVA_HOME
  echo "using JAVA_HOME=$JAVA_HOME"
fi
java -version 2>&1 | head -1

AVAIL=$(df -Pk "$ROOT" | awk 'NR==2 {print int($4/1024/1024)}')
[ "$AVAIL" -ge 8 ] || warn "only ${AVAIL} GB free; the prebuilt runtimes and DerivedData want ~10 GB"

case "$DEST" in
  tvOS)  SCHEME=TVBox-tvOS;  TARGET='generic/platform=tvOS' ;;
  iOS)   SCHEME=TVBox-iOS;   TARGET='generic/platform=iOS' ;;
  macOS) SCHEME=TVBox-macOS; TARGET='platform=macOS' ;;
  *)     die "usage: $0 [tvOS|iOS|macOS]" ;;
esac

# --- runtime hosts (JVM, script host, CPython) ------------------------------------------------
step "Java host"
Scripts/build-java-host.sh
step "script host"
Scripts/build-script-host.sh
step "CPython host"
Scripts/build-python-host.sh

# --- media frameworks -------------------------------------------------------------------------
step "FFmpeg"
Scripts/build-apple-ffmpeg.sh
step "libass"
Scripts/build-apple-libass.sh

# --- on-device Java runtime (iOS/tvOS only) -----------------------------------------------------
# The app force-loads libTVAppleRuntime.a and includes <jni.h>; both come from this cross-compiled
# OpenJDK. It is a long build (OpenJDK mobile), so skip it with SKIP_APPLE_RUNTIME=1 when it is cached.
case "$DEST" in
  tvOS|iOS)
    if [ "${SKIP_APPLE_RUNTIME:-0}" = "1" ] && [ -f "build/AppleRuntime/appletvos/lib/libTVAppleRuntime.a" ]; then
      step "on-device Java runtime (cached)"
    else
      case "$DEST" in
        tvOS) RUNTIME_TARGET=tvos ;;
        iOS)  RUNTIME_TARGET=ios ;;
      esac
      step "on-device Java runtime ($RUNTIME_TARGET)"
      Scripts/package-apple-runtime.sh "$RUNTIME_TARGET"
    fi
    ;;
esac

# --- project + build --------------------------------------------------------------------------
step "Xcode project"
xcodegen generate

step "building $SCHEME (unsigned, sync baked in)"
xcodebuild \
  -project TVBox.xcodeproj \
  -scheme "$SCHEME" \
  -destination "$TARGET" \
  -derivedDataPath "build/self-$DEST" \
  SYNC_SERVER="$SYNC_SERVER" \
  SYNC_TOKEN="$SYNC_TOKEN" \
  CODE_SIGNING_ALLOWED=NO \
  build

PRODUCT=$(find "build/self-$DEST/Build/Products" -maxdepth 2 -name '*.app' -print -quit)
[ -n "$PRODUCT" ] || die "build finished but no .app was found under build/self-$DEST/Build/Products"

step "done"
echo "product: $PRODUCT"
echo "server:  $SYNC_SERVER"
echo
echo "Next: open TVBox.xcodeproj in Xcode, add SYNC_SERVER and SYNC_TOKEN as User-Defined settings,"
echo "pick your team, and Run to the device. Signature life: 7 days free, 1 year paid."
