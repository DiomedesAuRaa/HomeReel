#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-$PWD/dist/HomeReel.app}"
ROOT="$APP/Contents/Resources"
TOOLS="$ROOT/runtime/bin"
codesign --verify --deep --strict "$APP"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
clean() { env -i PATH=/usr/bin:/bin HOME="$tmp" TMPDIR="$tmp" "$@"; }
clean "$TOOLS/python3" -I -B -c '
import importlib.metadata, pathlib, ssl, sys
stdlib = pathlib.Path(ssl.__file__).resolve()
runtime = pathlib.Path(sys.argv[1]).resolve().parent / "runtime"
assert stdlib.is_relative_to(runtime)
sys.path.insert(0, sys.argv[1])
import bdmvkit, udfkit
assert importlib.metadata.version("bdmvkit") == "0.7.0"
assert importlib.metadata.version("udfkit") == "0.1.0"
' "$ROOT/python-packages"
clean "$TOOLS/ffmpeg" -hide_banner -loglevel error -f lavfi -i testsrc2=size=128x72:rate=24 -f lavfi -i anullsrc=r=48000:cl=stereo -vf scale=128:72:reset_sar=1 -c:v libx264 -c:a pcm_bluray -t 1 -f mpegts -mpegts_m2ts_mode 1 "$tmp/test.m2ts"
clean "$TOOLS/ffprobe" -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$tmp/test.m2ts" | awk '$0 ~ /^h264/ {found=1} END {exit !found}'
clean "$TOOLS/ffmpeg" -hide_banner -loglevel error -f lavfi -i color=c=blue:s=128x72 -frames:v 1 -c:v png "$tmp/menu.png"
clean "$TOOLS/ffmpeg" -hide_banner -loglevel error -i "$tmp/menu.png" -f null -
printf 'Bundled Python, authoring packages, video encoder and probe passed with a clean environment.\n'
