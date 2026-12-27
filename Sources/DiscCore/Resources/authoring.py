"""Pinned HDMV adapter: bdmvkit 0.7.0, udfkit 0.1.0; local media only."""
import argparse
import fcntl
import hashlib
import importlib.metadata
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import uuid

children = {}
launch_depth = 0
pending_cancel = None
OriginalPopen = subprocess.Popen
class TrackedPopen(OriginalPopen):
    def __init__(self, *args, **kwargs):
        global launch_depth, pending_cancel
        kwargs["start_new_session"] = True
        launch_depth += 1
        try:
            super().__init__(*args, **kwargs)
            children[self.pid] = self
        finally:
            launch_depth -= 1
            # A signal during Popen.__init__ cannot raise until this child is
            # registered. Reap it here because subprocess.run has no reference yet.
            if launch_depth == 0 and pending_cancel is not None:
                terminate_and_reap(list(children.values()))
                raise_pending_cancel()
    def wait(self, *args, **kwargs):
        try:
            result = super().wait(*args, **kwargs)
        finally:
            if self.poll() is not None:
                children.pop(self.pid, None)
        raise_pending_cancel()
        return result
subprocess.Popen = TrackedPopen

def cancel(signum, _frame):
    global pending_cancel
    pending_cancel = signum
    for pid, process in list(children.items()):
        try: os.killpg(pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError): pass
        if process.poll() is None:
            try: process.kill()
            except ProcessLookupError: pass
    if launch_depth:
        return
    if children:
        # Popen.communicate()/wait will reap the signalled process. Raising here
        # could interrupt construction's return tail before the caller owns it.
        return
    raise_pending_cancel()

def raise_pending_cancel():
    global pending_cancel
    if pending_cancel is not None and launch_depth == 0 and not children:
        signum = pending_cancel
        pending_cancel = None
        raise SystemExit(128 + signum)

def encode_slideshow(title, output, ffmpeg, fps):
    """Build a bounded profile-sized photo title; inputs are preprocessed PNGs."""
    spec = title.get("slideshow")
    if not spec: return title["source"]
    photos = spec["photos"]
    if not photos or len(photos) > 50: raise RuntimeError("A slideshow must contain 1–50 photos.")
    args = [ffmpeg, "-v", "error", "-nostdin", "-y"]
    for photo in photos:
        args += ["-loop", "1", "-framerate", fps, "-t", str(photo["duration"]), "-i", photo["prepared"]]
    graph = [f"[{i}:v]fps={fps},scale=in_range=pc:out_range=tv:out_color_matrix=bt709,format=yuv420p,settb=AVTB[v{i}]" for i in range(len(photos))]
    if len(photos) == 1: out = "v0"
    elif spec["transition"] == "cut":
        graph.append("".join(f"[v{i}]" for i in range(len(photos))) + f"concat=n={len(photos)}:v=1:a=0[outv]")
        out = "outv"
    else:
        starts, prior = spec["photoStarts"], "v0"
        for i in range(1, len(photos)):
            label = f"x{i}"
            graph.append(f"[{prior}][v{i}]xfade=transition=fade:duration=0.5:offset={starts[i]}[{label}]")
            prior = label
        out = prior
    total = spec["duration"]
    if spec.get("soundtrack"):
        args += ["-stream_loop", "-1", "-i", spec["soundtrack"]]
    args += ["-filter_complex_threads", "1", "-filter_complex", ";".join(graph), "-map", f"[{out}]"]
    if spec.get("soundtrack"):
        args += ["-map", f"{len(photos)}:a:0", "-af", "aresample=48000,apad"]
    else: args += ["-an"]
    target = output / ("slideshow-" + title["id"].replace("-", "") + ".mp4")
    args += ["-t", str(total), "-c:v", "libx264", "-preset", "ultrafast", "-crf", "18", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(target)]
    subprocess.run(args, check=True)
    return str(target)

def terminate_and_reap(processes):
    """Used only during Popen construction, before communicate() can be active."""
    for process in processes:
        try: os.killpg(process.pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            if process.poll() is None:
                try: process.terminate()
                except ProcessLookupError: pass
    for process in processes:
        if process.poll() is None:
            try: OriginalPopen.wait(process, timeout=2)
            except subprocess.TimeoutExpired:
                try: os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    if process.poll() is None:
                        try: process.kill()
                        except ProcessLookupError: pass
                OriginalPopen.wait(process)
        if process.poll() is not None:
            children.pop(process.pid, None)
signal.signal(signal.SIGTERM, cancel)
signal.signal(signal.SIGINT, cancel)

class CacheKeyLock:
    """An OS-released per-key lock shared by independent exporter processes."""
    def __init__(self, cache, key):
        self.file = (cache / (key + ".lock")).open("a+b")
    def __enter__(self):
        fcntl.flock(self.file.fileno(), fcntl.LOCK_EX)
        return self
    def __exit__(self, *_):
        try: fcntl.flock(self.file.fileno(), fcntl.LOCK_UN)
        finally: self.file.close()

def main():
    parser = argparse.ArgumentParser()
    for name in ["project", "output", "packages", "ffmpeg"]:
        parser.add_argument("--" + name, required=True)
    args = parser.parse_args()
    sys.path.insert(0, args.packages)
    for name, expected in [("bdmvkit", "0.7.0"), ("udfkit", "0.1.0")]:
        if importlib.metadata.version(name) != expected:
            raise RuntimeError(f"{name} must be version {expected}.")
    from bdmvkit import Disc, MenuButton
    from bdmvkit import encode, formats
    from udfkit.bluray import write_image
    output = Path(args.output)
    (output / "worker.json").write_text(json.dumps({"pid": os.getpid()}))
    model = json.loads(Path(args.project).read_text())
    os.environ["PATH"] = str(Path(args.ffmpeg).parent) + os.pathsep + os.environ.get("PATH", "")
    log = output / "progress.txt"
    def progress(message):
        with log.open("a") as file: file.write(message + "\n")
        print(message, flush=True)
    # The pinned high-level Disc API checks this shared table. Add standard
    # formats emitted by our own encoder; menus stay 1080p23.976.
    formats.FORMATS.update({(24, 1): (6, 2), (50, 1): (5, 6), (60000, 1001): (5, 7)})
    parts = [int(x) for x in model["fps"].split("/")]
    fps = tuple(parts if len(parts) == 2 else parts + [1])
    fps_text = model["fps"]
    width, height, bitrate = model["width"], model["height"], model["bitrate"]
    interlaced_1080 = model["profile"] == "hd1080i5994"
    if interlaced_1080 and (width, height, fps) != (1920, 1080, (30000, 1001)):
        raise RuntimeError("Invalid 1080i profile geometry or frame rate.")
    cache = Path(model["cache"]); cache.mkdir(parents=True, exist_ok=True)
    ffversion = subprocess.check_output([args.ffmpeg, "-version"], text=True).splitlines()[0]
    has_menu_loop = any(menu.get("music") or menu.get("motion") for menu in model["menus"])
    first_menu_action = "menu:" + model["first_menu"] + (":b0" if has_menu_loop else "")
    disc = Disc(first_play=first_menu_action, title_key=first_menu_action)
    for index, title in enumerate(model["titles"], 1):
        policy = title.get("deinterlace")
        if policy is not None:
            required = {"version", "field_order", "input_matrix", "assumed_matrix", "assumed_range", "standard", "width", "height", "frame_rate", "input_range"}
            if not isinstance(policy, dict) or set(policy) != required or policy["version"] != "sd-bwdif-v2":
                raise RuntimeError("Invalid SD deinterlacing policy contract.")
            if policy["field_order"] not in ("tt", "bb") or policy["input_matrix"] not in ("smpte170m", "bt470bg", "bt601") or policy["standard"] not in ("ntsc", "pal"):
                raise RuntimeError("Unsupported SD deinterlacing policy values.")
            expected_height, expected_rate = (480, 30000 / 1001) if policy["standard"] == "ntsc" else (576, 25)
            if policy["width"] not in (704, 720) or policy["height"] != expected_height or abs(policy["frame_rate"] - expected_rate) >= 0.02 or policy["input_range"] != "tv" or not isinstance(policy["assumed_matrix"], bool) or not isinstance(policy["assumed_range"], bool):
                raise RuntimeError("Inconsistent SD deinterlacing metadata contract.")
        title["source"] = encode_slideshow(title, output, args.ffmpeg, fps_text)
        source = Path(title["source"])
        if not source.is_file(): raise RuntimeError(f"Missing video: {source}")
        progress(f"Checking video {index}/{len(model['titles'])}: {title['name']}")
        digest = hashlib.sha256()
        with source.open("rb") as file:
            while block := file.read(1024 * 1024): digest.update(block)
        cache_contract = [digest.hexdigest(), fps, width, height, bitrate,
            title["chapters"], title["duration"], title["has_audio"], ffversion,
            "adapter-1080i-tff-bt709-limited-dither-v1" if interlaced_1080 else "adapter-v3"]
        if policy is not None:
            cache_contract.append(policy)
        key = hashlib.sha256(json.dumps(cache_contract, sort_keys=True).encode()).hexdigest()
        clip = cache / (key + ".m2ts")
        marker = cache / (key + ".sha256")
        def file_hash(path):
            result = hashlib.sha256()
            with path.open("rb") as file:
                while block := file.read(1024 * 1024): result.update(block)
            return result.hexdigest()
        progress(f"Waiting for cache lock for video {index}/{len(model['titles'])}: {title['name']}")
        with CacheKeyLock(cache, key):
            # Read/repair/publish only while holding the key lock. The marker
            # authenticates the clip; neither half of a pair is consumable alone.
            if clip.exists() and (not marker.exists() or marker.read_text().strip() != file_hash(clip)):
                progress(f"Rebuilding damaged cache for {title['name']}")
                clip.unlink()
                marker.unlink(missing_ok=True)
            if not clip.exists():
                nonce = uuid.uuid4().hex
                partial = cache / (key + "." + str(os.getpid()) + "." + nonce + ".part.m2ts")
                marker_partial = cache / (key + "." + str(os.getpid()) + "." + nonce + ".part.sha256")
                published = False
                progress(f"Encoding video {index}/{len(model['titles'])}: {title['name']}")
                cmd = [args.ffmpeg, "-v", "error", "-nostdin", "-y", "-i", str(source)]
                if title["has_audio"]:
                    audio = ["-map", "0:a:0", "-af", "apad"]
                else:
                    cmd += ["-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=48000"]
                    audio = ["-map", "1:a:0"]
                video_args = encode.video_args(fps, max_bps=30_000_000, keys=title["chapters"])
                crf = video_args.index("-crf"); del video_args[crf:crf+2]
                vf = (f"scale={width}:{height}:force_original_aspect_ratio=decrease:"
                      f"force_divisible_by=2:reset_sar=1,pad={width}:{height}:(ow-iw)/2:(oh-ih)/2,"
                      f"fps={fps[0]}/{fps[1]},format=yuv420p")
                if policy:
                    parity = "tff" if policy["field_order"] == "tt" else "bff"
                    matrix = "smpte170m" if policy["input_matrix"] == "bt601" else policy["input_matrix"]
                    vf = (f"bwdif=mode=send_field:parity={parity}:deint=all,"
                          f"scale={width}:{height}:force_original_aspect_ratio=decrease:"
                          f"force_divisible_by=2:reset_sar=1:in_color_matrix={matrix}:out_color_matrix=bt709:"
                          f"in_range=tv:out_range=tv:flags=accurate_rnd+error_diffusion,"
                          f"pad={width}:{height}:(ow-iw)/2:(oh-ih)/2,fps={fps[0]}/{fps[1]},format=yuv420p")
                    video_args += ["-color_range", "tv", "-colorspace", "bt709",
                                   "-color_primaries", "bt709", "-color_trc", "bt709"]
                    if not interlaced_1080:
                        x264_index = video_args.index("-x264-params") + 1
                        video_args[x264_index] += ":colorprim=bt709:transfer=bt709:colormatrix=bt709"
                if interlaced_1080:
                    # Input is limited-range BT.709 or a reviewed untagged HD
                    # assumption. Explicit matrix/range and error diffusion make
                    # high-bit-depth reduction part of the derivative policy.
                    if policy:
                        vf = vf.rsplit(",fps=", 1)[0] + ",format=yuv420p,fps=60000/1001,tinterlace=interleave_top"
                    else:
                        vf = ("scale=1920:1080:force_original_aspect_ratio=decrease:"
                              "force_divisible_by=2:reset_sar=1:in_color_matrix=bt709:"
                              "out_color_matrix=bt709:in_range=tv:out_range=tv:"
                              "flags=accurate_rnd+error_diffusion,format=yuv420p,"
                              "pad=1920:1080:(ow-iw)/2:(oh-ih)/2,"
                              "fps=60000/1001,tinterlace=interleave_top")
                    x264_index = video_args.index("-x264-params") + 1
                    video_args[x264_index] = video_args[x264_index].replace(
                        ":fake-interlaced=1:pic-struct=1",
                        ":tff=1:colorprim=bt709:transfer=bt709:colormatrix=bt709")
                    video_args += ["-flags", "+ilme+ildct", "-color_range", "tv"]
                cmd += ["-map", "0:V:0"] + audio + ["-vf", vf] + video_args + [
                    "-b:v", str(bitrate)] + encode.audio_args("lpcm") + [
                    "-t", str(title["duration"]), "-streamid", "0:4113", "-streamid", "1:4352",
                    "-f", "mpegts", "-mpegts_m2ts_mode", "1", "-mpegts_pmt_start_pid", "256", str(partial)]
                try:
                    subprocess.run(cmd, check=True)
                    clip_hash = file_hash(partial)
                    with marker_partial.open("x") as file:
                        file.write(clip_hash + "\n")
                        file.flush()
                        os.fsync(file.fileno())
                    # Each file rename is atomic. The exclusive lock makes the
                    # clip+marker pair observable only after both are published.
                    os.replace(partial, clip)
                    os.replace(marker_partial, marker)
                    published = True
                finally:
                    partial.unlink(missing_ok=True)
                    marker_partial.unlink(missing_ok=True)
                    if not published:
                        clip.unlink(missing_ok=True)
                        marker.unlink(missing_ok=True)
            else:
                progress(f"Reusing completed video {index}/{len(model['titles'])}: {title['name']}")
        end = first_menu_action
        if model["end_behavior"] == "nextTitle" and index < len(model["titles"]): end = f"title:{index+1}"
        disc.add_title(str(clip), fps=fps, chapters=title["chapters"], audio=[("lpcm", 2, "und")], end=end)
    disc.add_playlist("play_all", list(range(1, len(model["titles"]) + 1)), end=first_menu_action)
    repeated_backgrounds = []
    for menu in model["menus"]:
        buttons = [MenuButton(row["id"], row["x"], row["y"], row["selected"],
            action=row["action"], nav=row["nav"]) for row in menu["buttons"]]
        background = menu.get("motion") or menu["background"]
        seconds = menu.get("motionSeconds")
        if menu.get("music"):
            # Music determines the page loop, including pages with a shorter
            # moving background. Do not restart the song at every video repeat.
            seconds = encode.media_seconds(menu["music"])
            if not math.isfinite(seconds) or not 0 < seconds <= 3601:
                raise RuntimeError("Menu music must have a finite duration of one hour or less.")
            if menu.get("motion"):
                repeated = output / (menu["id"] + "-full-song-motion.mp4")
                subprocess.run([args.ffmpeg, "-hide_banner", "-nostdin", "-v", "error", "-y",
                    "-stream_loop", "-1", "-i", background, "-map", "0:v:0", "-an",
                    "-c:v", "copy", "-t", str(seconds + 1), str(repeated)], check=True)
                background = str(repeated)
                repeated_backgrounds.append(repeated)
        disc.add_menu(menu["id"], background, buttons,
            fps=(24000, 1001), seconds=seconds, music=menu.get("music"),
            loop_point=0 if menu.get("motion") else None)
    folder = output / "disc"
    progress("Compiling Blu-ray menus and navigation…")
    try:
        summary = disc.write(str(folder), move=False, fast=False)
    finally:
        for repeated in repeated_backgrounds:
            repeated.unlink(missing_ok=True)
    progress("Writing UDF 2.50 image…")
    temporary = output / "disc.partial.iso"
    label = "".join(c if c.isascii() and c.isalnum() else "_" for c in model["name"].upper())[:32].strip("_") or "HOME_VIDEO"
    try:
        image = write_image(str(folder), str(temporary), label)
        target_bytes = model.get("targetBytes", 25_000_000_000)
        if target_bytes not in (25_000_000_000, 50_000_000_000): raise RuntimeError("Unsupported target disc capacity.")
        if temporary.stat().st_size > target_bytes: raise RuntimeError("The completed image exceeds the selected disc capacity.")
        temporary.replace(output / "disc.iso")
        image["path"] = str(output / "disc.iso")
    finally: temporary.unlink(missing_ok=True)
    report = {"status": "generated", "physical_player_tested": False, "independent_navigation_tested": False,
        "summary": summary, "image": image, "profile": model["profile"], "encoder": ffversion}
    (output / "build-report.json").write_text(json.dumps(report, indent=2, default=str))
    progress("Blu-ray folder and ISO generated. Independent playback testing is still required.")
if __name__ == "__main__":
    main()
