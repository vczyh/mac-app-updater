import Darwin
import Foundation

package final class UpdateLock {
    private var fd: Int32

    package init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fd = open(directory.appendingPathComponent(".upgrade.lock").path,
                  O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            fd = -1
            throw UpdateFailure("Another application update is in progress.")
        }
    }

    package func unlock() {
        guard fd >= 0 else { return }
        // Release before close even if another process is between fork and exec.
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { unlock() }
}

package struct FailedUpdate: Codable, Sendable {
    package let version: String
    package let build: String
    package let reason: String
    package let failedAt: Date

    package func matches(_ release: AppRelease) -> Bool {
        version == release.version && build == release.build
    }
}

extension UpdateFiles {
    package enum Recommendation: Equatable {
        case current, ready(AppRelease), download, retry, suppressed
    }

    package func recommendation(latest: AppRelease, pending: AppRelease?, manual: Bool) -> Recommendation {
        let failed = failure
        if let pending, failed?.matches(pending) != true,
           !latest.newer(than: pending.version, build: pending.build) {
            return .ready(pending)
        }
        guard latest.newer(than: version, build: build) else { return .current }
        if failed?.matches(latest) == true { return manual ? .retry : .suppressed }
        return .download
    }

    package var failureURL: URL { directory.appendingPathComponent("failed.json") }
    package var failure: FailedUpdate? {
        guard let data = try? Data(contentsOf: failureURL) else { return nil }
        return try? JSONDecoder().decode(FailedUpdate.self, from: data)
    }

    package func recordFailure(_ job: UpdateTransaction, reason: String) throws {
        let failure = FailedUpdate(version: job.version, build: job.build, reason: reason, failedAt: Date())
        try JSONEncoder().encode(failure).write(to: failureURL, options: .atomic)
    }

    package func stage(_ token: UUID) -> URL { directory.appendingPathComponent(token.uuidString) }

    package func transaction() throws -> UpdateTransaction {
        try JSONDecoder().decode(UpdateTransaction.self, from: Data(contentsOf: journal))
    }
}
