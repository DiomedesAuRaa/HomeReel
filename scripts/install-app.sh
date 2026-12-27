#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

SOURCE="$(pwd)/dist/HomeReel.app"
TARGET="${HOMEREEL_INSTALL_TARGET:-/Applications/HomeReel.app}"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --target)
            [ "$#" -ge 2 ] || { printf 'Install error: --target needs a path.\n' >&2; exit 2; }
            TARGET="$2"
            shift 2
            ;;
        -h|--help)
            printf 'Usage: scripts/install-app.sh [--target /Applications/HomeReel.app]\n'
            exit 0
            ;;
        *)
            printf 'Install error: unknown argument %s\n' "$1" >&2
            exit 2
            ;;
    esac
done

case "$TARGET" in
    /*) ;;
    *) TARGET="$(pwd)/$TARGET" ;;
esac
TARGET="${TARGET%/}"
PARENT="${TARGET%/*}"
NAME="${TARGET##*/}"
if [ -z "$PARENT" ]; then PARENT="/"; fi
[ "$NAME" = "HomeReel.app" ] || { printf 'Install error: target must be named HomeReel.app.\n' >&2; exit 2; }
[ -d "$PARENT" ] || { printf 'Install error: target folder does not exist: %s\n' "$PARENT" >&2; exit 1; }
PARENT="$(cd "$PARENT" && pwd -P)"
TARGET="$PARENT/$NAME"
LEGACY="$PARENT/Home Video Studio.app"
[ -w "$PARENT" ] || { printf 'Install error: cannot write to %s. Choose a writable target or run with administrator access.\n' "$PARENT" >&2; exit 1; }
[ "$TARGET" != "$SOURCE" ] || { printf 'Install error: target must differ from the staged build at %s.\n' "$SOURCE" >&2; exit 1; }

fail() { printf 'Install error: %s\n' "$*" >&2; exit 1; }
bundle_field() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true
}
bundle_is() {
    local path="$1" expected_name="$2"
    [ -d "$path" ] && [ ! -L "$path" ] || return 1
    [ "$(bundle_field "$path" CFBundleIdentifier)" = "local.homevideostudio.app" ] &&
        [ "$(bundle_field "$path" CFBundleName)" = "$expected_name" ] &&
        [ "$(bundle_field "$path" CFBundleExecutable)" = "HomeVideoStudio" ]
}

[ -d "$SOURCE" ] || fail "Build the staged HomeReel.app first with scripts/build-app.sh."
bundle_is "$SOURCE" "HomeReel" || fail "Staged app has unexpected identity: $SOURCE"
[ -x "$SOURCE/Contents/MacOS/HomeVideoStudio" ] || fail "Staged app executable is missing."
[ -s "$SOURCE/Contents/Resources/HomeReel.icns" ] || fail "Staged HomeReel icon is missing. Rebuild the app."
codesign --verify --deep --strict "$SOURCE" || fail "Staged app signature is invalid. Rebuild the app."

LOCK="$PARENT/.HomeReel.app.install.lock"
LOCK_HELD=0
STAGE_ROOT=""
STAGE=""
PUBLISHED=0
BACKUP="$PARENT/.HomeReel.app.previous.$$"
LEGACY_BACKUP="$PARENT/.Home Video Studio.app.previous.$$"
restore_previous() {
    if [ -d "$BACKUP" ] && [ ! -e "$TARGET" ]; then mv "$BACKUP" "$TARGET" || true; fi
    if [ -d "$LEGACY_BACKUP" ] && [ ! -e "$LEGACY" ]; then mv "$LEGACY_BACKUP" "$LEGACY" || true; fi
}
cleanup() {
    local status=$?
    trap - EXIT
    if [ "$PUBLISHED" -eq 0 ]; then restore_previous; fi
    if [ -n "$STAGE_ROOT" ] && [ -d "$STAGE_ROOT" ]; then rm -rf "$STAGE_ROOT"; fi
    if [ "$LOCK_HELD" -eq 1 ]; then rmdir "$LOCK" 2>/dev/null || true; fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! mkdir "$LOCK" 2>/dev/null; then
    if [ -e "$LOCK" ]; then
        fail "Another HomeReel install is active (or left lock $LOCK). Wait for it to finish; inspect and remove a stale lock manually only after confirming no install is running."
    fi
    fail "Cannot create the install lock in $PARENT. Check write permission or choose a writable target."
fi
LOCK_HELD=1

# Never overwrite an unrelated application. The old product name is migrated
# only when its bundle identifier, name and executable identify our own build.
if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
    bundle_is "$TARGET" "HomeReel" || fail "Refusing to overwrite an unrelated app at $TARGET"
fi
if [ -e "$LEGACY" ] || [ -L "$LEGACY" ]; then
    bundle_is "$LEGACY" "Home Video Studio" || fail "Refusing to remove an unrelated app at legacy path $LEGACY"
fi
[ ! -e "$BACKUP" ] || fail "Unexpected app backup already exists: $BACKUP"
[ ! -e "$LEGACY_BACKUP" ] || fail "Unexpected legacy backup already exists: $LEGACY_BACKUP"

STAGE_ROOT="$(mktemp -d "$PARENT/.HomeReel.app.installing.XXXXXX")"
STAGE="$STAGE_ROOT/HomeReel.app"
/usr/bin/ditto "$SOURCE" "$STAGE"
bundle_is "$STAGE" "HomeReel" || fail "Copied app identity check failed."
codesign --verify --deep --strict "$STAGE" || fail "Copied app signature verification failed."

if [ -e "$TARGET" ]; then mv "$TARGET" "$BACKUP"; fi
if [ -e "$LEGACY" ]; then mv "$LEGACY" "$LEGACY_BACKUP"; fi
if ! mv "$STAGE" "$TARGET"; then
    restore_previous
    fail "Could not publish HomeReel to $TARGET."
fi
STAGE=""
PUBLISHED=1
rmdir "$STAGE_ROOT" || true
STAGE_ROOT=""

if [ -d "$BACKUP" ] && ! rm -rf "$BACKUP"; then
    printf 'Warning: HomeReel installed, but previous generated HomeReel remains at %s\n' "$BACKUP" >&2
fi
if [ -d "$LEGACY_BACKUP" ] && ! rm -rf "$LEGACY_BACKUP"; then
    printf 'Warning: HomeReel installed, but prior generated app remains at %s\n' "$LEGACY_BACKUP" >&2
fi
printf 'Installed and verified %s\n' "$TARGET"
