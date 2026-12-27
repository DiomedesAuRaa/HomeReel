#!/usr/bin/env python3
"""Bounded packaging-script transaction and lock regression checks.

All script invocations run in temporary fake checkouts with mocked Swift and
Python tools. This harness never builds the real app, installs packages, or
contacts a package index.
"""

from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import uuid


ROOT = Path(__file__).resolve().parents[1]
ARTIFACTS = ROOT / "artifacts" / "packaging-checks"
APP_SCRIPT = ROOT / "scripts" / "build-app.sh"
SETUP_SCRIPT = ROOT / "scripts" / "setup-authoring.sh"
INSTALL_SCRIPT = ROOT / "scripts" / "install-app.sh"
TIMEOUT_SECONDS = 8


def tree_digest(root: Path) -> str:
    digest = hashlib.sha256()
    for path in sorted(item for item in root.rglob("*") if item.is_file()):
        digest.update(path.relative_to(root).as_posix().encode())
        digest.update(b"\0")
        digest.update(path.read_bytes())
        digest.update(b"\0")
    return digest.hexdigest()


def fake_app_checkout(root: Path, *, with_packages: bool) -> tuple[Path, Path]:
    (root / "scripts").mkdir(parents=True)
    app_script = root / "scripts" / "build-app.sh"
    app_script.write_text(APP_SCRIPT.read_text())
    app_script.chmod(0o755)
    app = root / "dist" / "HomeReel.app"
    (app / "Contents").mkdir(parents=True)
    (app / "Contents" / "Info.plist").write_text(
        """<?xml version="1.0"?><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.homevideostudio.app</string>
<key>CFBundleName</key><string>HomeReel</string>
<key>CFBundleDisplayName</key><string>HomeReel</string>
<key>CFBundleExecutable</key><string>HomeVideoStudio</string>
<key>CFBundleShortVersionString</key><string>0.16.0</string>
<key>CFBundleVersion</key><string>16</string>
</dict></plist>"""
    )
    (app / "KEEP-PREVIOUS-BUILD").write_text("previous good app")

    if with_packages:
        packages = root / ".tools" / "python-packages"
        for relative in (
            "bdmvkit",
            "bdmvkit-0.7.0.dist-info/licenses",
            "udfkit",
            "udfkit-0.1.0.dist-info/licenses",
        ):
            (packages / relative).mkdir(parents=True, exist_ok=True)
        (packages / "bdmvkit-0.7.0.dist-info" / "METADATA").write_text(
            "Name: bdmvkit\nVersion: 0.7.0\n"
        )
        (packages / "udfkit-0.1.0.dist-info" / "METADATA").write_text(
            "Name: udfkit\nVersion: 0.1.0\n"
        )
        for relative in (
            "bdmvkit-0.7.0.dist-info/licenses/COPYING",
            "bdmvkit-0.7.0.dist-info/licenses/COPYING.LESSER",
            "udfkit-0.1.0.dist-info/licenses/LICENSE",
            "udfkit-0.1.0.dist-info/licenses/NOTICE",
        ):
            (packages / relative).write_text("fixture license notice\n")
        (root / "backend").mkdir()
        (root / "backend" / "requirements.lock").write_text("fixture pinned lock\n")
        (root / "THIRD_PARTY_NOTICES.md").write_text("fixture notices\n")
    return root, app


def assert_no_app_staging(root: Path) -> None:
    dist = root / "dist"
    assert not (dist / ".HomeReel.app.lock").exists(), "app lock leaked"
    assert not list(dist.glob(".HomeReel.app.staging.*")), "app staging leaked"
    assert not list(dist.glob(".HomeReel.app.previous.*")), "app backup leaked"
    assert not list(dist.glob(".Home Video Studio.app.previous.*")), "legacy backup leaked"


def run_missing_packages(case_root: Path) -> dict:
    root, app = fake_app_checkout(case_root, with_packages=False)
    marker = case_root / "swift-was-called"
    fake_bin = case_root / "bin"
    fake_bin.mkdir()
    swift = fake_bin / "swift"
    swift.write_text(f"#!/bin/sh\ntouch '{marker}'\nexit 91\n")
    swift.chmod(0o755)
    before = tree_digest(app)
    result = subprocess.run(
        ["bash", "scripts/build-app.sh"],
        cwd=root,
        env=dict(os.environ, PATH=f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}"),
        text=True,
        capture_output=True,
        timeout=TIMEOUT_SECONDS,
    )
    assert result.returncode != 0, "missing dependencies unexpectedly succeeded"
    assert "scripts/setup-authoring.sh" in result.stderr, result.stderr
    assert not marker.exists(), "Swift ran before package preflight failed"
    assert tree_digest(app) == before, "prior app changed"
    assert_no_app_staging(root)
    return {"status": "passed", "expected_error": "missing pinned packages", "prior_app_preserved": True}


def run_swift_failure(case_root: Path) -> dict:
    root, app = fake_app_checkout(case_root, with_packages=True)
    fake_bin = case_root / "bin"
    fake_bin.mkdir()
    swift = fake_bin / "swift"
    swift.write_text("#!/bin/sh\nexit 23\n")
    swift.chmod(0o755)
    before = tree_digest(app)
    result = subprocess.run(
        ["bash", "scripts/build-app.sh"],
        cwd=root,
        env=dict(os.environ, PATH=f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}"),
        text=True,
        capture_output=True,
        timeout=TIMEOUT_SECONDS,
    )
    assert result.returncode == 23, result.stdout + result.stderr
    assert tree_digest(app) == before, "prior app changed after failed Swift build"
    assert_no_app_staging(root)
    return {"status": "passed", "injected_exit_code": 23, "prior_app_preserved": True}


def run_build_migrates_legacy(case_root: Path) -> dict:
    root, new_app_path = fake_app_checkout(case_root, with_packages=True)
    legacy = root / "dist" / "Home Video Studio.app"
    new_app_path.rename(legacy)
    plist = legacy / "Contents" / "Info.plist"
    plist.write_text(plist.read_text().replace("HomeReel", "Home Video Studio"))
    fake_build = case_root / "fake-release-bin"
    fake_bin = case_root / "bin"
    fake_bin.mkdir()
    swift = fake_bin / "swift"
    swift.write_text(
        '''#!/bin/sh
case "$1" in
  assets/branding/generate-icon.swift)
    mkdir -p "$2"
    printf 'fake icns' > "$2/HomeReel.icns"
    exit 0
    ;;
esac
case " $* " in
  *" --show-bin-path "*) printf '%s\\n' "$FAKE_BUILD_PATH"; exit 0 ;;
esac
mkdir -p "$FAKE_BUILD_PATH/HomeVideoStudio_DiscCore.bundle"
printf '#!/bin/sh\\nexit 0\\n' > "$FAKE_BUILD_PATH/HomeVideoStudio"
if [ "${FAKE_LEAK_CHECKOUT:-0}" = 1 ]; then
  pwd -P >> "$FAKE_BUILD_PATH/HomeVideoStudio"
fi
cp "$FAKE_BUILD_PATH/HomeVideoStudio" "$FAKE_BUILD_PATH/DiscWriteHelper"
chmod +x "$FAKE_BUILD_PATH/HomeVideoStudio" "$FAKE_BUILD_PATH/DiscWriteHelper"
exit 0
'''
    )
    swift.chmod(0o755)
    codesign = fake_bin / "codesign"
    codesign.write_text("#!/bin/sh\nexit 0\n")
    codesign.chmod(0o755)
    xcrun = fake_bin / "xcrun"
    xcrun.write_text(
        '#!/bin/sh\n'
        '[ "$1" = strip ] && [ "$2" = -S ] && [ "$3" = -x ] && [ -f "$4" ] || exit 1\n'
        'printf "%s\\n" "$4" >> "$FAKE_STRIP_LOG"\n'
    )
    xcrun.chmod(0o755)
    strip_log = case_root / "strip-log"
    env = dict(
        os.environ,
        PATH=f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}",
        FAKE_BUILD_PATH=str(fake_build),
        FAKE_STRIP_LOG=str(strip_log),
    )
    result = subprocess.run(
        ["bash", "scripts/build-app.sh"], cwd=root, env=env,
        text=True, capture_output=True, timeout=TIMEOUT_SECONDS,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    new_app = root / "dist" / "HomeReel.app"
    assert new_app.is_dir(), "HomeReel output bundle missing"
    assert not legacy.exists(), "legacy development app remained as a duplicate"
    assert Path("/usr/libexec/PlistBuddy").exists(), "expected macOS plist reader unavailable"
    def plist_value(key: str) -> str:
        return subprocess.check_output(
            ["/usr/libexec/PlistBuddy", "-c", f"Print :{key}", str(new_app / "Contents/Info.plist")],
            text=True,
        ).strip()
    assert plist_value("CFBundleName") == "HomeReel"
    assert plist_value("CFBundleDisplayName") == "HomeReel"
    assert plist_value("CFBundleIdentifier") == "local.homevideostudio.app"
    assert plist_value("CFBundleExecutable") == "HomeVideoStudio"
    assert plist_value("CFBundleShortVersionString") == "0.17.0"
    assert plist_value("CFBundleVersion") == "17"
    assert (new_app / "Contents/Resources/HomeReel.icns").read_bytes() == b"fake icns"
    assert (new_app / "Contents/Resources/THIRD_PARTY_NOTICES.md").read_text() == "fixture notices\n"
    assert len(strip_log.read_text().splitlines()) == 2, "both executables must be stripped"
    assert_no_app_staging(root)
    # Simulate a strip operation that leaves a checkout path in the executable.
    # The privacy check must reject the staged app and preserve the previous one.
    before = tree_digest(new_app)
    leaked = subprocess.run(
        ["bash", "scripts/build-app.sh"], cwd=root, env=dict(env, FAKE_LEAK_CHECKOUT="1"),
        text=True, capture_output=True, timeout=TIMEOUT_SECONDS,
    )
    assert leaked.returncode != 0, "checkout path unexpectedly accepted"
    assert "Checkout path remains" in leaked.stderr, leaked.stderr
    assert tree_digest(new_app) == before, "privacy failure changed the previous app"
    assert_no_app_staging(root)
    # The opt-in runtime is copied with permissions and symlinks preserved.
    runtime = root / ".tools/runtime"
    (runtime / "bin").mkdir(parents=True)
    for tool in ("python3", "ffmpeg", "ffprobe"):
        executable = runtime / "bin" / tool
        executable.write_text("#!/bin/sh\nexit 0\n")
        executable.chmod(0o755)
    (runtime / "bin/python").symlink_to("python3")
    (runtime / "lib").mkdir()
    (runtime / "lib/libexample.dylib").write_bytes(b"fixture")
    file_tool = fake_bin / "file"
    file_tool.write_text('#!/bin/sh\ncase "$2" in *.dylib) echo "Mach-O fixture";; *) echo "data";; esac\n')
    file_tool.chmod(0o755)
    sign_log = case_root / "sign-log"
    codesign.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$FAKE_SIGN_LOG"\nexit 0\n')
    signed = subprocess.run(
        ["bash", "scripts/build-app.sh"], cwd=root,
        env=dict(env, HOMEREEL_BUNDLE_RUNTIME="1", HOMEREEL_VERSION="1.2.3",
                 HOMEREEL_BUNDLE_BUILD="42", FAKE_SIGN_LOG=str(sign_log)),
        text=True, capture_output=True, timeout=TIMEOUT_SECONDS,
    )
    assert signed.returncode == 0, signed.stdout + signed.stderr
    bundled = new_app / "Contents/Resources/runtime"
    assert (bundled / "bin/python").is_symlink()
    assert os.access(bundled / "bin/python3", os.X_OK)
    assert (bundled / "lib/libexample.dylib").read_bytes() == b"fixture"
    assert plist_value("CFBundleShortVersionString") == "1.2.3"
    assert plist_value("CFBundleVersion") == "42"
    calls = sign_log.read_text().splitlines()
    nested = next(i for i, call in enumerate(calls) if "--force" in call and "libexample.dylib" in call)
    outer = next(i for i, call in enumerate(calls) if "--force" in call
                 and "/.HomeReel.app.staging." in call and "/Contents/" not in call)
    assert nested < outer, calls
    assert_no_app_staging(root)
    return {"status": "passed", "legacy_migrated": True, "bundled_runtime": True,
            "version_override": True, "nested_signing": True}


def wait_for_lock(lock: Path, process: subprocess.Popen, timeout: float = 4.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if lock.is_dir():
            return
        if process.poll() is not None:
            stdout, stderr = process.communicate(timeout=1)
            raise AssertionError(f"first process exited before locking: {stdout}\n{stderr}")
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for lock {lock}")


def run_concurrent_app_build(case_root: Path) -> dict:
    root, app = fake_app_checkout(case_root, with_packages=True)
    marker = case_root / "swift-entered"
    fake_bin = case_root / "bin"
    fake_bin.mkdir()
    swift = fake_bin / "swift"
    swift.write_text(f"#!/bin/sh\ntouch '{marker}'\nsleep 1.25\nexit 23\n")
    swift.chmod(0o755)
    env = dict(os.environ, PATH=f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}")
    before = tree_digest(app)
    first = subprocess.Popen(
        ["bash", "scripts/build-app.sh"], cwd=root, env=env,
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    lock = root / "dist" / ".HomeReel.app.lock"
    wait_for_lock(lock, first)
    deadline = time.monotonic() + 3
    while not marker.exists() and time.monotonic() < deadline:
        if first.poll() is not None:
            stdout, stderr = first.communicate(timeout=1)
            raise AssertionError(f"first build exited before mocked Swift: {stdout}\n{stderr}")
        time.sleep(0.02)
    assert marker.exists(), "first invocation did not reach mocked Swift"
    second = subprocess.run(
        ["bash", "scripts/build-app.sh"], cwd=root, env=env,
        text=True, capture_output=True, timeout=3,
    )
    assert second.returncode != 0, "second concurrent build was not rejected"
    assert "Another app build is active" in second.stderr, second.stderr
    stdout, stderr = first.communicate(timeout=TIMEOUT_SECONDS)
    assert first.returncode == 23, f"injected build result changed: {stdout}\n{stderr}"
    assert tree_digest(app) == before, "concurrent build altered prior app"
    assert_no_app_staging(root)
    return {"status": "passed", "second_invocation": "rejected", "prior_app_preserved": True}


def run_concurrent_setup(case_root: Path) -> dict:
    root = case_root / "repo"
    (root / "scripts").mkdir(parents=True)
    script = root / "scripts" / "setup-authoring.sh"
    script.write_text(SETUP_SCRIPT.read_text())
    script.chmod(0o755)
    (root / "backend").mkdir()
    (root / "backend" / "requirements.lock").write_text("fixture pinned lock\n")
    target = root / ".tools" / "python-packages"
    target.mkdir(parents=True)
    (target / "KEEP-PREVIOUS-PACKAGES").write_text("previous package set")
    before = tree_digest(target)

    marker = case_root / "pip-entered"
    shim = case_root / "python-shim"
    shim.write_text(
        f'''#!/bin/sh
if [ "$1" = "-c" ]; then
  case "$2" in *sys.version_info*) exit 0;; esac
  exec "{os.environ.get('PYTHON', '/usr/bin/python3')}" "$@"
fi
if [ "$1" = "-m" ] && [ "$2" = "pip" ] && [ "$3" = "--version" ]; then echo 'pip fixture'; exit 0; fi
if [ "$1" = "-m" ] && [ "$2" = "pip" ] && [ "$3" = "install" ]; then touch '{marker}'; sleep 1.25; exit 23; fi
exit 24
'''
    )
    shim.chmod(0o755)
    env = dict(os.environ, DISCSTUDIO_PYTHON=str(shim))
    first = subprocess.Popen(
        ["bash", "scripts/setup-authoring.sh"], cwd=root, env=env,
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    lock = root / ".tools" / ".python-packages.lock"
    wait_for_lock(lock, first)
    deadline = time.monotonic() + 3
    while not marker.exists() and time.monotonic() < deadline:
        if first.poll() is not None:
            stdout, stderr = first.communicate(timeout=1)
            raise AssertionError(f"first setup exited before mocked pip: {stdout}\n{stderr}")
        time.sleep(0.02)
    assert marker.exists(), "first setup did not reach mocked pip"
    second = subprocess.run(
        ["bash", "scripts/setup-authoring.sh"], cwd=root, env=env,
        text=True, capture_output=True, timeout=3,
    )
    assert second.returncode != 0, "second concurrent setup was not rejected"
    assert "Another authoring-package setup is active" in second.stderr, second.stderr
    stdout, stderr = first.communicate(timeout=TIMEOUT_SECONDS)
    assert first.returncode == 23, f"injected pip result changed: {stdout}\n{stderr}"
    assert tree_digest(target) == before, "concurrent setup altered prior packages"
    assert not lock.exists(), "setup lock leaked"
    assert not list((root / ".tools").glob(".python-packages.staging.*")), "setup staging leaked"
    assert not list((root / ".tools").glob(".python-packages.previous.*")), "setup backup leaked"
    return {"status": "passed", "second_invocation": "rejected", "prior_packages_preserved": True}


def make_bundle(path: Path, name: str, executable_contents: str) -> None:
    contents = path / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir()
    (contents / "Info.plist").write_text(
        f"""<?xml version="1.0"?><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.homevideostudio.app</string>
<key>CFBundleName</key><string>{name}</string>
<key>CFBundleDisplayName</key><string>{name}</string>
<key>CFBundleExecutable</key><string>HomeVideoStudio</string>
<key>CFBundleIconFile</key><string>HomeReel.icns</string>
</dict></plist>"""
    )
    executable = contents / "MacOS" / "HomeVideoStudio"
    executable.write_text(executable_contents)
    executable.chmod(0o755)
    (contents / "Resources" / "HomeReel.icns").write_bytes(b"fixture icon")


def install_fixture(case_root: Path) -> tuple[Path, Path, dict[str, str]]:
    root = case_root / "repo"
    (root / "scripts").mkdir(parents=True)
    script = root / "scripts" / "install-app.sh"
    script.write_text(INSTALL_SCRIPT.read_text())
    script.chmod(0o755)
    source = root / "dist" / "HomeReel.app"
    make_bundle(source, "HomeReel", "#!/bin/sh\nexit 0\n")
    fake_bin = case_root / "bin"
    fake_bin.mkdir(parents=True)
    codesign = fake_bin / "codesign"
    codesign.write_text("#!/bin/sh\nexit 0\n")
    codesign.chmod(0o755)
    env = dict(os.environ, PATH=f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}")
    return root, source, env


def assert_no_install_staging(parent: Path) -> None:
    assert not (parent / ".HomeReel.app.install.lock").exists(), "install lock leaked"
    assert not list(parent.glob(".HomeReel.app.installing.*")), "install staging leaked"
    assert not list(parent.glob(".HomeReel.app.previous.*")), "install backup leaked"
    assert not list(parent.glob(".Home Video Studio.app.previous.*")), "legacy backup leaked"


def run_install_refuses_unrelated_target(case_root: Path) -> dict:
    root, source, env = install_fixture(case_root)
    parent = case_root / "install target"
    parent.mkdir()
    target = parent / "HomeReel.app"
    make_bundle(target, "Unrelated Tool", "unrelated")
    (target / "KEEP-UNRELATED").write_text("preserve me")
    before = tree_digest(target)
    result = subprocess.run(
        ["bash", "scripts/install-app.sh", "--target", str(target)],
        cwd=root, env=env, text=True, capture_output=True, timeout=TIMEOUT_SECONDS,
    )
    assert result.returncode != 0, "installer unexpectedly replaced unrelated target"
    assert "Refusing to overwrite an unrelated app" in result.stderr, result.stderr
    assert tree_digest(target) == before, "unrelated target changed"
    assert source.is_dir(), "staged source app changed"
    assert_no_install_staging(parent)
    return {"status": "passed", "unrelated_target_preserved": True}


def run_install_migrates_legacy(case_root: Path) -> dict:
    root, source, env = install_fixture(case_root)
    parent = case_root / "install target"
    parent.mkdir()
    target = parent / "HomeReel.app"
    legacy = parent / "Home Video Studio.app"
    make_bundle(legacy, "Home Video Studio", "old generated app")
    result = subprocess.run(
        ["bash", "scripts/install-app.sh", "--target", str(target)],
        cwd=root, env=env, text=True, capture_output=True, timeout=TIMEOUT_SECONDS,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert target.is_dir(), "HomeReel target was not installed"
    assert (target / "Contents" / "Resources" / "HomeReel.icns").read_bytes() == b"fixture icon"
    assert (target / "Contents" / "MacOS" / "HomeVideoStudio").read_text() == "#!/bin/sh\nexit 0\n"
    assert not legacy.exists(), "legacy duplicate remained after successful migration"
    assert source.is_dir(), "staged source was removed"
    assert_no_install_staging(parent)
    return {"status": "passed", "legacy_migrated": True, "duplicate_legacy_bundle": False}


def main() -> int:
    run_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8]
    report_dir = ARTIFACTS / run_id
    report_dir.mkdir(parents=True, exist_ok=False)
    checks: dict[str, dict] = {}
    errors = []

    scenarios = (
        ("missing_packages", run_missing_packages),
        ("swift_failure", run_swift_failure),
        ("build_migrates_legacy", run_build_migrates_legacy),
        ("concurrent_build", run_concurrent_app_build),
        ("concurrent_setup", run_concurrent_setup),
        ("install_refuses_unrelated_target", run_install_refuses_unrelated_target),
        ("install_migrates_legacy", run_install_migrates_legacy),
    )
    with tempfile.TemporaryDirectory(prefix="hvs-packaging-checks-") as temporary:
        base = Path(temporary)
        for name, test in scenarios:
            try:
                checks[name] = test(base / name)
            except Exception as error:  # retain evidence for every attempted case
                checks[name] = {"status": "failed", "error": str(error)}
                errors.append(name)

    report = {
        "status": "failed" if errors else "passed",
        "suite": "isolated packaging failure preservation and concurrency",
        "network_used": False,
        "real_build_used": False,
        "real_package_install_used": False,
        "scenarios": checks,
        "failures": errors,
    }
    report_path = report_dir / "packaging-check-report.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    print(report_path)
    print(json.dumps(report, indent=2))
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
