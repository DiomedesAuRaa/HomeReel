# HomeReel

HomeReel is a native macOS app for authoring home-video Blu-rays. Start with the [README](README.md) for setup, user workflows, and build commands. Use the project and media locations the user supplies.

## Help someone use the app

- Find the platform and architecture first. Release ZIPs are built for the architecture in the filename.
- Use **Videos → Review Menu → Prepare & Burn**. Preparing creates an image and can be done without a writer. Burning writes a physical disc and requires the user's authorization.
- Treat project files as links to local source media. Ask for the user's chosen folder when files need relinking. Keep originals intact and report which files or settings need attention.
- Distinguish the editor preview, software disc navigation, a verified write, and playback on a hardware Blu-ray player. Report only the checks that ran.
- Keep projects, recordings, generated images, receipts, and logs out of Git. Redact local paths and identifiers before sharing diagnostics.

## Change and verify the app

- `Sources/HomeVideoStudio` contains the editor and workflow UI. `Sources/DiscCore` handles media, menus, images, and writer checks. `Sources/BacklogCore` and `Sources/DiscWriteHelper` manage prepared jobs and verified writes.
- Use `swift run discstudio-checks` for the core suite and `python3 scripts/test-packaging.py` for packaging regressions. Generate synthetic video fixtures with `python3 scripts/make-fixtures.py` for export tests.
- Preserve the project schema and bundle identifier. Keep physical writes gated by a blank-media preflight and a deliberate user action.
- On macOS, build and validate a staged app before replacing an installed version. Retain the previous working version if validation fails. Never use a physical disc in automated testing.
- Keep release automation limited to trusted pushes to `main`. Review dependency versions, checksums, licenses, and redistribution files when changing the bundled runtime.
