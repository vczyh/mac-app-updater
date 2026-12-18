import MacAppUpdaterCore
import AppKit
import Foundation
import Observation

@MainActor
struct UpdateCheckSchedule {
    private(set) var timer: Task<Void, Never>?
    private static let interval: TimeInterval = 24 * 60 * 60

    static func delay(since lastCheck: Date?, now: Date = Date()) -> Duration {
        guard let lastCheck else { return .zero }
        return .seconds(max(0, interval - now.timeIntervalSince(lastCheck)))
    }

    mutating func reset(enabled: Bool, lastCheck: Date?, check: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = nil
        guard enabled else { return }
        let delay = Self.delay(since: lastCheck)
        timer = Task {
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                check()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }
}

@MainActor
@Observable
public final class AppUpdater {
    private let files: UpdateFiles
    private let source: any UpdateSource
    private let legacyArgument: String?
    public let enabled: Bool
    public var beforeInstall: @MainActor () async -> Bool = { true }
    public var prepareForReadiness: @MainActor () async -> Void = {}
    public var isReady: @MainActor @Sendable () -> Bool = {
        NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
    }
    public var afterInstall: @MainActor () async throws -> Void = {}
    public var needsRepair: @MainActor () -> Bool = { false }
    public var confirmRepair: @MainActor (String?) -> Bool = { _ in true }
    public var didRepair: @MainActor () -> Void = {}
    public var onRollback: (@MainActor (String) -> Void)?
    public var completingStatus = "Completing installation…"
    public var repairStatus = "Installation needs repair."
    private var started = false
    private var operation: Task<Void, Never>?
    @ObservationIgnored private var schedule = UpdateCheckSchedule()
    public enum Action: Equatable {
        case download(AppRelease)
        case restart(AppRelease)
        case repair

        public static func permitsRestart(_ request: Action?, of release: AppRelease) -> Bool {
            request == .restart(release)
        }
    }

    private var offered: SignedUpdate?
    public private(set) var action: Action?
    private var verifying = false
    public var downloading: Bool { downloadedBytes != nil || verifying }
    public private(set) var downloadedBytes: Int64?
    public private(set) var totalBytes: Int64 = 0
    public private(set) var status = "Check for software updates."
    public private(set) var busy = false
    public private(set) var lastChecked = UserDefaults.standard.object(forKey: "updateLastCheck") as? Date
    public var automatic = UserDefaults.standard.object(forKey: "updateAutomatic") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automatic, forKey: "updateAutomatic")
            scheduleCheck()
        }
    }

    public var versionLabel: String { "\(files.host.name) \(files.version) (\(files.build))" }

    /// Invoke before launching any subprocesses, including those started during UI setup.
    public nonisolated static func prepareForLaunch() {
        try? Channel.protectInheritedSocket()
    }

    public init(source: any UpdateSource, legacyArgument: String? = nil, allowUpdates: Bool = true) {
        self.source = source
        self.legacyArgument = legacyArgument
        Self.prepareForLaunch()
        let info = Bundle.main.infoDictionary ?? [:]
        let host = try? Host(info: info)
        let key = Data(base64Encoded: info["MacAppUpdaterPublicKey"] as? String ?? "") ?? Data()
        enabled = allowUpdates && host != nil && key.count == 32
        let identity = host ?? Host.unbundled
        files = UpdateFiles(directory: identity.directory(enabled: enabled), publicKey: key,
                            version: info["CFBundleShortVersionString"] as? String ?? "0.0.0",
                            build: info["CFBundleVersion"] as? String ?? "0", host: identity)
    }

    /// Call from the main window task. Only bootstrap host services when this returns true.
    public func start() async -> Bool {
        guard !started else { return false }
        started = true
        let supervised = CommandLine.arguments.contains { $0.hasPrefix(Channel.argument) }
        if !enabled {
            if supervised { NSApp.terminate(nil); return false }
            status = "Updates are unavailable in this build."
            if needsRepair() {
                showRecovery(repairStatus)
            }
            return true
        }
        busy = true
        defer { busy = false }
        let handoff = UpdateHandoff(files: files)
        do {
            let next = try await localState()
            if supervised {
                guard case .resume(let job) = next, job.phase == .monitoring,
                      CommandLine.arguments.contains(Channel.argument + job.token.uuidString) else {
                    throw UpdateFailure("Missing or mismatched installation transaction.")
                }
            }
            switch next {
            case .resume(let job):
                let legacy = legacyArgument.map { CommandLine.arguments.contains($0 + job.token.uuidString) } ?? false
                if supervised {
                    await prepareForReadiness()
                    let committed = try await handoff.confirm(job, isReady: isReady)
                    await finishInstallation(committed)
                } else if job.phase == .prepared || job.phase == .monitoring {
                    // Do not run post-install hooks before the app is committed.
                    let lock = try UpdateLock(directory: files.directory)
                    let installer = AppInstaller(files: files, application: Bundle.main.bundleURL)
                    if try installer.switched(job) {
                        lock.unlock()
                        try await handoff.launch(token: job.token, release: nil)
                        return false
                    }
                    try installer.cancel(job)
                    lock.unlock()
                    status = "The previous installation was interrupted before startup."
                } else if job.phase == nil && job.error == nil && legacy {
                    // Older versions launched the app directly without a helper.
                    await finishInstallation(job)
                } else {
                    showRecovery(job.error ?? "The previous installation was interrupted.")
                }
            case .ready(let release):
                if files.failure?.matches(release) != true { markReady(release) }
            case .check:
                if needsRepair() { showRecovery(repairStatus) }
            }
        } catch {
            status = error.localizedDescription
            if supervised {
                NSApp.terminate(nil)
                return false
            }
            if let phase = try? files.transaction().phase, phase == .prepared || phase == .monitoring {
                alert("Update interrupted", status)
                NSApp.terminate(nil)
                return false
            }
        }
        let prefix = "--mac-app-updater-rollback="
        if let arg = CommandLine.arguments.first(where: { $0.hasPrefix(prefix) }) {
            if let onRollback { onRollback(String(arg.dropFirst(prefix.count))) }
            else { alert("Update failed", "\(versionLabel) was restored.") }
        }
        scheduleCheck()
        return true
    }

    private func scheduleCheck() {
        schedule.reset(enabled: enabled && automatic, lastCheck: lastChecked) { [weak self] in
            guard let self, !busy else { return }
            if action != .repair { check(manual: false) }
        }
    }

    private func localState() async throws -> UpdateFiles.Next {
        try await Task.detached(priority: .userInitiated) { [files] in try files.next() }.value
    }

    public func check(manual: Bool = true) {
        guard enabled else { return }
        run(request: nil, manual: manual)
    }

    public func perform(_ request: Action) {
        guard request == action else { return }
        run(request: request, manual: true)
    }

    // A check only updates the reminder. Re-read disk state before honoring an
    // explicit action so a stale download button can never install an update.
    private func run(request: Action?, manual: Bool) {
        guard !busy else { return }
        busy = true
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                let pending: AppRelease?
                switch try await localState() {
                case .resume(let job):
                    guard job.phase == nil || job.phase == .committed else {
                        throw UpdateFailure("Reopen the application to recover the interrupted application update.")
                    }
                    showRecovery(job.error ?? "The previous installation was interrupted.")
                    if request == .repair { await promptRepair(job) }
                    return
                case .ready(let release): pending = release
                case .check: pending = nil
                }
                if needsRepair() {
                    showRecovery(repairStatus)
                    if request == .repair { await promptRepair(nil) }
                } else if let pending, Action.permitsRestart(request, of: pending) {
                    try await restart(pending)
                } else if case .download(let release) = request, let offered,
                          try files.validate(offered) == release,
                          pending.map({ release.newer(than: $0.version, build: $0.build) }) ?? true {
                    let url = try source.archiveURL(for: release, product: files.host.name)
                    try await download(url, signed: offered, release: release)
                    markReady(release)
                } else if enabled {
                    try await checkRelease(manual: manual, pending: pending)
                } else {
                    action = nil
                }
            } catch {
                if Task.isCancelled { status = "Download canceled." }
                else {
                    status = error.localizedDescription
                    if manual { alert("Update failed", status) }
                }
            }
        }
    }

    private func checkRelease(manual: Bool, pending: AppRelease?) async throws {
        status = "Checking for updates…"
        let data: Data
        if let local = source as? LocalDirectorySource {
            data = try await local.descriptorData(product: files.host.name)
        } else {
            let url = try source.descriptorURL(product: files.host.name)
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            let result = try await URLSession.shared.data(for: request)
            try verifyResponse(result.1)
            data = result.0
        }
        let descriptor = try JSONDecoder().decode(SignedUpdate.self, from: data)
        let release = try files.validate(descriptor)
        lastChecked = Date()
        UserDefaults.standard.set(lastChecked, forKey: "updateLastCheck")
        scheduleCheck()
        offered = nil
        action = nil
        let recommendation = files.recommendation(latest: release, pending: pending, manual: manual)
        switch recommendation {
        case .ready(let existing):
            markReady(existing)
            if manual { alert("Update ready", status) }
            return
        case .current:
            status = "You're up to date."
            if manual { alert(status, versionLabel) }
            return
        case .retry, .suppressed:
            status = "\(files.host.name) \(release.version) (\(release.build)) failed to start previously."
            guard recommendation == .retry, alert("Retry this update?", status, action: "Retry") else { return }
            if pending == release {
                markReady(release)
                return
            }
        case .download: break
        }
        offered = descriptor
        action = .download(release)
        status = "\(files.host.name) \(release.version) is available."
    }

    private func verifyResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
            throw UpdateFailure("Could not retrieve the update from the release server.")
        }
    }

    private func download(_ url: URL, signed: SignedUpdate, release: AppRelease) async throws {
        status = "Downloading \(files.host.name) \(release.version)…"
        totalBytes = Int64(release.bytes)
        downloadedBytes = 0
        defer {
            downloadedBytes = nil
            verifying = false
        }
        let archive: UpdateDownload.Archive?
        if source is LocalDirectorySource {
            // store copies into its own staging directory. Never move or remove the source.
            archive = nil
        } else {
            let fetched = try await UpdateDownload.fetch(url, bytes: totalBytes) { count in
                downloadedBytes = count
            }
            try verifyResponse(fetched.response)
            archive = fetched
        }
        try Task.checkCancellation()
        verifying = true
        downloadedBytes = nil
        status = "Verifying update…"
        try await Task.detached(priority: .userInitiated) { [files] in
            if archive == nil { try LocalDirectorySource.checkFile(url, bytes: release.bytes) }
            try files.store(signed, temporary: archive?.url ?? url)
        }.value
    }

    public func cancelDownload() { if downloadedBytes != nil { operation?.cancel() } }

    private func markReady(_ release: AppRelease) {
        status = "\(files.host.name) \(release.version) is ready to install."
        offered = nil
        action = .restart(release)
    }

    private func restart(_ release: AppRelease) async throws {
        guard await beforeInstall() else { return }
        status = "Preparing installation…"
        try await UpdateHandoff(files: files).launch(token: UUID(), release: release)
    }

    private func showRecovery(_ message: String) {
        status = message
        action = .repair
    }

    private func promptRepair(_ existing: UpdateTransaction?) async {
        guard confirmRepair(existing?.error) else { return }
        let job = existing ?? UpdateTransaction(version: files.version, build: files.build, token: UUID(), replacesApp: false)
        await finishInstallation(job)
        didRepair()
    }

    private func finishInstallation(_ job: UpdateTransaction) async {
        var attempt = job
        attempt.error = "The local update was interrupted."
        status = completingStatus
        do {
            try files.record(attempt)
            try await afterInstall()
            try await Task.detached(priority: .utility) { [files] in
                try files.complete(job)
            }.value
            status = job.replacesApp ? "\(versionLabel) installed." : "Repair completed."
            action = nil
            if !job.replacesApp, case .ready(let release) = try? await localState(),
               files.failure?.matches(release) != true {
                markReady(release)
            }
        } catch {
            attempt.error = error.localizedDescription
            if (try? files.transaction().token) == job.token {
                try? files.record(attempt)
            }
            showRecovery(error.localizedDescription)
        }
    }

    @discardableResult
    private func alert(_ title: String, _ message: String, action: String? = nil) -> Bool {
        let dialog = NSAlert()
        dialog.messageText = title
        dialog.informativeText = message
        dialog.addButton(withTitle: action ?? "OK")
        if action != nil { dialog.addButton(withTitle: "Later") }
        return dialog.runModal() == .alertFirstButtonReturn
    }
}
