#!/usr/bin/env python3
"""End-to-end authoring acceptance using synthetic media and independent libbluray."""
from pathlib import Path
import hashlib
import json
import re
import subprocess
import tempfile
import os

ROOT = Path(__file__).resolve().parents[1]
ARTIFACTS = ROOT / "artifacts"
CLI = Path(os.environ["DISCSTUDIO_CLI"]) if os.environ.get("DISCSTUDIO_CLI") else Path(subprocess.check_output(["swift", "build", "--package-path", str(ROOT), "--show-bin-path"], text=True).strip()) / "discstudio"
INSPECT = ARTIFACTS / "inspect-disc"

def run(args):
    result = subprocess.run([str(x) for x in args], capture_output=True, text=True, timeout=180)
    if result.returncode:
        raise RuntimeError(f"Command failed: {args}\n{result.stdout}\n{result.stderr}")
    return result.stdout

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def exported(project, destination):
    log = run([CLI, "export", project, destination])
    match = re.search(r"^Exported: (.+)$", log, re.M)
    assert match, log
    return Path(match.group(1))

def navigation(iso, name, keys, expected):
    trace = run([INSPECT, iso] + keys)
    (iso.parent / f"navigation-{name}.log").write_text(trace)
    actual = [int(x) for x in re.findall(r"EVENT PLAYLIST (\d+)", trace)]
    assert actual == expected, f"{name}: expected playlists {expected}, got {actual}\n{trace}"
    assert "errors=0" in trace and "OVERLAY draw" in trace
    return trace

def main():
    ARTIFACTS.mkdir(exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="acceptance-", dir=ARTIFACTS))
    sources = [ARTIFACTS / "fixtures/garden.mp4", ARTIFACTS / "fixtures/birthday709.mp4"]
    original = {str(p): digest(p) for p in sources}
    project = output / "Acceptance.homedisc"
    run([CLI, "create", project] + sources)
    base = json.loads(project.read_text())
    for title in base["titles"]:
        title["chapters"] = title["chapters"][:1] + [
            {"id": str(__import__("uuid").uuid4()), "name": "The middle", "time": 2},
            {"id": str(__import__("uuid").uuid4()), "name": "The ending", "time": 5}
        ]
    reports = []
    for profile, width, height, fps in [
        ("hd1080p23976", 1920, 1080, 24000/1001),
        ("hd1080p24", 1920, 1080, 24),
        ("hd720p5994", 1280, 720, 60000/1001),
        ("hd720p50", 1280, 720, 50),
    ]:
        print(f"Checking {profile}…", flush=True)
        model = dict(base); model["profile"] = profile
        project.write_text(json.dumps(model, indent=2))
        folder = output / profile; folder.mkdir()
        iso = exported(project, folder)
        report = json.loads((iso.parent / "build-report.json").read_text())
        assert report["image"]["path"] == str(iso)
        assert report["image"]["udf_revision"] == "2.50"
        assert report["summary"]["chapters"] == [3, 3]
        navigation(iso, "play-all", ["enter"], [4, 3, 4])
        navigation(iso, "second-video", ["down", "enter", "down", "enter", "enter"], [4, 5, 7, 2, 4])
        chapter = navigation(iso, "chapter-2", ["down", "enter", "enter", "down", "down", "enter"], [4, 5, 6, 1, 4])
        times = [int(x)/90000 for x in re.findall(r"EVENT SEEK \d+ time=(\d+)", chapter)]
        assert times and abs(times[0]-2) < 0.15, f"Chapter did not start near 2 seconds: {times}"
        navigation(iso, "focus-wrap", ["up", "enter"], [4, 5])
        for index in (1, 2):
            stream = iso.parent / "disc/BDMV/STREAM" / f"{index:05d}.m2ts"
            probe = json.loads(run(["ffprobe", "-v", "error", "-show_streams", "-of", "json", stream]))
            video = next(x for x in probe["streams"] if x["codec_type"] == "video")
            audio = next(x for x in probe["streams"] if x["codec_type"] == "audio")
            rate = video["avg_frame_rate"].split("/")
            assert video["width"] == width and video["height"] == height
            assert abs(int(rate[0])/int(rate[1])-fps) < 0.001
            assert video["codec_name"] == "h264" and video["pix_fmt"] == "yuv420p"
            assert audio["codec_name"] == "pcm_bluray" and audio["channels"] == 2 and audio["sample_rate"] == "48000"
            run(["ffmpeg", "-v", "error", "-nostdin", "-i", stream, "-map", "0:v:0", "-map", "0:a:0", "-f", "null", "-"])
        # A second export must reuse only verified completed media.
        retry = exported(project, folder)
        assert "Reusing completed video" in (retry.parent / "progress.txt").read_text()
        if profile == "hd1080p23976":
            cached = next((folder / ".homevideostudio-cache").glob("*.m2ts"))
            cached.write_bytes(b"damaged test cache")
            repaired = exported(project, folder)
            assert "Rebuilding damaged cache" in (repaired.parent / "progress.txt").read_text()
            navigation(repaired, "cache-repair", ["enter"], [4, 3, 4])
        report["independent_navigation_tested"] = True
        report["independent_library"] = "libbluray 1.5.0 / libudfread 1.2.0"
        (iso.parent / "build-report.json").write_text(json.dumps(report, indent=2))
        receipt = json.loads((iso.parent / "export-receipt.json").read_text())
        assert receipt["isoSHA256"] == digest(iso)
        reports.append({"profile": profile, "iso": str(iso), "iso_sha256": digest(iso), "bytes": iso.stat().st_size, "navigation": "passed", "decode": "passed", "retry": "passed"})
    # Individual-title chaining is separate from the Play All playlist.
    model = dict(base); model["endBehavior"] = "nextTitle"; model["profile"] = "hd1080p23976"
    project.write_text(json.dumps(model))
    chaining = exported(project, output)
    navigation(chaining, "next-title", ["down", "enter", "enter", "enter"], [4, 5, 6, 1, 2, 4])
    # Cancel during fresh encoding and ensure no partial cache artifacts survive.
    cancel_dir = output / "cancel"; cancel_dir.mkdir()
    cancelled = run([CLI, "cancel-export", project, cancel_dir])
    assert "Cancellation acknowledged." in cancelled
    assert not list(cancel_dir.rglob("*.part.m2ts")), "Partial encode survived cancellation"
    assert not list(cancel_dir.rglob("disc.iso")), "Final ISO published by cancelled export"
    for worker in cancel_dir.rglob("worker.json"):
        pid = json.loads(worker.read_text())["pid"]
        try: os.kill(pid, 0)
        except ProcessLookupError: pass
        else: raise AssertionError(f"Cancelled worker {pid} still running")
    assert {str(p): digest(p) for p in sources} == original, "Original fixtures changed"
    tree = {str(p.relative_to(ROOT)): digest(p) for p in sorted((ROOT / "Sources").rglob("*")) if p.is_file() and "__pycache__" not in p.parts}
    result = {"status": "passed", "profiles": reports, "source_hashes": original,
        "source_tree_sha256": hashlib.sha256(json.dumps(tree, sort_keys=True).encode()).hexdigest(), "source_integrity": "passed",
        "cache_repair": "passed", "cancellation": "passed", "end_behavior": "passed",
        "hardware_tested": False}
    (output / "acceptance-report.json").write_text(json.dumps(result, indent=2))
    print(f"PASS all profiles, menus, chapters, playback order, decoding, cache repair, cancellation, source integrity\nReport: {output / 'acceptance-report.json'}")

if __name__ == "__main__":
    main()
