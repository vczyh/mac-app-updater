import Darwin
import Foundation
import UpdaterPOSIX

// Protocol version is independent of SDK and host versions. A transaction uses
// separate connections for the old app and its replacement.
package struct Message: Codable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case install, recover, prepared, proceed, probe, ready, committed, failure
    }
    package let protocolVersion: Int
    package let type: Kind
    package let token: UUID
    package var digest: Data?
    package var pid: Int32?
    package var version: String?
    package var build: String?
    package var detail: String?

    package init(_ type: Kind, _ token: UUID) {
        protocolVersion = 1
        self.type = type
        self.token = token
    }
}

// A single owner drives each connection synchronously. On the app side these
// calls run on a background queue, never the main actor or a cooperative thread.
package final class Channel {
    package enum Failure: LocalizedError, Equatable {
        case timeout, disconnected, invalid
        package var errorDescription: String? {
            switch self {
            case .timeout: "The update timed out."
            case .disconnected: "The updater connection closed unexpectedly."
            case .invalid: "The updater received an invalid response."
            }
        }
    }
    package static let argument = "--mac-app-updater-v1="
    private static let limit = 8192
    private let fd: Int32
    private var input = Data()

    package init(taking descriptor: Int32) throws {
        var yes: Int32 = 1
        guard descriptor > STDERR_FILENO, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
            let code = errno
            close(descriptor)
            throw POSIXError(.init(rawValue: code) ?? .EBADF)
        }
        fd = descriptor
    }

    deinit { close(fd) }

    package static func protectInheritedSocket() throws {
        guard CommandLine.arguments.contains(where: { $0.hasPrefix(argument) }) else { return }
        var address = sockaddr()
        var size = socklen_t(MemoryLayout.size(ofValue: address))
        guard getpeername(Int32(MU_CHANNEL), &address, &size) == 0, address.sa_family == AF_UNIX,
              fcntl(Int32(MU_CHANNEL), F_SETFD, FD_CLOEXEC) == 0 else {
            throw UpdateFailure("Missing updater socket.")
        }
    }

    package static func inherited() throws -> Channel {
        try protectInheritedSocket()
        return try Channel(taking: Int32(MU_CHANNEL))
    }

    package static func launch(_ executable: URL, token: UUID) throws -> (Channel, pid_t) {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        // If the host closed a standard stream, socketpair can return 0, 1 or 2.
        // Relocate both ends before inheriting stdio or mapping the child's FD.
        for i in pair.indices {
            if pair[i] <= MU_CHANNEL {
                let copy = fcntl(pair[i], F_DUPFD_CLOEXEC, Int32(MU_CHANNEL) + 1)
                close(pair[i])
                pair[i] = copy
            }
            guard pair[i] >= 0, fcntl(pair[i], F_SETFD, FD_CLOEXEC) == 0 else {
                for fd in pair where fd >= 0 { close(fd) }
                throw UpdateFailure("Could not reserve a dedicated updater socket.")
            }
        }
        defer { close(pair[1]) }
        let endpoint = try Channel(taking: pair[0])
        var pid: pid_t = 0
        let rc = mu_spawn(executable.path, argument + token.uuidString, pair[1], &pid)
        guard rc == 0 else { throw POSIXError(.init(rawValue: rc) ?? .EIO) }
        return (endpoint, pid)
    }

    private func wait(_ events: Int16, until deadline: ContinuousClock.Instant) throws {
        var item = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw Failure.timeout }
            let ms = left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000
            // One blocking readiness wait with a deadline, not a periodic timer.
            let n = poll(&item, 1, Int32(clamping: ms + 1))
            if n > 0 { return }
            if n == 0 { throw Failure.timeout }
            if errno != EINTR { throw Failure.disconnected }
        }
    }

    package func send(_ message: Message) throws {
        var data = try JSONEncoder().encode(message)
        guard data.count <= Self.limit else { throw Failure.invalid }
        data.append(10)
        let end = ContinuousClock.now + .seconds(2)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(Int16(POLLOUT), until: end)
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_DONTWAIT)
                if n > 0 { offset += n }
                else if n == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.disconnected }
            }
        }
    }

    package func receive(token: UUID, until deadline: ContinuousClock.Instant) throws -> Message {
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            if let i = input.firstIndex(of: 10) {
                let line = input[..<i]
                guard line.count <= Self.limit, let message = try? JSONDecoder().decode(Message.self, from: line),
                      message.protocolVersion == 1, message.token == token else { throw Failure.invalid }
                input.removeSubrange(...i)
                if message.type == .failure { throw UpdateFailure(message.detail ?? "Installation failed.") }
                return message
            }
            guard input.count <= Self.limit else { throw Failure.invalid }
            try wait(Int16(POLLIN), until: deadline)
            let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            if n > 0 { input.append(contentsOf: buffer.prefix(n)) }
            else if n == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.disconnected }
        }
    }
}
