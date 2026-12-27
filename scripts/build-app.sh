#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

DIST="$(pwd)/dist"
APP="$DIST/HomeReel.app"
LEGACY="$DIST/Home Video Studio.app"
mkdir -p "$DIST"
LOCK="$DIST/.HomeReel.app.lock"
LOCK_HELD=0
STAGE=""
PUBLISHED=0
BACKUP="$DIST/.HomeReel.app.previous.$$"
LEGACY_BACKUP="$DIST/.Home Video Studio.app.previous.$$"

fail() { printf 'Build error: %s\n' "$*" >&2; exit 1; }

VERSION="${HOMEREEL_VERSION:-0.17.0}"
BUILD="${HOMEREEL_BUNDLE_BUILD:-${BUNDLE_BUILD:-17}}"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || fail "Invalid HOMEREEL_VERSION: $VERSION"
[[ "$BUILD" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || fail "Invalid bundle build: $BUILD"
BUNDLE_RUNTIME="${HOMEREEL_BUNDLE_RUNTIME:-0}"
RUNTIME=".tools/runtime"
if [ "$BUNDLE_RUNTIME" = 1 ]; then
    for tool in python3 ffmpeg ffprobe; do
        [ -x "$RUNTIME/bin/$tool" ] || fail "Missing bundled runtime executable: $RUNTIME/bin/$tool"
    done
fi

restore_previous() {
    if [ -d "$BACKUP" ] && [ ! -e "$APP" ]; then
        mv "$BACKUP" "$APP" || true
    fi
    if [ -d "$LEGACY_BACKUP" ] && [ ! -e "$LEGACY" ]; then
        mv "$LEGACY_BACKUP" "$LEGACY" || true
    fi
}
cleanup() {
    local status=$?
    trap - EXIT
    if [ "$PUBLISHED" -eq 0 ]; then restore_previous; fi
    if [ -n "${STAGE:-}" ] && [ -d "$STAGE" ]; then
        rm -rf "$STAGE"
    fi
    if [ "$LOCK_HELD" -eq 1 ]; then
        rmdir "$LOCK" 2>/dev/null || true
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! mkdir "$LOCK" 2>/dev/null; then
    fail "Another app build is active (or left lock $LOCK). Wait for it to finish; inspect and remove that lock manually only after confirming no build is running."
fi
LOCK_HELD=1
STAGE="$(mktemp -d "$DIST/.HomeReel.app.staging.XXXXXX")"

PACKAGES=".tools/python-packages"
for required in \
    "$PACKAGES/bdmvkit" "$PACKAGES/bdmvkit-0.7.0.dist-info" \
    "$PACKAGES/udfkit" "$PACKAGES/udfkit-0.1.0.dist-info"; do
    [ -d "$required" ] || fail "Pinned authoring packages are missing at $required. Run scripts/setup-authoring.sh first."
done
grep -qx 'Version: 0.7.0' "$PACKAGES/bdmvkit-0.7.0.dist-info/METADATA" \
    || fail "Expected bdmvkit 0.7.0 metadata; run scripts/setup-authoring.sh."
grep -qx 'Version: 0.1.0' "$PACKAGES/udfkit-0.1.0.dist-info/METADATA" \
    || fail "Expected udfkit 0.1.0 metadata; run scripts/setup-authoring.sh."
for license in \
    "$PACKAGES/bdmvkit-0.7.0.dist-info/licenses/COPYING" \
    "$PACKAGES/bdmvkit-0.7.0.dist-info/licenses/COPYING.LESSER" \
    "$PACKAGES/udfkit-0.1.0.dist-info/licenses/LICENSE" \
    "$PACKAGES/udfkit-0.1.0.dist-info/licenses/NOTICE"; do
    [ -s "$license" ] || fail "A pinned package license/notice is missing: $license"
done

# Release artifacts must not contain the developer's absolute checkout path.
# Map both source-location literals and debug information before compilation.
ROOT="$(pwd -P)"
SWIFT_RELEASE=(swift build --configuration release
    -Xswiftc -file-prefix-map -Xswiftc "$ROOT=/HomeReel"
    -Xswiftc -debug-prefix-map -Xswiftc "$ROOT=/HomeReel")
"${SWIFT_RELEASE[@]}" --product HomeVideoStudio
"${SWIFT_RELEASE[@]}" --product DiscWriteHelper
BIN_DIR="$("${SWIFT_RELEASE[@]}" --show-bin-path)"
EXECUTABLE="$BIN_DIR/HomeVideoStudio"
HELPER="$BIN_DIR/DiscWriteHelper"
CORE_BUNDLE="$BIN_DIR/HomeVideoStudio_DiscCore.bundle"
[ -x "$EXECUTABLE" ] || fail "SwiftPM did not produce $EXECUTABLE"
[ -x "$HELPER" ] || fail "SwiftPM did not produce $HELPER"
[ -d "$CORE_BUNDLE" ] || fail "SwiftPM did not produce $CORE_BUNDLE"

mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources/python-packages" \
    "$STAGE/Contents/Resources/backend"
cp "$EXECUTABLE" "$STAGE/Contents/MacOS/HomeVideoStudio"
cp "$HELPER" "$STAGE/Contents/MacOS/DiscWriteHelper"
# SwiftPM's generated resource accessor locates the bundle via
# Bundle.main.resourceURL in release builds. Strip debug/local symbols before
# signing, and reject any remaining checkout path in either executable.
for binary in "$STAGE/Contents/MacOS/HomeVideoStudio" "$STAGE/Contents/MacOS/DiscWriteHelper"; do
    xcrun strip -S -x "$binary"
    if LC_ALL=C grep -aFq "$ROOT" "$binary"; then
        fail "Checkout path remains in release executable: $binary"
    fi
done
cp -R "$CORE_BUNDLE" "$STAGE/Contents/Resources/"
# Copy only the two pinned pure-Python runtime packages and their dist-info;
# dist-info carries the upstream license and notice files.
cp -R "$PACKAGES/bdmvkit" "$STAGE/Contents/Resources/python-packages/"
cp -R "$PACKAGES/bdmvkit-0.7.0.dist-info" "$STAGE/Contents/Resources/python-packages/"
cp -R "$PACKAGES/udfkit" "$STAGE/Contents/Resources/python-packages/"
cp -R "$PACKAGES/udfkit-0.1.0.dist-info" "$STAGE/Contents/Resources/python-packages/"
cp backend/requirements.lock "$STAGE/Contents/Resources/backend/requirements.lock"
cp THIRD_PARTY_NOTICES.md "$STAGE/Contents/Resources/THIRD_PARTY_NOTICES.md"
if [ "$BUNDLE_RUNTIME" = 1 ]; then
    # Preserve symlinks and executable permissions in the relocatable runtime.
    ditto "$RUNTIME" "$STAGE/Contents/Resources/runtime"
fi
swift assets/branding/generate-icon.swift "$STAGE/Contents/Resources"
# Never ship interpreter bytecode compiled during development; imports from a
# signed bundle must not rely on, or try to replace, those cached files.
find "$STAGE/Contents/Resources/python-packages" -type d -name __pycache__ -prune -exec rm -rf {} +
find "$STAGE/Contents/Resources/python-packages" -type f \( -name '*.pyc' -o -name '*.pyo' \) -delete

cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.homevideostudio.app</string>
<key>CFBundleName</key><string>HomeReel</string>
<key>CFBundleDisplayName</key><string>HomeReel</string>
<key>CFBundleExecutable</key><string>HomeVideoStudio</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>HomeReel.icns</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

chmod -R a+rX "$STAGE"
if [ "$BUNDLE_RUNTIME" = 1 ]; then
    # Sign nested executables and libraries before the enclosing app. Python
    # extension modules have .so names, so detect Mach-O by file contents.
    while IFS= read -r -d '' binary; do
        if file -b "$binary" | grep -q 'Mach-O'; then
            codesign --force --sign - --timestamp=none "$binary"
            codesign --verify --strict "$binary"
        fi
    done < <(find "$STAGE/Contents/Resources/runtime" -type f -print0)
    # Frameworks and nested apps, if present, must be signed after their code.
    while IFS= read -r -d '' nested; do
        codesign --force --sign - --timestamp=none "$nested"
        codesign --verify --strict "$nested"
    done < <(find "$STAGE/Contents/Resources/runtime" -depth -type d \( -name '*.framework' -o -name '*.app' \) -print0)
fi
codesign --force --sign - "$STAGE/Contents/MacOS/DiscWriteHelper"
codesign --force --sign - "$STAGE"
codesign --verify --deep --strict "$STAGE"
/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$STAGE/Contents/Info.plist" >/dev/null
bundle_is() {
    local path="$1" expected_name="$2"
    [ -d "$path" ] && [ ! -L "$path" ] || return 1
    local identifier name executable
    identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$path/Contents/Info.plist" 2>/dev/null || true)"
    name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$path/Contents/Info.plist" 2>/dev/null || true)"
    executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$path/Contents/Info.plist" 2>/dev/null || true)"
    [ "$identifier" = "local.homevideostudio.app" ] &&
        [ "$name" = "$expected_name" ] && [ "$executable" = "HomeVideoStudio" ]
}

# Replace only this app's generated paths. Migrate the previous development
# name transactionally so a successful build leaves no duplicate app bundle.
if [ -e "$APP" ] || [ -L "$APP" ]; then
    bundle_is "$APP" "HomeReel" || fail "Refusing to replace an unrelated app at $APP"
    [ ! -e "$BACKUP" ] || fail "Unexpected backup path already exists: $BACKUP"
    mv "$APP" "$BACKUP"
fi
if [ -e "$LEGACY" ] || [ -L "$LEGACY" ]; then
    bundle_is "$LEGACY" "Home Video Studio" || fail "Refusing to replace an unrelated app at legacy path $LEGACY"
    [ ! -e "$LEGACY_BACKUP" ] || fail "Unexpected legacy backup path already exists: $LEGACY_BACKUP"
    mv "$LEGACY" "$LEGACY_BACKUP"
fi
if ! mv "$STAGE" "$APP"; then
    restore_previous
    fail "Could not publish the staged app bundle."
fi
STAGE=""
PUBLISHED=1
if [ -d "$BACKUP" ]; then
    if ! rm -rf "$BACKUP"; then
        printf 'Warning: new app is valid, but previous generated bundle remains at %s\n' "$BACKUP" >&2
    fi
fi
if [ -d "$LEGACY_BACKUP" ]; then
    if ! rm -rf "$LEGACY_BACKUP"; then
        printf 'Warning: HomeReel was published, but the prior generated bundle remains at %s\n' "$LEGACY_BACKUP" >&2
    fi
fi
printf 'Built and verified %s\n' "$APP"
