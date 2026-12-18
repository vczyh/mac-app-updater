# MacAppUpdaterLab

English · [简体中文](README.zh-CN.md)

Use this sample app to test changes to the Swift package at the repository root. You need macOS 15 or later, Swift 6, and Python 3. Quit any running copy of MacAppUpdaterLab, then run these commands from `Examples/MacAppUpdaterLab`.

```sh
python3 lab.py build
open dist/MacAppUpdaterLab.app
```

Each build resets the app in `dist` to 1.0.0 (1) and creates a signed descriptor and ZIP for 1.0.1 (2) in the adjacent `Releases` directory. Keep the app and that directory together in a writable folder. The app uses local ad hoc code signing.

Select **检查更新** (Check for updates), download the update, and restart to install it. To test rollback, enable **模拟新版启动失败** (Simulate launch failure) before restarting. After rollback, check manually and confirm a retry.

Run `python3 lab.py test` with the original 1.0.0 app in `dist`. Rebuild first if you already upgraded it. The test launches the app in three temporary home directories and checks installation with default and custom file names, rollback after early exit, suppression of the failed build, transaction cleanup, and source file integrity. It requires no online service.

## Reuse a test signing key

By default, each build generates a temporary Ed25519 key pair. To reuse a key across builds, generate a test key outside the repository once. The script uses file mode 0600 and refuses to overwrite an existing file.

```sh
python3 lab.py keygen "$HOME/.updaterlab-test.key"
export LAB_SIGNING_KEY_FILE="$HOME/.updaterlab-test.key"
python3 lab.py build
```

Repeat the export in each new shell. The file contains a Base64-encoded raw 32-byte private key. The build derives the public key and embeds it in both versions under `MacAppUpdaterPublicKey`. The private key stays outside the bundle. Never use a production key for this test.

Reusing the key also keeps the same update storage directory, which helps reproduce failed-build suppression. Run `unset LAB_SIGNING_KEY_FILE` and rebuild to return to temporary keys.
