"""Exercise the packaged, one-shot helper with disposable signed apps and no daemon."""
import concurrent.futures
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]


def run(*args, **kwargs):
    subprocess.run(args, check=True, timeout=60, **kwargs)


def make_app(app, version, build, helper, binary, key):
    contents = app / "Contents"
    for sub in ("MacOS", "Helpers"):
        (contents / sub).mkdir(parents=True)
    shutil.copy2(binary, contents / "MacOS/ProbeHost")
    shutil.copy2(helper, contents / "Helpers/MacAppUpdaterHelper")
    (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleExecutable="ProbeHost", CFBundleIdentifier="example.Sample", CFBundleName="Sample",
        CFBundlePackageType="APPL", CFBundleShortVersionString=version,
        CFBundleVersion=build, MacAppUpdaterPublicKey=key,
    )))
    run("codesign", "--force", "--sign", "-", app)


def scenario(root, mode):
    home = root / mode
    updates = home / "Library/Application Support/example.Sample/Updates"
    shutil.copytree(root / "download", updates)
    app = home / "Sample.app"
    shutil.copytree(root / "old/Sample.app", app)
    env = dict(os.environ, CFFIXED_USER_HOME=str(home), SCENARIO=mode)
    if mode == "interrupted":
        # Simulate an interruption between the swap and the journal phase change.
        token = str(uuid.uuid4()).upper()
        backup = updates / token / "Sample.app"
        backup.parent.mkdir()
        app.rename(backup)
        shutil.copytree(root / "new/Sample.app", app)

        def identity(path):
            return f"{path.stat().st_dev}:{path.stat().st_ino}"

        (updates / "transaction.json").write_text(json.dumps(dict(
            version="0.9.0", build="42", previousVersion="0.5.3", previousBuild="8",
            token=token, phase="prepared", replacesApp=True,
            oldIdentity=identity(backup), newIdentity=identity(app),
        )))
    args = []
    if mode == "legacy":
        token = str(uuid.uuid4()).upper()
        (updates / "transaction.json").write_text(json.dumps(dict(
            version="0.5.3", build="8", token=token, replacesApp=True,
        )))
        args = ["--legacy=" + token]
    run(app / "Contents/MacOS/ProbeHost", *args, env=env)
    if mode == "cancel":
        for _ in range(100):
            if not (updates / "transaction.json").exists():
                break
            time.sleep(0.1)
        assert not (updates / "transaction.json").exists()
        assert not (updates / "failed.json").exists() and (updates / "Sample.zip").exists()
        assert plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"] == "0.5.3"
        print(mode, "passed", flush=True)
        return
    result = home / "result"
    deadline = time.monotonic() + 45
    while not result.exists() and time.monotonic() < deadline:
        time.sleep(0.1)
    assert result.exists(), mode
    version = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    for name in ("ready.json", "challenge.json", "proceed.json", "prepared.json"):
        assert not list(updates.rglob(name))
    if mode == "post-failure":
        assert version == "0.9.0"
        job = json.loads((updates / "transaction.json").read_text())
        assert job["phase"] == "committed" and job["error"] == "Simulated post-install failure"
        assert (updates / job["token"] / "Sample.app").is_dir()
    elif mode in ("success", "legacy"):
        assert (version, result.read_text()) == ("0.5.3" if mode == "legacy" else "0.9.0", "committed")
        assert not (updates / "transaction.json").exists()
        if mode == "legacy":
            print(mode, "passed", flush=True)
            return
    else:
        assert (version, result.read_text()) == ("0.5.3", "restored")
        failed = json.loads((updates / "failed.json").read_text())
        assert (failed["version"], failed["build"]) == ("0.9.0", "42")
        reason = "crashed" if "crash" in mode or mode == "disconnect" else ("invalidResponse" if mode == "bad-pid" else "timeout")
        assert failed["reason"] == ("interrupted" if mode == "interrupted" else reason)
        for name in ("transaction.json", "pending.json", "Sample.zip"):
            assert not (updates / name).exists()
    with (updates / ".upgrade.lock").open() as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print(mode, "passed", flush=True)


def main(root, helper):
    build = ["swift", "build", "--package-path", ROOT / "Examples/TestHost",
             "--scratch-path", root / "build"]
    run(*build)
    binary = Path(subprocess.check_output([*build, "--show-bin-path"], text=True).strip()) / "TestHost"
    keys = subprocess.check_output(["swift", "-e", """
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
print(key.publicKey.rawRepresentation.base64EncodedString())
print(key.rawRepresentation.base64EncodedString())
"""], text=True).splitlines()
    make_app(root / "old/Sample.app", "0.5.3", "8", helper, binary, keys[0])
    make_app(root / "new/Sample.app", "0.9.0", "42", helper, binary, keys[0])
    download = root / "download"
    download.mkdir()
    archive = download / "Sample.zip"
    run("ditto", "-c", "-k", "--keepParent", root / "new/Sample.app", archive)
    run("swift", ROOT / "scripts/sign-macos-update.swift", archive, "0.9.0", "42",
        "arm64" if os.uname().machine == "arm64" else "amd64", download / "pending.json",
        env=dict(os.environ, APP_UPDATE_PUBLIC_KEY=keys[0], APP_UPDATE_PRIVATE_KEY=keys[1]))
    modes = ["success", "crash", "late-crash", "hang", "bad-pid", "interrupted", "cancel", "legacy", "disconnect", "post-failure"]
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(modes)) as pool:
        list(pool.map(lambda mode: scenario(root, mode), modes))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        main(Path(directory).resolve(), Path(sys.argv[1]).resolve())
