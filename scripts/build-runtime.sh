#!/bin/bash
# Build the native, relocatable HomeReel runtime. Requires Xcode CLI tools.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd -P)"
TOOLS="$ROOT/.tools"
CACHE="$TOOLS/runtime-downloads"
TARGET="$TOOLS/runtime"
SOURCE_ARCHIVE="$TOOLS/HomeReel-runtime-sources.tar.gz"
LOCK="$TOOLS/.runtime-build.lock"
mkdir -p "$CACHE"
fail() { printf 'Runtime build error: %s\n' "$*" >&2; exit 1; }
mkdir "$LOCK" 2>/dev/null || fail "Another runtime build holds $LOCK"
WORK=""
STAGE=""
BACKUP="$TOOLS/.runtime.previous.$$"
cleanup() {
    local status=$?
    trap - EXIT
    if [ -d "$BACKUP" ] && [ ! -e "$TARGET" ]; then mv "$BACKUP" "$TARGET" || true; fi
    [ -z "$WORK" ] || rm -rf "$WORK"
    [ -z "$STAGE" ] || rm -rf "$STAGE"
    rmdir "$LOCK" 2>/dev/null || true
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
[ "$(uname -s)" = Darwin ] || fail "This script builds native macOS binaries."
case "$(uname -m)" in
    arm64)
        PY_ARCH=aarch64
        PY_SHA=8f49cf65aeaf5f9e412ba809c8fd298bdd062e51995dcbe68fc566d70495ead4 ;;
    x86_64)
        PY_ARCH=x86_64
        PY_SHA=b97d29d167d50b9e266b853edfcf8a2ff7923fb063cdf72c7e8f62e4ea9fc2f6 ;;
    *) fail "Unsupported architecture: $(uname -m)" ;;
esac
for tool in xcrun clang make curl tar shasum otool; do
    command -v "$tool" >/dev/null || fail "Missing build tool $tool. Install Xcode command line tools."
done
xcrun --show-sdk-path >/dev/null || fail "Xcode SDK unavailable."
PY_FILE="cpython-3.12.16+20261215-${PY_ARCH}-apple-darwin-install_only.tar.gz"
FF_FILE=ffmpeg-8.0.1.tar.xz
X264_COMMIT=c24e06c2e184345ceb33eb20a15d1024d9fd3497
X_FILE="x264-${X264_COMMIT}.tar.gz"
FF_SHA=05ee0b03119b45c0bdb4df654b96802e909e0a752f72e4fe3794f487229e5a41
X_SHA=090d730e867fc63631782a1287974635d1237d0fa7c6fd1d09fd543620a56689
fetch() {
    local name="$1" url="$2" hash="$3" actual
    if [ ! -f "$CACHE/$name" ]; then
        curl -fL --retry 3 -o "$CACHE/$name.part" "$url"
        mv "$CACHE/$name.part" "$CACHE/$name"
    fi
    actual="$(shasum -a 256 "$CACHE/$name" | awk '{print $1}')"
    [ "$actual" = "$hash" ] || fail "SHA-256 mismatch for $name; remove the cached file and retry."
}
fetch "$PY_FILE" "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/${PY_FILE/+/%2B}" "$PY_SHA"
fetch "$FF_FILE" "https://ffmpeg.org/releases/$FF_FILE" "$FF_SHA"
fetch "$X_FILE" "https://codeload.github.com/mirror/x264/tar.gz/$X264_COMMIT" "$X_SHA"

# Keep build paths short and free of spaces for upstream configure scripts.
WORK="$(mktemp -d /tmp/homereel-runtime.XXXXXX)"
STAGE="$(mktemp -d "$TOOLS/.runtime.staging.XXXXXX")"
tar -xf "$CACHE/$PY_FILE" -C "$WORK"
mv "$WORK/python" "$STAGE/python"
chmod 755 "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/licenses"
ln -s ../python/bin/python3 "$STAGE/bin/python3"
cp "$STAGE/python/lib/python3.12/LICENSE.txt" "$STAGE/licenses/Python-LICENSE.txt"

tar -xf "$CACHE/$FF_FILE" -C "$WORK"
tar -xf "$CACHE/$X_FILE" -C "$WORK"
PREFIX="$WORK/prefix"
export MACOSX_DEPLOYMENT_TARGET=14.0
export SDKROOT="$(xcrun --show-sdk-path)"
JOBS="$(sysctl -n hw.ncpu)"
(
    cd "$WORK/x264-$X264_COMMIT"
    EXTRA=()
    # x86 assembly requires NASM. Keep the build independent of Homebrew.
    if [ "$(uname -m)" = x86_64 ]; then EXTRA+=(--disable-asm); fi
    ./configure --prefix="$PREFIX" --enable-static --disable-cli "${EXTRA[@]+"${EXTRA[@]}"}"
    make -j "$JOBS"
    make install
)
# A minimal pkg-config interface for the one explicitly enabled external
# library. All other optional third-party libraries are disabled below.
cat > "$WORK/pkg-config" <<'PKG'
#!/bin/bash
set -eu
case " $* " in
    *" --version "*) echo 1.0 ;;
    *" x264 "*) ;;
    *) exit 1 ;;
esac
case " $* " in
    *" --version "*) ;;
    *" --exists "*) ;;
    *" --cflags "*) echo "-I$RUNTIME_PREFIX/include" ;;
    *" --libs "*) echo "-L$RUNTIME_PREFIX/lib -lx264 -lm -lpthread" ;;
    *" --variable=includedir "*) echo "$RUNTIME_PREFIX/include" ;;
    *) exit 1 ;;
esac
PKG
chmod +x "$WORK/pkg-config"
export RUNTIME_PREFIX="$PREFIX"
(
    cd "$WORK/ffmpeg-8.0.1"
    ./configure --prefix="$PREFIX" --pkg-config="$WORK/pkg-config" \
        --disable-autodetect --enable-zlib --enable-gpl --enable-libx264 \
        --disable-shared --enable-static --disable-doc --disable-debug --disable-ffplay
    make -j "$JOBS"
    make install
)
cp "$PREFIX/bin/ffmpeg" "$PREFIX/bin/ffprobe" "$STAGE/bin/"
cp "$WORK/ffmpeg-8.0.1/COPYING.GPLv2" "$WORK/ffmpeg-8.0.1/COPYING.GPLv3" \
   "$WORK/ffmpeg-8.0.1/COPYING.LGPLv2.1" "$WORK/ffmpeg-8.0.1/COPYING.LGPLv3" "$STAGE/licenses/"
cp "$WORK/ffmpeg-8.0.1/LICENSE.md" "$STAGE/licenses/FFmpeg-LICENSE.md"
cp "$WORK/x264-$X264_COMMIT/COPYING" "$STAGE/licenses/x264-COPYING"
cp "$WORK/x264-$X264_COMMIT/AUTHORS" "$STAGE/licenses/x264-AUTHORS"
for binary in "$STAGE/bin/ffmpeg" "$STAGE/bin/ffprobe"; do
    # Only Apple system libraries/frameworks may remain dynamically linked.
    if otool -L "$binary" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/usr/lib/|/System/Library/)' ; then
        fail "Non-system dependency in $binary"
    fi
done
"$STAGE/bin/python3" -I -c 'import sys, ssl, sqlite3, subprocess; assert sys.version_info[:2] == (3, 12)'
"$STAGE/bin/ffmpeg" -hide_banner -encoders 2>&1 | grep -q 'libx264'
"$STAGE/bin/ffmpeg" -hide_banner -encoders 2>&1 | grep -q 'pcm_bluray'
"$STAGE/bin/ffmpeg" -hide_banner -h filter=scale 2>&1 | grep -q reset_sar
"$STAGE/bin/ffprobe" -version >/dev/null

# Ship this archive alongside releases containing the GPL binaries. It includes
# the exact upstream source archives and the build script used for these binaries.
mkdir -p "$WORK/sources"
cp "$CACHE/$FF_FILE" "$CACHE/$X_FILE" "$WORK/sources/"
mkdir -p "$WORK/sources/scripts"
cp "$ROOT/scripts/build-runtime.sh" "$WORK/sources/scripts/"
cat > "$WORK/sources/README.txt" <<EOF
HomeReel runtime corresponding source
FFmpeg 8.0.1: https://ffmpeg.org/releases/$FF_FILE
x264: https://github.com/mirror/x264/commit/$X264_COMMIT
The build script records exact configuration, source URLs and SHA-256 hashes.
To rebuild on macOS with Xcode command line tools, extract this archive into
an empty directory, create .tools/runtime-downloads, and copy the two included
source tarballs there. Run scripts/build-runtime.sh from the extracted directory.
The script downloads the pinned Python distribution and verifies every SHA-256.
The included sources can also be built directly using the configure commands
in the script.
EOF
tar -czf "$WORK/sources.tar.gz" -C "$WORK/sources" .
mv "$WORK/sources.tar.gz" "$SOURCE_ARCHIVE"
if [ -e "$TARGET" ]; then mv "$TARGET" "$BACKUP"; fi
mv "$STAGE" "$TARGET"
STAGE=""
[ ! -d "$BACKUP" ] || rm -rf "$BACKUP"
printf 'Runtime: %s\nCorresponding source: %s\n' "$TARGET" "$SOURCE_ARCHIVE"
