// Disposable application for the cross-process integration suite. No daemon.
import AppKit
import MacAppUpdater

@main
struct TestHost {
    @MainActor static func main() {
        AppUpdater.prepareForLaunch()
        let env = ProcessInfo.processInfo.environment
        guard let root = env["CFFIXED_USER_HOME"], let mode = env["SCENARIO"] else { exit(2) }
        let home = URL(fileURLWithPath: root)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard support.standardizedFileURL.path == home.appendingPathComponent("Library/Application Support").standardizedFileURL.path else { exit(3) }
        let result = home.appendingPathComponent("result")
        let arg = CommandLine.arguments.last!
        let updating = arg.hasPrefix("--mac-app-updater-v1=")
        // Ordinary host diagnostics must never be parsed as protocol messages.
        print("TestHost stdout: {invalid JSON")
        FileHandle.standardError.write(Data("TestHost stderr\n".utf8))
        if updating {
            guard fcntl(3, F_GETFD) == FD_CLOEXEC else { exit(7) }
            switch mode {
            case "crash": sleep(1); exit(1)
            case "late-crash": sleep(4); exit(1)
            case "hang": sleep(60); exit(1)
            case "disconnect":
                close(3)
                sleep(60)
                exit(1)
            case "bad-pid":
                let channel = FileHandle(fileDescriptor: 3)
                _ = channel.availableData
                let reply: [String: Any] = [
                    "type": "ready", "protocolVersion": 1, "pid": 0,
                    "token": String(arg.dropFirst("--mac-app-updater-v1=".count)), "version": "0.9.0", "build": "42"
                ]
                channel.write(try! JSONSerialization.data(withJSONObject: reply) + Data([10]))
                sleep(60)
                exit(1)
            default: break
            }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let updater = AppUpdater(source: GitHubReleaseSource(repository: "example/test"), legacyArgument: "--legacy=")
        updater.automatic = false
        updater.isReady = { true }
        updater.afterInstall = {
            if mode == "post-failure" { throw UpdateFailure("Simulated post-install failure") }
        }
        updater.onRollback = { _ in
            try! Data("restored".utf8).write(to: result, options: .atomic)
            exit(0)
        }
        updater.beforeInstall = {
            if mode == "cancel" { exit(0) }
            return true
        }
        Task { @MainActor in
            guard await updater.start() else { exit(4) }
            if updating || mode == "legacy" {
                if mode == "post-failure" {
                    guard updater.action == .repair else { exit(5) }
                } else if updater.action != nil { exit(5) }
                do { try Data("committed".utf8).write(to: result, options: .atomic) } catch { exit(8) }
                exit(0)
            }
            guard case .restart(let release) = updater.action else { exit(6) }
            updater.perform(.restart(release))
        }
        app.run()
    }
}
