# Third-party notices

HomeReel's application bundle contains the corresponding pure-Python source files and upstream notices for these pinned packages.

| Component | Version | License | Upstream |
| --- | --- | --- | --- |
| bdmvkit | 0.7.0 | LGPL-3.0-or-later | [Repository](https://github.com/kajisho5/bdmvkit) |
| udfkit | 0.1.0 | Apache-2.0 | [Repository](https://github.com/kajisho5/udfkit) |

The authoring package licenses and notices are under `HomeReel.app/Contents/Resources/python-packages`.

Standalone builds also contain CPython 3.12.16 from [Python Build Standalone](https://github.com/astral-sh/python-build-standalone), and FFmpeg 8.0.1 built with the GPL-enabled x264 encoder. Runtime license texts are under `Contents/Resources/runtime/licenses`, with Python dependency notices in the bundled Python distribution. The FFmpeg and ffprobe executables run as separate processes. Release assets include the exact FFmpeg and x264 sources, checksums, and build instructions. See [FFmpeg licensing information](https://ffmpeg.org/legal.html) and [CPython source](https://github.com/python/cpython/tree/v3.12.16).
