import Darwin
import Foundation
import UpdaterPOSIX

// The helper is the sole writer between preparation and commit. Record both
// directory identities before the exchange so recovery does not rely on phase alone.
package struct AppInstaller {
    package let files: UpdateFiles
    package let application: URL

    package init(files: UpdateFiles, application: URL) {
        self.files = files
        self.application = application
    }

    private func identity(_ url: URL) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw UpdateFailure("Missing application directory at \(url.path).")
        }
        return "\(info.st_dev):\(info.st_ino)"
    }

    private func backup(_ job: UpdateTransaction) -> URL {
        files.stage(job.token).appendingPathComponent(files.host.appName)
    }

    package func prepare(_ release: AppRelease, token: UUID) throws -> UpdateTransaction {
        let stage = files.stage(token)
        guard !FileManager.default.fileExists(atPath: stage.path) else { throw UpdateFailure("Stage already exists.") }
        do {
            let next = try files.extractVerifiedArchive(of: application, release: release, in: stage)
            var job = UpdateTransaction(version: release.version, build: release.build, token: token)
            job.phase = .prepared
            job.previousVersion = files.version
            job.previousBuild = files.build
            job.oldIdentity = try identity(application)
            job.newIdentity = try identity(next)
            try files.record(job)
            return job
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
    }

    package func switched(_ job: UpdateTransaction) throws -> Bool {
        let current = try identity(application)
        let other = try identity(backup(job))
        if current == job.newIdentity && other == job.oldIdentity { return true }
        if current == job.oldIdentity && other == job.newIdentity { return false }
        throw UpdateFailure("Application changed during installation. Backup retained at \(backup(job).path).")
    }

    package func cancel(_ job: UpdateTransaction) throws {
        guard try !switched(job), try files.transaction().token == job.token else {
            throw UpdateFailure("Cannot discard an active installation.")
        }
        try FileManager.default.removeItem(at: files.journal)
        try? FileManager.default.removeItem(at: files.stage(job.token))
    }

    package func rollback(_ job: UpdateTransaction, reason: String) throws {
        guard try switched(job), try files.transaction().token == job.token else {
            throw UpdateFailure("Cannot restore an unrelated installation.")
        }
        try files.verifyApp(backup(job), version: job.previousVersion, build: job.previousBuild)
        try UpdateFiles.exchange(application, backup(job))
        try files.recordFailure(job, reason: reason)
        try files.clearDownload()
        try cancel(job)
    }

    // Called only after the original app has exited. No post-install work may begin
    // until the committed journal is durably visible to the new process.
    package func install(_ prepared: UpdateTransaction) throws {
        var job = prepared
        guard try !switched(job), try files.transaction().token == job.token else {
            throw UpdateFailure("Installation has changed.")
        }
        try UpdateFiles.exchange(application, backup(job))
        var pid: pid_t?
        do {
            job.phase = .monitoring
            try files.record(job)
            let deadline = ContinuousClock.now + .seconds(30)
            let (channel, child) = try Channel.launch(application.appendingPathComponent(files.host.binary), token: job.token)
            pid = child
            let outcome = mu_wait_exit(child, 5000)
            guard outcome == ETIMEDOUT else {
                if outcome == 0 { throw Channel.Failure.disconnected }
                throw POSIXError(.init(rawValue: outcome) ?? .EIO)
            }
            try channel.send(Message(.probe, job.token))
            let ready = try channel.receive(token: job.token, until: deadline)
            guard ready.type == .ready, ready.pid == child, ready.version == job.version, ready.build == job.build,
                  try switched(job) else { throw Channel.Failure.invalid }
            guard mu_wait_exit(child, 0) == ETIMEDOUT else { throw Channel.Failure.disconnected }
            job.phase = .committed
            try files.record(job)
            // The journal is authoritative if the notification is lost.
            try? channel.send(Message(.committed, job.token))
        } catch {
            if let pid { try stop(pid) }
            let reason: String
            switch error {
            case Channel.Failure.timeout: reason = "timeout"
            case Channel.Failure.disconnected: reason = "crashed"
            case Channel.Failure.invalid: reason = "invalidResponse"
            default: reason = "launchFailed"
            }
            try rollback(job, reason: reason)
            throw error
        }
    }

    private func stop(_ pid: pid_t) throws {
        // Keep the child unreaped until signaling is finished to prevent PID reuse.
        let result = waitpid(pid, nil, WNOHANG)
        if result == pid { return }
        guard result == 0 else { throw UpdateFailure("Cannot confirm child process identity.") }
        for signal in [SIGTERM, SIGKILL] {
            guard kill(pid, signal) == 0 || errno == ESRCH else { break }
            if mu_wait_exit(pid, 2000) == 0, waitpid(pid, nil, WNOHANG) == pid { return }
        }
        throw UpdateFailure("Could not stop the replacement. Backup retained.")
    }
}
