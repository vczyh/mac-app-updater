import Foundation
import MacAppUpdaterCore

public typealias AppRelease = MacAppUpdaterCore.AppRelease
public typealias UpdateFailure = MacAppUpdaterCore.UpdateFailure

public protocol UpdateSource: Sendable {
    func descriptorURL() throws -> URL
    func archiveURL(for release: AppRelease, product: String) throws -> URL
}

public struct GitHubReleaseSource: UpdateSource {
    private let repository: String

    public init(repository: String) { self.repository = repository }

    public func descriptorURL() throws -> URL {
        try url("latest/download/\(AppRelease.descriptorFilename)")
    }

    public func archiveURL(for release: AppRelease, product: String) throws -> URL {
        try url("download/v\(release.version)/\(release.filename(product: product))")
    }

    private func url(_ path: String) throws -> URL {
        guard repository.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
              let base = URL(string: "https://github.com/\(repository)/releases") else {
            throw UpdateFailure("Invalid release repository.")
        }
        return base.appendingPathComponent(path)
    }
}

extension AppUpdater {
    /// Verify and unpack a release into a fresh, caller-owned staging directory.
    /// This does not touch an installed application or its update journal.
    public nonisolated static func verifyPackage(archive: URL, descriptor: URL, product: String,
                                                  bundleID: String, executable: String, storageName: String? = nil,
                                                  publicKey: Data, staging: URL) throws -> URL {
        let host = try Host(info: ["CFBundleIdentifier": bundleID, "CFBundleExecutable": executable,
                                   "MacAppUpdaterProductName": product, "MacAppUpdaterStorageName": storageName ?? bundleID])
        let files = UpdateFiles(directory: staging, publicKey: publicKey, version: "0.0.0", build: "0", host: host)
        let signed = try JSONDecoder().decode(SignedUpdate.self, from: Data(contentsOf: descriptor))
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try files.store(signed, temporary: archive)
        return try files.extractVerifiedArchive(of: staging.appendingPathComponent(host.appName),
                                            release: files.validate(signed), in: staging.appendingPathComponent("extracted"))
    }
}

/// A flat directory containing the signed descriptor and its versioned ZIP.
public struct LocalDirectorySource: UpdateSource {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func descriptorURL() throws -> URL {
        try file(AppRelease.descriptorFilename)
    }

    public func archiveURL(for release: AppRelease, product: String) throws -> URL {
        try file(release.filename(product: product))
    }

    private func file(_ name: String) throws -> URL {
        guard directory.isFileURL, (directory.host ?? "").isEmpty || directory.host == "localhost",
              !name.contains("/"), !name.contains("\0") else {
            throw UpdateFailure("Invalid local update path.")
        }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    static func checkFile(_ url: URL, bytes: Int? = nil) throws {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let size = info[.size] as? Int,
              bytes.map({ size == $0 }) ?? (size <= 1024 * 1024) else {
            throw UpdateFailure("Invalid local update file: \(url.lastPathComponent)")
        }
    }

    func descriptorData() async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let url = try descriptorURL()
            try Self.checkFile(url)
            return try Data(contentsOf: url)
        }.value
    }
}
