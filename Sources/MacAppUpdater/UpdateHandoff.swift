import AppKit
import MacAppUpdaterCore

// Keep blocking socket waits off the main actor and the cooperative executor.
private func performIO<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { try operation() })
        }
    }
}

@MainActor
struct UpdateHandoff {
    let files: UpdateFiles

    func launch(token: UUID, release: AppRelease?) async throws {
        let helper = Bundle.main.bundleURL.appendingPathComponent(Host.helper)
        try await performIO {
            let (channel, pid) = try Channel.launch(helper, token: token)
            // Reap the short-lived child on a rejected or cancelled handoff.
            DispatchQueue.global(qos: .utility).async {
                while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
            }
            var request = Message(release == nil ? .recover : .install, token)
            request.digest = release?.digest
            try channel.send(request)
            let response = try channel.receive(token: token, until: .now + .seconds(120))
            guard response.type == .prepared else { throw Channel.Failure.invalid }
            try channel.send(Message(.proceed, token))
        }
        NSApp.terminate(nil)
    }

    func confirm(_ job: UpdateTransaction, isReady: @escaping @MainActor @Sendable () -> Bool) async throws -> UpdateTransaction {
        guard job.version == files.version, job.build == files.build else {
            throw UpdateFailure("The installed application does not match the upgrade.")
        }
        return try await performIO { [files] in
            let channel = try Channel.inherited()
            let deadline = ContinuousClock.now + .seconds(35)
            guard try channel.receive(token: job.token, until: deadline).type == .probe,
                  DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { isReady() } }) else {
                throw UpdateFailure("Startup did not complete.")
            }
            var ready = Message(.ready, job.token)
            ready.version = files.version
            ready.build = files.build
            ready.pid = getpid()
            try channel.send(ready)
            do {
                guard try channel.receive(token: job.token, until: deadline).type == .committed else {
                    throw Channel.Failure.invalid
                }
            } catch Channel.Failure.disconnected {
                // The helper may have exited after committing but before notifying.
            }
            let current = try files.transaction()
            guard current.token == job.token, current.phase == .committed else {
                throw UpdateFailure("Installer interrupted. Reopen the application to recover.")
            }
            return current
        }
    }
}
