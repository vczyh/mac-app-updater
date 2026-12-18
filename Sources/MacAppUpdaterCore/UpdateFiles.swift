import CryptoKit
import Darwin
import Foundation

public struct UpdateFailure: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

package struct SignedUpdate: Codable, Sendable {
    package let payload: Data
    package let signature: Data

    package init(payload: Data, signature: Data) {
        self.payload = payload
        self.signature = signature
    }
}

public struct AppRelease: Codable, Equatable, Sendable {
    public let version: String
    public let build: String
    public let os: String
    public let arch: String
    public let minimumOS: Int
    public let bytes: Int
    public let digest: Data

    public init(version: String, build: String, os: String, arch: String, minimumOS: Int, bytes: Int, digest: Data) {
        self.version = version
        self.build = build
        self.os = os
        self.arch = arch
        self.minimumOS = minimumOS
        self.bytes = bytes
        self.digest = digest
    }

    public static func compareSemver(_ a: String, _ b: String) -> Int {
        func parse(_ raw: String) -> [Int] {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") { s = String(s.dropFirst(1)) }
            if let dash = s.firstIndex(of: "-") { s = String(s[..<dash]) }
            let parts = s.split(separator: ".").compactMap { Int($0) }
            return [
                parts.count > 0 ? parts[0] : 0,
                parts.count > 1 ? parts[1] : 0,
                parts.count > 2 ? parts[2] : 0,
            ]
        }
        let pa = parse(a)
        let pb = parse(b)
        for i in 0..<3 {
            if pa[i] < pb[i] { return -1 }
            if pa[i] > pb[i] { return 1 }
        }
        return 0
    }

    public static let platform = "darwin"
    #if arch(arm64)
    public static let architecture = "arm64"
    #else
    public static let architecture = "amd64"
    #endif

    public static var descriptorFilename: String { "update-\(platform)-\(architecture).json" }
    public func filename(product: String) -> String { "\(product)-\(version)-\(os)-\(arch).zip" }

    public func newer(than current: String, build currentBuild: String) -> Bool {
        let order = Self.compareSemver(version, current)
        return order > 0 || (order == 0 && (Int(build) ?? 0) > (Int(currentBuild) ?? 0))
    }

    public func verifyArchive(_ url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == bytes, Data(SHA256.hash(data: data)) == digest else {
            throw UpdateFailure("Update archive failed verification. Download it again.")
        }
    }
}

package struct UpdateTransaction: Codable, Sendable {
    package let version: String
    package let build: String
    package let token: UUID
    package var replacesApp = true
    package var error: String?
    // Absent for upgrades initiated by older clients and for post-install repairs.
    package enum Phase: String, Codable, Sendable { case prepared, monitoring, committed }
    package var phase: Phase?
    package var oldIdentity: String?
    package var newIdentity: String?
    package var previousVersion: String?
    package var previousBuild: String?

    package init(version: String, build: String, token: UUID, replacesApp: Bool = true, error: String? = nil) {
        self.version = version
        self.build = build
        self.token = token
        self.replacesApp = replacesApp
        self.error = error
    }
}

// A signed descriptor binds the exact ZIP digest to the version, operating system and architecture.
// Never take paths, executable arguments or download URLs from a pending file.
package struct UpdateFiles: Sendable {
    package let directory: URL
    package let publicKey: Data
    package let version: String
    package let build: String
    package let host: Host

    package init(directory: URL, publicKey: Data, version: String, build: String, host: Host) {
        self.host = host
        self.directory = directory
        self.publicKey = publicKey
        self.version = version
        self.build = build
    }

    // Swap the archive and signed descriptor together. Read legacy flat downloads too.
    private var pair: URL { directory.appendingPathComponent("Pending") }
    private var downloadDirectory: URL {
        FileManager.default.fileExists(atPath: pair.path) ? pair : directory
    }
    package var pending: URL { downloadDirectory.appendingPathComponent("pending.json") }
    package var archive: URL { downloadDirectory.appendingPathComponent(host.archiveName) }
    package var journal: URL { directory.appendingPathComponent("transaction.json") }

    package enum Next {
        case resume(UpdateTransaction)
        case ready(AppRelease)
        case check
    }

    package func validate(_ signed: SignedUpdate) throws -> AppRelease {
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        guard key.isValidSignature(signed.signature, for: signed.payload) else {
            throw UpdateFailure("Invalid update signature.")
        }
        let release = try JSONDecoder().decode(AppRelease.self, from: signed.payload)
        guard release.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              Int(release.build) != nil, release.bytes > 0, release.bytes <= 512 * 1024 * 1024,
              release.digest.count == 32, release.os == AppRelease.platform,
              release.arch == AppRelease.architecture,
              release.minimumOS <= ProcessInfo.processInfo.operatingSystemVersion.majorVersion else {
            throw UpdateFailure("This update is incompatible with this Mac.")
        }
        return release
    }

    package func next() throws -> Next {
        let fm = FileManager.default
        if fm.fileExists(atPath: journal.path) {
            let transaction = try transaction()
            let interrupted = transaction.phase == .prepared || transaction.phase == .monitoring
            let previous = transaction.previousVersion == version && transaction.previousBuild == build
            if (interrupted && previous) || (transaction.version == version && transaction.build == build) {
                return .resume(transaction)
            }
            // The swap was interrupted, or the app was replaced manually.
            try fm.removeItem(at: journal)
        }
        guard fm.fileExists(atPath: pending.path) else { return .check }
        let descriptor = try Data(contentsOf: pending)
        do {
            let signed = try JSONDecoder().decode(SignedUpdate.self, from: descriptor)
            let release = try validate(signed)
            if release.newer(than: version, build: build), fm.fileExists(atPath: archive.path) {
                try release.verifyArchive(archive)
                return .ready(release)
            }
        } catch let error as CocoaError where error.code != .fileReadCorruptFile {
            throw error
        } catch {
            try clearDownload()
            throw error
        }
        try clearDownload()
        return .check
    }

    package func store(_ signed: SignedUpdate, temporary: URL) throws {
        let release = try validate(signed)
        guard release.newer(than: version, build: build) else { throw UpdateFailure("Not a newer update.") }
        let lock = try UpdateLock(directory: directory)
        defer { lock.unlock() }
        let state = try next()
        switch state {
        case .resume: throw UpdateFailure("Complete the existing update first.")
        case .ready(let current):
            guard release.newer(than: current.version, build: current.build) else {
                throw UpdateFailure("An equal or newer download already exists.")
            }
        case .check: break
        }
        let fm = FileManager.default
        let stage = directory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let copy = stage.appendingPathComponent(host.archiveName)
        try fm.copyItem(at: temporary, to: copy)
        try release.verifyArchive(copy)
        try JSONEncoder().encode(signed).write(to: stage.appendingPathComponent("pending.json"))
        if fm.fileExists(atPath: pair.path) {
            try Self.exchange(stage, pair)
        } else {
            try fm.moveItem(at: stage, to: pair)
            for name in ["pending.json", host.archiveName] { try? fm.removeItem(at: directory.appendingPathComponent(name)) }
        }
    }

    package func record(_ transaction: UpdateTransaction) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(transaction).write(to: journal, options: .atomic)
    }

    package func complete(_ job: UpdateTransaction, now: Date = Date()) throws {
        guard try transaction().token == job.token else {
            throw UpdateFailure("The installation transaction has changed.")
        }
        if job.replacesApp {
            try clearDownload()
            if let failure {
                let order = AppRelease.compareSemver(job.version, failure.version)
                if order > 0 || (order == 0 && (Int(job.build) ?? 0) >= (Int(failure.build) ?? 0)) {
                    try? FileManager.default.removeItem(at: failureURL)
                }
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(job.token.uuidString))
        }
        try FileManager.default.removeItem(at: journal)
        if job.replacesApp {
            pruneBackups(excluding: job.token, now: now)
        }
    }

    package func clearDownload() throws {
        if FileManager.default.fileExists(atPath: pair.path) {
            try FileManager.default.removeItem(at: pair)
            return
        }
        for url in [pending, archive] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    // Caller holds the upgrade lock and just verified this exact archive.
    package func extractVerifiedArchive(of application: URL, release: AppRelease, in staging: URL) throws -> URL {
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: application.deletingLastPathComponent().path) else {
            throw UpdateFailure("Move the app to a writable Applications folder before installing.")
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, staging.path])
        let app = staging.appendingPathComponent(host.appName)
        try verifyApp(app, version: release.version, build: release.build)
        return app
    }

    package func verifyApp(_ app: URL, version: String?, build: String?) throws {
        let fm = FileManager.default
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        // Bundle(url:) can cache metadata for the pre-swap path.
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version, let build, info["CFBundleIdentifier"] as? String == host.id,
              info["CFBundleExecutable"] as? String == host.executable,
              info["CFBundleShortVersionString"] as? String == version,
              info["CFBundleVersion"] as? String == build,
              info["MacAppUpdaterPublicKey"] as? String == publicKey.base64EncodedString(),
              info["CFBundlePackageType"] as? String == "APPL",
              let incoming = try? Host(info: info), incoming.folder == host.folder, incoming.name == host.name,
              host.resources.allSatisfy({ fm.fileExists(atPath: app.appendingPathComponent($0).path) }),
              ([Host.helper, host.binary] + host.executables).allSatisfy({
                  fm.isExecutableFile(atPath: app.appendingPathComponent($0).path)
              }) else {
            throw UpdateFailure("The app identity, version or update key does not match.")
        }
    }

    private func run(_ executable: String, _ args: [String]) throws {
        let task = Process()
        task.standardError = FileHandle.nullDevice
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = args
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw UpdateFailure("Could not unpack or verify the new application.")
        }
    }

    package static func exchange(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }
}
