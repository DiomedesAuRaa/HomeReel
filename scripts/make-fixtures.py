#!/usr/bin/env python3
"""Generate short synthetic test videos. No personal media is accessed."""
from pathlib import Path
import json
import shutil
import subprocess

root = Path(__file__).resolve().parents[1]
output = root / "artifacts" / "fixtures"
output.mkdir(parents=True, exist_ok=True)
ffmpeg = shutil.which("ffmpeg")
if not ffmpeg:
    raise SystemExit("Install FFmpeg first.")
fixtures = [
    ("garden.mp4", "testsrc2=size=1280x720:rate=24000/1001", "sine=frequency=440:sample_rate=48000"),
    ("birthday.mp4", "smptebars=size=1280x720:rate=60000/1001", None),
]
for name, video, audio in fixtures:
    target = output / name
    if target.exists():
        print(f"Keeping existing fixture: {target}")
        continue
    command = [ffmpeg, "-v", "error", "-nostdin", "-n", "-f", "lavfi", "-i", video]
    if audio:
        command += ["-f", "lavfi", "-i", audio]
    command += ["-t", "8", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"]
    if audio:
        command += ["-c:a", "aac", "-b:a", "128k"]
    command += [str(target)]
    subprocess.run(command, check=True)
    print(target)
converted = output / "birthday709.mp4"
if not converted.exists():
    subprocess.run([ffmpeg, "-v", "error", "-nostdin", "-n", "-i", str(output / "birthday.mp4"),
        "-vf", "colorspace=iall=bt470bg:all=bt709", "-c:v", "libx264", "-preset", "ultrafast", "-an", str(converted)], check=True)
(output / "README.txt").write_text(
    "Synthetic fixtures only. Garden: SDR 720p23.976 with audio. "
    "Birthday: SDR 720p59.94 with no audio. Duration: 8 seconds each.\n"
)
