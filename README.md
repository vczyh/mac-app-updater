# MacAppUpdater

English · [简体中文](README.zh-CN.md)

MacAppUpdater delivers signed ZIP updates to independently distributed apps on macOS 15 and later. The Swift package includes the `MacAppUpdater` library and a one-shot `MacAppUpdaterHelper` executable. It has no third-party dependencies. The helper runs only during installation or recovery and never registers a login item, LaunchAgent, or LaunchDaemon.

Try [MacAppUpdaterLab](Examples/MacAppUpdaterLab/README.md) to test installation and rollback with a temporary signing key. The app must be writable by the current user and on the same file system as the update storage directory.

## Integrate the package

In the host's `Package.swift`, add `.package(url: "https://github.com/vczyh/mac-app-updater.git", from: "0.2.0")` to the package dependencies and `.product(name: "MacAppUpdater", package: "mac-app-updater")` to the app target's dependencies.

Configure the host's `Info.plist`.

| Key | Value |
| --- | --- |
| MacAppUpdaterPublicKey | Required. Base64 encoding of the raw 32-byte Ed25519 public key. Updates are disabled if the key is missing. |
| MacAppUpdaterProductName | Product name used for the ZIP and the .app inside it. Defaults to CFBundleName, then CFBundleExecutable. |
| MacAppUpdaterStorageName | Folder under the user's Application Support directory. Defaults to CFBundleIdentifier. Updates go in its Updates subdirectory. |
| MacAppUpdaterRequiredFiles | Optional array of required file paths relative to the app bundle. |
| MacAppUpdaterRequiredExecutables | Optional array of required executable paths relative to the app bundle. |

Keep the bundle ID, executable name, product name, storage name, and update public key stable across releases. Build and sign the helper before signing the host. Run these commands from the host Swift package root with `APP` set to the built .app path and `IDENTITY` set to the code signing identity.

```bash
swift package resolve
pkg=.build/checkouts/mac-app-updater
swift build --package-path "$pkg" -c release --product MacAppUpdaterHelper
bin=$(swift build --package-path "$pkg" -c release --show-bin-path)
mkdir -p "$APP/Contents/Helpers"
cp "$bin/MacAppUpdaterHelper" "$APP/Contents/Helpers/"
codesign --force --sign "$IDENTITY" "$APP/Contents/Helpers/MacAppUpdaterHelper"
```

Call `AppUpdater.prepareForLaunch()` before spawning any child processes. It prevents them from inheriting the helper socket and leaves file descriptors alone on ordinary launches. Keep one updater per process and call `start()` once from the main window's startup task.

```swift
import MacAppUpdater

@MainActor
final class Updates {
    let updater = AppUpdater(source: GitHubReleaseSource(repository: "owner/releases"))

    func start() async {
        guard await updater.start() else { return }
        // Start services that depend on the installation result here.
    }

    func check() { updater.check() }

    func performCurrentAction() {
        if let action = updater.action { updater.perform(action) }
    }
}
```

Use Swift Observation to display `action`, `busy`, `status`, `downloadedBytes`, `totalBytes`, `lastChecked`, and `automatic`. Ask the user to confirm each action separately before downloading or restarting. Call `cancelDownload()` to cancel a transfer. Automatic checks run every 24 hours by default. A custom `UpdateSource` can supply HTTPS URLs for the descriptor and archive.

- Return false from `beforeInstall` to cancel installation, for example if the user has unsaved changes.
- Wait for critical initialization in `prepareForReadiness`. The main thread checks `isReady`, which defaults to requiring a visible main window. Menu bar apps should supply their own check.
- Run post-commit work in `afterInstall`. If it throws, the user can retry. Use `needsRepair`, `confirmRepair`, and `didRepair` to integrate recovery.
- Set `onRollback` to replace the default rollback alert. When migrating from an updater that launched the replacement directly, set `legacyArgument` to its launch argument prefix. Legacy transactions without a phase resume only when the argument matches the transaction UUID.

## Publish a release

By default, the GitHub source reads `update-darwin-<arch>.json` from the latest release and fetches `<product>-<version>-darwin-<arch>.zip` from tag `v<version>`. Place `<product>.app` at the root of the ZIP. Use `arm64` or `amd64` for the architecture.

The descriptor contains Base64 strings named `payload` and `signature`. Sign the original payload bytes with Ed25519. The JSON payload contains strings `version`, `build`, `os`, and `arch`, integers `minimumOS` and `bytes`, and a Base64 SHA-256 `digest`. Use a separate key pair per product. Installation also checks the app's code signature and identity.

The [signing script](scripts/sign-macos-update.swift) reads matching `APP_UPDATE_PRIVATE_KEY` and `APP_UPDATE_PUBLIC_KEY` environment variables, each a Base64-encoded raw 32-byte key. Provide the private key only during signing. For Sample 1.0.1 build 2 on Apple silicon, run this command from the framework repository root and upload the ZIP and JSON to release `v1.0.1`.

```sh
swift scripts/sign-macos-update.swift Sample-1.0.1-darwin-arm64.zip 1.0.1 2 arm64 update-darwin-arm64.json
```

### Customize release names

Available since v0.2.0. Each argument is optional. Use a literal name or a template. For the local example, set `directory` to a file URL.

```swift
let github = GitHubReleaseSource(
    repository: "owner/releases",
    descriptor: "{product}-{arch}.json",
    tag: "release-{version}-{build}",
    archive: "{product}-{version}.zip"
)

let local = LocalDirectorySource(
    directory: directory,
    descriptor: "update.json",
    archive: "{product}.zip"
)
```

| Argument | Default | Available placeholders |
| --- | --- | --- |
| `descriptor` | `update-{os}-{arch}.json` | `{product}`, `{os}`, `{arch}` |
| `tag` (GitHub only) | `v{version}` | All five |
| `archive` | `{product}-{version}-{os}-{arch}.zip` | All five including `{version}` and `{build}` |

For Sample on Apple silicon, the GitHub example looks up `Sample-arm64.json` on the latest release. If the verified descriptor specifies 1.0.1 build 2, it downloads `Sample-1.0.1.zip` from tag `release-1.0.1-2`. The local example reads `update.json` and `Sample.zip` from the same directory. Both ZIPs must still contain `Sample.app`.

The updater supplies the host product name automatically. When resolving URLs directly, use `descriptorURL(product:)` if the template uses `{product}`. Version and build are only known after reading the descriptor. The source rejects unknown or unavailable placeholders, unmatched braces, empty names, and path separators when resolving a URL. Tags must be single Git ref components. Use `{arch}` to distinguish architecture-specific assets in the same release.

Templates change lookup only. Publish assets under matching names and keep the previous names available while older clients still rely on them. The signed payload and local cache layout are unchanged. Existing custom sources can keep implementing `descriptorURL()`.

## Launch checks and recovery

The old app and helper share one anonymous Unix socket pair. The helper and replacement share another. `posix_spawn` maps the child's socket to FD 3 and preserves standard streams. Messages use newline-delimited JSON with an 8192-byte frame limit, a transaction UUID, and a protocol version independent of the app version.

1. The old app sends `install` or `recover`. The helper acquires the update lock, prepares the installation, and sends `prepared`. It swaps directories only after receiving `proceed` and observing the old process exit.
2. The helper monitors exits with kqueue. After five seconds it sends `probe`. When the main thread is ready, the replacement sends `ready` with its PID, version, and build. The total launch deadline is 30 seconds.
3. The helper atomically records `committed`, sends the notification, and exits. The replacement can consult the journal if the notification is lost. On launch failure the helper attempts to stop the child, verify and restore the previous app, and record the failed build.
4. The download, lock, journal, failure record, and any outstanding backup live on disk. Signaling uses the sockets. If power is lost and the new app cannot run at all, manual recovery may be necessary.

After rollback, automatic checks skip the failed version and build pair. A manual check lets the user retry. A newer build of the same version remains eligible. Rollback restores only the app bundle. The host is responsible for keeping user data compatible.

### Backup retention

After a successful application upgrade, the updater removes that transaction's backup immediately. It then tries once to acquire the update lock for historical cleanup. If the lock is busy or another journal exists, cleanup waits until the next successful upgrade. Ordinary launches, rollbacks and standalone repairs do not trigger this scan.

Only UUID directories created and last modified more than seven days ago qualify. Each must contain just one app matching the product name, bundle ID and executable. The check also recognizes older backups without a helper. It skips links in the checked paths, unexpected files and unreadable backups. Cleanup failures do not undo a successful installation.

## Run tests

Run `swift test` for unit tests. From the repository root, use [TestHost](Examples/TestHost/UpdateApp.swift) to exercise isolated upgrades without host services.

```bash
swift build --product MacAppUpdaterHelper
python3 scripts/test_macos_updater.py .build/debug/MacAppUpdaterHelper
```

## Test a local directory

[MacAppUpdaterLab](Examples/MacAppUpdaterLab/README.md) uses the local package. Rebuild the app and its signed update after editing the framework. The automated test launches real GUI apps in temporary directories and covers installation and rollback. Open the app in dist for manual testing.

```sh
cd Examples/MacAppUpdaterLab
python3 lab.py build
python3 lab.py test
open dist/MacAppUpdaterLab.app
```

To use the same source in your own app, point the updater at a directory alongside the app bundle.

```swift
let directory = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Releases")
let updater = AppUpdater(source: LocalDirectorySource(directory: directory))
updater.automatic = false
```

Place the signed descriptor and ZIP together. Sample 1.0.1 on Apple silicon uses `update-darwin-arm64.json` and `Sample-1.0.1-darwin-arm64.zip`. Use `amd64` for Intel. Obtain names with `AppRelease.descriptorFilename` and `release.filename(product:)`. Use regular files and keep the descriptor at or below 1 MiB. The updater copies the ZIP into staging and leaves the original intact. Local updates use the same signing, version, platform, digest, and installation checks as online updates. Other sources require HTTPS.
