import SwiftUI
import MacAppUpdater

@main
struct MacAppUpdaterLab: App {
    static let releases = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Releases")
    private let updater: AppUpdater

    init() {
        AppUpdater.prepareForLaunch()
        let custom = ProcessInfo.processInfo.environment["LAB_SCENARIO"] == "custom"
        let source = custom
            ? LocalDirectorySource(directory: Self.releases, descriptor: "{product}-{arch}.json",
                                   archive: "bundle-{version}-{build}.zip")
            : LocalDirectorySource(directory: Self.releases)
        updater = AppUpdater(source: source)
        updater.automatic = false
    }

    var body: some Scene {
        Window("本地升级测试", id: "lab") {
            Dashboard(updater: updater)
        }.windowResizability(.contentSize)
    }
}

struct Dashboard: View {
    let updater: AppUpdater
    @State private var started = false
    @State private var rollback: String?
    @State private var installed = false
    @AppStorage("failNextLaunch") private var failNextLaunch = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 46)).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 4) {
                    Text(updater.versionLabel).font(.title2.bold()).monospacedDigit()
                    Text("MacAppUpdater · 本地目录源").foregroundStyle(.secondary)
                }
                Spacer()
                if updater.busy { ProgressView().controlSize(.small) }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("更新目录", systemImage: "folder").font(.headline)
                        Spacer()
                        Button("在访达中打开") { NSWorkspace.shared.open(MacAppUpdaterLab.releases) }
                    }
                    Text(MacAppUpdaterLab.releases.path).font(.callout.monospaced())
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    Divider()
                    if let rollback {
                        Label("版本 \(rollback) 启动失败，已回滚", systemImage: "arrow.uturn.backward")
                            .foregroundStyle(.orange)
                    } else if installed {
                        Label("新版已通过启动健康检查", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    Text(updater.status).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.padding(10)
            }
            Toggle("模拟新版启动失败，验证自动回滚", isOn: $failNextLaunch)
                .disabled(!started || updater.busy)
            HStack {
                Button("检查更新") { updater.check() }
                Spacer()
                if let action = updater.action {
                    Button(title(action)) { updater.perform(action) }
                        .buttonStyle(.borderedProminent)
                }
            }.disabled(!started || updater.busy)
        }
        .padding(26).frame(width: 510)
        .task { await start() }
    }

    private func title(_ action: AppUpdater.Action) -> String {
        switch action {
        case .download(let v): "下载 \(v.version) (\(v.build))"
        case .restart(let v): "重启安装 \(v.version)"
        case .repair: "修复"
        }
    }

    private func start() async {
        let scenario = ProcessInfo.processInfo.environment["LAB_SCENARIO"]
        updater.prepareForReadiness = {
            if failNextLaunch || scenario == "rollback" { exit(42) }
        }
        updater.afterInstall = { installed = true }
        updater.onRollback = { rollback = $0; failNextLaunch = false }
        guard await updater.start() else { return }
        started = true
        if scenario != nil { await exercise() }
    }

    // Only the temporary test harness drives the UI's public SDK actions.
    private func exercise() async {
        func waitForIdle() async {
            while updater.busy { try? await Task.sleep(for: .milliseconds(50)) }
            print(updater.versionLabel, updater.status)
            fflush(nil)
        }
        updater.check(manual: false)
        await waitForIdle()
        if installed || rollback != nil {
            guard updater.action == nil else { exit(3) }
            print(installed ? "COMMITTED" : "ROLLED_BACK", updater.status)
            exit(0)
        }
        guard case .download(let release) = updater.action else { exit(4) }
        updater.perform(.download(release))
        await waitForIdle()
        guard updater.action == .restart(release) else { exit(5) }
        updater.perform(.restart(release))
        await waitForIdle()
    }
}
