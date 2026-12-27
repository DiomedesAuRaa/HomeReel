#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Package an already-built app. This script does not build, install or publish.
APP="$(pwd)/dist/HomeReel.app"
OUT="$(pwd)/dist/releases"
fail() { printf 'Packaging error: %s\n' "$*" >&2; exit 1; }
[ -d "$APP" ] || fail "Build dist/HomeReel.app first."
PLIST="$APP/Contents/Info.plist"
PLIST_BUDDY=/usr/libexec/PlistBuddy
plist_value() { "$PLIST_BUDDY" -c "Print :$1" "$PLIST"; }
[ "$(plist_value CFBundleIdentifier)" = local.homevideostudio.app ] || fail "Unexpected bundle identifier."
[ "$(plist_value CFBundleName)" = HomeReel ] || fail "Unexpected bundle name."
[ "$(plist_value CFBundleExecutable)" = HomeVideoStudio ] || fail "Unexpected executable."
codesign --verify --deep --strict "$APP" || fail "App signature verification failed."
signature="$(codesign -d --verbose=4 "$APP" 2>&1)"
case "$signature" in
    *"Signature=adhoc"*) ;;
    *) fail "Expected an ad hoc signature. This packaging workflow does not notarize apps." ;;
esac

VERSION="$(plist_value CFBundleShortVersionString)"
case "$VERSION" in ''|*[!0-9.]*|.*|*.) fail "Invalid version: $VERSION" ;; esac
ARCHS="$(lipo -archs "$APP/Contents/MacOS/HomeVideoStudio")"
HELPER_ARCHS="$(lipo -archs "$APP/Contents/MacOS/DiscWriteHelper")"
[ "$ARCHS" = "$HELPER_ARCHS" ] || fail "App and helper architectures differ."
case "$ARCHS" in
    arm64|x86_64) ARCH="$ARCHS" ;;
    "x86_64 arm64"|"arm64 x86_64") ARCH=universal ;;
    *) fail "Unsupported architecture list: $ARCHS" ;;
esac

mkdir -p "$OUT"
LOCK="$OUT/.package-release.lock"
mkdir "$LOCK" 2>/dev/null || fail "Another packaging operation is active, or its lock remains at $LOCK."
STAGE=""
cleanup() {
    local status=$?
    trap - EXIT
    if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi
    rmdir "$LOCK" 2>/dev/null || true
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
STAGE="$(mktemp -d "$OUT/.release-staging.XXXXXX")"
NAME="HomeReel-${VERSION}-macOS-${ARCH}.zip"
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$APP" "$STAGE/$NAME"
(cd "$STAGE" && shasum -a 256 "$NAME" > "$NAME.sha256" && shasum -a 256 -c "$NAME.sha256")
mv -f "$STAGE/$NAME" "$OUT/$NAME"
mv -f "$STAGE/$NAME.sha256" "$OUT/$NAME.sha256"
printf 'Packaged %s\nChecksum %s\n' "$OUT/$NAME" "$OUT/$NAME.sha256"
printf 'Signature: ad hoc. The app is not notarized.\n'
