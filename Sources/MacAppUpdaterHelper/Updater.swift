import MacAppUpdaterCore
import UpdaterPOSIX
import Darwin
import Foundation

// A one-shot child of the installed host app. It has no service registration,
// network client or caller-supplied executable paths.
@main
struct Updater {
    static func main() {
        do {
            guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix(Channel.argument),
                  let token = UUID(uuidString: String(CommandLine.arguments[1].dropFirst(Channel.argument.count))) else {
                throw UpdateFailure("Launch the installer from its host.")
            }
            let channel = try Channel.inherited()
            do { try run(channel, token: token) }
            catch {
                var message = Message(.failure, token)
                message.detail = error.localizedDescription
                try? channel.send(message)
                throw error
            }
        } catch {
            FileHandle.standardError.write(Data(error.localizedDescription.utf8))
            exit(1)
        }
    }

    static func run(_ channel: Channel, token: UUID) throws {
        let args = CommandLine.arguments
        let parent = getppid()
        let app = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard parent > 1, proc_pidpath(parent, &path, UInt32(path.count)) > 0 else {
            throw UpdateFailure("Cannot identify the initiating application.")
        }
        let caller = String(decoding: path.prefix { $0 != 0 }, as: UTF8.self)
        guard let info = Bundle(url: app)?.infoDictionary,
              let version = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String,
              let raw = info["MacAppUpdaterPublicKey"] as? String,
              let key = Data(base64Encoded: raw), key.count == 32 else {
            throw UpdateFailure("Invalid host metadata.")
        }
        let host = try Host(info: info)
        guard URL(fileURLWithPath: caller).resolvingSymlinksInPath().path == app.appendingPathComponent(host.binary).path else {
            throw UpdateFailure("Launch the installer from its host.")
        }
        let request = try channel.receive(token: token, until: .now + .seconds(10))
        guard request.type == .recover || request.type == .install else { throw Channel.Failure.invalid }
        let directory = host.directory(enabled: true)
        let files = UpdateFiles(directory: directory, publicKey: key, version: version, build: build, host: host)
        let lock = try UpdateLock(directory: directory)
        defer { lock.unlock() }
        try files.verifyApp(app, version: version, build: build)
        let installer = AppInstaller(files: files, application: app)
        let recovery = request.type == .recover
        let job: UpdateTransaction
        if recovery {
            job = try files.transaction()
            guard job.token == token, job.phase == .prepared || job.phase == .monitoring,
                  try installer.switched(job) else { throw UpdateFailure("No interrupted update to restore.") }
        } else {
            guard case .ready(let release) = try files.next(),
                  release.digest == request.digest else { throw UpdateFailure("Update changed.") }
            job = try installer.prepare(release, token: token)
        }
        do {
            try channel.send(Message(.prepared, token))
            guard try channel.receive(token: token, until: .now + .seconds(30)).type == .proceed,
                  getppid() != parent || mu_wait_exit(parent, 30000) == 0 else {
                throw UpdateFailure("The original application did not exit.")
            }
        } catch {
            if !recovery { try installer.cancel(job) }
            if case Channel.Failure.disconnected = error { return }
            throw error
        }

        do {
            if recovery {
                try installer.rollback(job, reason: "interrupted")
            } else {
                try installer.install(job)
                return
            }
        } catch {
            // Only relaunch if the previous app is actually back in place.
            if FileManager.default.fileExists(atPath: files.journal.path) {
                guard try !installer.switched(job) else { throw error }
                try installer.cancel(job)
            }
        }
        try files.verifyApp(app, version: job.previousVersion, build: job.previousBuild)
        lock.unlock()
        var pid: pid_t = 0
        let rc = mu_spawn(app.appendingPathComponent(host.binary).path,
                          "--mac-app-updater-rollback=\(job.version)", -1, &pid)
        if rc != 0 { throw POSIXError(.init(rawValue: rc) ?? .EIO) }
    }
}
