#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

TOOLS="$(pwd)/.tools"
TARGET="$TOOLS/python-packages"
mkdir -p "$TOOLS"
LOCK="$TOOLS/.python-packages.lock"
LOCK_HELD=0
STAGE=""
BACKUP="$TOOLS/.python-packages.previous.$$"
PYTHON="${DISCSTUDIO_PYTHON:-}"

fail() { printf 'Setup error: %s\n' "$*" >&2; exit 1; }

restore_previous() {
    if [ -d "$BACKUP" ] && [ ! -e "$TARGET" ]; then
        mv "$BACKUP" "$TARGET" || true
    fi
}
cleanup() {
    local status=$?
    trap - EXIT
    restore_previous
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
    fail "Another authoring-package setup is active (or left lock $LOCK). Wait for it to finish; inspect and remove that lock manually only after confirming no setup is running."
fi
LOCK_HELD=1
STAGE="$(mktemp -d "$TOOLS/.python-packages.staging.XXXXXX")"

if [ -z "$PYTHON" ]; then
    for candidate in python3.14 python3.13 python3.12 python3.11 python3; do
        path="$(command -v "$candidate" || true)"
        if [ -n "$path" ] && "$path" -c 'import sys; sys.exit(sys.version_info < (3, 11))' >/dev/null 2>&1; then
            PYTHON="$path"
            break
        fi
    done
else
    PYTHON="$(command -v "$PYTHON" || true)"
fi
[ -n "$PYTHON" ] && [ -x "$PYTHON" ] || fail "Python 3.11+ was not found. Install it or set DISCSTUDIO_PYTHON to its executable."
"$PYTHON" -c 'import sys; assert sys.version_info >= (3, 11), f"Python 3.11 or newer required; found {sys.version.split()[0]}"' \
    || fail "DISCSTUDIO_PYTHON must point to Python 3.11 or newer."

if ! "$PYTHON" -m pip --version >/dev/null 2>&1; then
    fail "pip is unavailable for $PYTHON. Install pip for this interpreter and retry."
fi

# Install into an empty task-owned staging directory, then replace only this
# project's generated package target after validating the pinned contents.
"$PYTHON" -m pip install --disable-pip-version-check --require-hashes --no-deps \
    --target "$STAGE" -r backend/requirements.lock

for required in \
    "$STAGE/bdmvkit" "$STAGE/bdmvkit-0.7.0.dist-info" \
    "$STAGE/udfkit" "$STAGE/udfkit-0.1.0.dist-info"; do
    [ -d "$required" ] || fail "Pinned dependency did not install as expected: $required"
done
for license in \
    "$STAGE/bdmvkit-0.7.0.dist-info/licenses/COPYING" \
    "$STAGE/bdmvkit-0.7.0.dist-info/licenses/COPYING.LESSER" \
    "$STAGE/udfkit-0.1.0.dist-info/licenses/LICENSE" \
    "$STAGE/udfkit-0.1.0.dist-info/licenses/NOTICE"; do
    [ -s "$license" ] || fail "Upstream license/notice missing from installed dependency: $license"
done
PYTHONPATH="$STAGE" "$PYTHON" -c 'import importlib.metadata as m; assert m.version("bdmvkit") == "0.7.0"; assert m.version("udfkit") == "0.1.0"'

if [ -e "$TARGET" ]; then
    [ -d "$TARGET" ] || fail "Package target exists and is not a directory: $TARGET"
    [ ! -e "$BACKUP" ] || fail "Unexpected package backup path already exists: $BACKUP"
    mv "$TARGET" "$BACKUP"
fi
if ! mv "$STAGE" "$TARGET"; then
    restore_previous
    fail "Could not publish the staged authoring packages."
fi
STAGE=""
if [ -d "$BACKUP" ]; then
    if ! rm -rf "$BACKUP"; then
        printf 'Warning: new package set is valid, but previous generated packages remain at %s\n' "$BACKUP" >&2
    fi
fi
printf 'Installed and validated bdmvkit 0.7.0 and udfkit 0.1.0 in %s\n' "$TARGET"
