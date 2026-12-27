# HomeReel

HomeReel is a macOS app that turns home videos and photo slideshows into playable HD Blu-ray discs. Arrange your videos, add chapters, and build menus with photos, thumbnails, and music. You can save a disc image to burn later.

## Install

1. Download the macOS ZIP from [Releases](../../releases/latest), unzip it, and move **HomeReel.app** to Applications.
2. Open HomeReel. Current standalone releases include Python, FFmpeg, ffprobe, and the authoring packages. Version 0.16.0 and older downloads used host tools.
3. The build is signed ad hoc and is unnotarized. If macOS blocks it, use the local build instructions below.


The downloadable build targets Apple silicon and macOS 14 or later. A Blu-ray writer and blank BD-R or BD-RE are needed for physical writing. You can edit projects and export ISO images without a writer.

## Make a disc

1. **Videos** — Import clips or create a photo slideshow. Put the main feature first and edit chapter names or times as needed.
2. **Review Menu** — Choose Classic or Scene Gallery, then add artwork or select music from your files. Use **Room Tours** to put a direct play button for the first movie on the main menu and list the other clips on a separate page.
3. **Prepare & Burn** — Choose **Prepare Disc** to encode the videos and create a Blu-ray folder and ISO. Insert a compatible blank disc, use **Check Writer & Media**, then select **Burn Disc**. Keep the writer connected until verification finishes.

HomeReel can group an archive by year in **Yearly Discs**. Choose your movie folder to get started. Project files reference the source files by path. On another Mac, copy the source media too and use **Relink source video** if its path changes. Menu assets may also need to be selected again if you move the project.

The editor preview shows menu artwork and simulates button navigation. Try a finished disc in your player to check sound, chapters, and remote control behavior. HomeReel authors standard HD SDR Blu-ray. UHD Blu-ray, HDR authoring, and DVD-Video are outside the current feature set.

## Build from source

Requires Apple’s Swift tools and a network connection for the pinned runtime downloads.

```sh
xcode-select --install
bash scripts/build-runtime.sh
DISCSTUDIO_PYTHON="$PWD/.tools/runtime/bin/python3" bash scripts/setup-authoring.sh
HOMEREEL_BUNDLE_RUNTIME=1 bash scripts/build-app.sh
bash scripts/check-bundled-runtime.sh
bash scripts/install-app.sh
```

The build creates `dist/HomeReel.app`. The install script checks its signature before copying it into Applications. Run `bash scripts/package-release.sh` to create a ZIP and SHA-256 checksum for the current build. The build uses the host architecture.

The included synthetic fixtures can be generated with `python3 scripts/make-fixtures.py` in a development environment with FFmpeg available. Personal media, generated projects, burn logs, and machine-specific settings are local data and do not belong in issue reports. When reporting an issue, include the app and macOS versions, your writer model if relevant, and a short description with personal paths removed.

Third-party components retain their respective licenses. See [Third-party notices](THIRD_PARTY_NOTICES.md).

For the independent software navigation smoke test, install libbluray, build the CLI and compile the inspector first.

```sh
brew install libbluray pkgconf
python3 scripts/make-fixtures.py
swift build -c release --product discstudio
cc scripts/inspect-disc.c $(pkg-config --cflags --libs libbluray) -o artifacts/inspect-disc
DISCSTUDIO_CLI="$(swift build -c release --show-bin-path)/discstudio" python3 scripts/smoke-test.py
```

For development, `DISCSTUDIO_PYTHON` can point to a specific Python executable, and `DISCSTUDIO_PACKAGES` can point to an alternate local directory containing the pinned authoring packages.


## Releases and AI assistance

Push a commit to `main` to start the packaging workflow. It builds a native Apple silicon app, tests the runtime after extraction with a clean tool path, and publishes a versioned ZIP, checksum, and corresponding runtime sources if the checks pass. Pull requests run checks and cannot publish.

Give your AI assistant this repository and point it to [AGENTS.md](AGENTS.md). It describes the app workflow, code layout, test commands, disc-writing boundaries, and how to keep local data private.
