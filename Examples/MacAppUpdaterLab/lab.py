#!/usr/bin/env python3
"""Build an isolated pair of signed local releases and exercise real GUI restarts."""
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent
SDK = ROOT.parents[1]
DIST = ROOT / "dist"
ID = "local.macappupdater.MacAppUpdaterLab"
ARCH = "arm64" if platform.machine() == "arm64" else "amd64"


def run(*args):
    subprocess.run(args, check=True)


def generate_key():
    return subprocess.check_output(["swift", "-e", """
        import CryptoKit
        import Foundation
        print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
    """]).strip()


def create_key(path):
    key = generate_key()
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as file:
        file.write(key + b"\n")


def build():
    for package, product in [(ROOT, "MacAppUpdaterLab"), (SDK, "MacAppUpdaterHelper")]:
        run("swift", "build", "--package-path", package, "-c", "release", "--product", product)
    key_path = os.environ.get("LAB_SIGNING_KEY_FILE")
    encoded = Path(key_path).expanduser().read_bytes().strip() if key_path else generate_key()
    private = base64.b64decode(encoded, validate=True)
    if len(private) != 32:
        sys.exit("Expected a Base64-encoded 32-byte Ed25519 private key.")
    public = subprocess.check_output(["swift", "-e", """
        import CryptoKit
        import Foundation
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: FileHandle.standardInput.readDataToEndOfFile())
        print(key.publicKey.rawRepresentation.base64EncodedString())
    """], input=private).decode().strip()
    storage = ID + "." + hashlib.sha256(public.encode()).hexdigest()[:12]

    def app(folder, version, number):
        bundle = folder / "MacAppUpdaterLab.app"
        contents = bundle / "Contents"
        for directory, binary, package in [("MacOS", "MacAppUpdaterLab", ROOT), ("Helpers", "MacAppUpdaterHelper", SDK)]:
            (contents / directory).mkdir(parents=True)
            shutil.copy2(package / ".build/release" / binary, contents / directory / binary)
        info = dict(CFBundleExecutable="MacAppUpdaterLab", CFBundleIdentifier=ID, CFBundleName="MacAppUpdaterLab",
                    CFBundlePackageType="APPL", CFBundleShortVersionString=version, CFBundleVersion=number,
                    LSMinimumSystemVersion="15.0", MacAppUpdaterPublicKey=public, MacAppUpdaterStorageName=storage)
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        run("codesign", "-fs", "-", contents / "Helpers/MacAppUpdaterHelper")
        run("codesign", "-fs", "-", bundle)
        run("codesign", "--verify", "--deep", "--strict", bundle)
        return bundle

    with tempfile.TemporaryDirectory(dir=ROOT / ".build") as tmp:
        stage = Path(tmp) / "dist"
        releases = stage / "Releases"
        releases.mkdir(parents=True)
        app(stage, "1.0.0", "1")
        new = app(Path(tmp), "1.0.1", "2")
        archive = releases / f"MacAppUpdaterLab-1.0.1-darwin-{ARCH}.zip"
        run("ditto", "-c", "-k", "--keepParent", new, archive)
        data = archive.read_bytes()
        payload = json.dumps(dict(version="1.0.1", build="2", os="darwin", arch=ARCH, minimumOS=15,
                                  bytes=len(data), digest=base64.b64encode(hashlib.sha256(data).digest()).decode())).encode()
        signature = subprocess.check_output(["swift", "-e", """
            import CryptoKit
            import Foundation
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: input.prefix(32))
            print(try key.signature(for: input.dropFirst(32)).base64EncodedString())
        """], input=private + payload).decode().strip()
        descriptor = dict(payload=base64.b64encode(payload).decode(), signature=signature)
        (releases / f"update-darwin-{ARCH}.json").write_text(json.dumps(descriptor))
        DIST.mkdir(exist_ok=True)
        (DIST / "Releases").mkdir(exist_ok=True)
        for item in [stage / "MacAppUpdaterLab.app", *releases.iterdir()]:
            target = DIST / item.relative_to(stage)
            if target.exists():
                target.rename(Path(tmp) / ("previous-" + item.name))
            item.rename(target)
    print(DIST / "MacAppUpdaterLab.app", flush=True)


def test(mode):
    with tempfile.TemporaryDirectory(prefix="Updater Lab ") as tmp:
        home = Path(tmp).resolve()
        folder = home / "Applications"
        shutil.copytree(DIST, folder)
        releases = folder / "Releases"
        if mode == "custom":
            (releases / f"update-darwin-{ARCH}.json").rename(releases / f"MacAppUpdaterLab-{ARCH}.json")
            (releases / f"MacAppUpdaterLab-1.0.1-darwin-{ARCH}.zip").rename(releases / "bundle-1.0.1-2.zip")
        originals = {item.name: item.read_bytes() for item in releases.iterdir()}
        bundle = folder / "MacAppUpdaterLab.app"
        plist = bundle / "Contents/Info.plist"
        storage = plistlib.loads(plist.read_bytes())["MacAppUpdaterStorageName"]
        updates = home / "Library/Application Support" / storage / "Updates"
        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), LAB_SCENARIO=mode)
        proc = subprocess.Popen([bundle / "Contents/MacOS/MacAppUpdaterLab"], env=env,
                                stdout=subprocess.PIPE, start_new_session=True, text=True)
        try:
            output, _ = proc.communicate(timeout=55)
        except subprocess.TimeoutExpired as error:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            raise RuntimeError(error.stdout) from error
        print(mode, output, flush=True)
        assert proc.returncode == 0 and updates.is_dir()
        info = plistlib.loads(plist.read_bytes())
        failed = updates / "failed.json"
        if mode == "rollback":
            assert "ROLLED_BACK" in output and "failed to start previously" in output
            failure = json.loads(failed.read_text())
            assert (failure["version"], failure["build"]) == ("1.0.1", "2")
            expected = ("1.0.0", "1")
        else:
            assert "COMMITTED" in output and not failed.exists()
            expected = ("1.0.1", "2")
        assert (info["CFBundleShortVersionString"], info["CFBundleVersion"]) == expected
        assert not (updates / "transaction.json").exists()
        assert not any(path.is_dir() for path in updates.iterdir())
        assert originals == {item.name: item.read_bytes() for item in releases.iterdir()}
        run("codesign", "--verify", "--deep", "--strict", bundle)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "keygen":
        create_key(sys.argv[2])
    elif sys.argv[1:] == ["build"]:
        build()
    elif sys.argv[1:] == ["test"]:
        test("success")
        test("custom")
        test("rollback")
        print("PASS")
    else:
        sys.exit("Usage: python3 lab.py build | test | keygen PATH")
