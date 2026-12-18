import Foundation
import MacAppUpdaterCore

public typealias AppRelease = MacAppUpdaterCore.AppRelease
public typealias UpdateFailure = MacAppUpdaterCore.UpdateFailure

public protocol UpdateSource: Sendable {
    func descriptorURL() throws -> URL
    func descriptorURL(product: String) throws -> URL
    func archiveURL(for release: AppRelease, product: String) throws -> URL
}

public extension UpdateSource {
    // Existing custom sources can keep implementing only descriptorURL().
    func descriptorURL(product: String) throws -> URL { try descriptorURL() }
}

public struct GitHubReleaseSource: UpdateSource {
    private let repository: String
    private let naming: UpdateNaming
    private let tag: String

    /// The descriptor can use {product}, {os} and {arch}. The tag and archive
    /// can also use {version} and {build} from the verified descriptor.
    public init(repository: String, descriptor: String = "update-{os}-{arch}.json",
                tag: String = "v{version}", archive: String = "{product}-{version}-{os}-{arch}.zip") {
        self.repository = repository
        self.naming = UpdateNaming(descriptor: descriptor, archive: archive)
        self.tag = tag
    }

    public func descriptorURL() throws -> URL { try descriptorURL(product: "") }

    public func descriptorURL(product: String) throws -> URL {
        try url("latest/download").appendingPathComponent(naming.descriptorName(product: product), isDirectory: false)
    }

    public func archiveURL(for release: AppRelease, product: String) throws -> URL {
        let ref = try UpdateNaming.tag(tag, for: release, product: product)
        let name = try naming.archiveName(for: release, product: product)
        return try url("download").appendingPathComponent(ref, isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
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

    private let naming: UpdateNaming

    /// File templates are relative to the same directory. No release tag is needed.
    public init(directory: URL, descriptor: String = "update-{os}-{arch}.json",
                archive: String = "{product}-{version}-{os}-{arch}.zip") {
        self.directory = directory
        self.naming = UpdateNaming(descriptor: descriptor, archive: archive)
    }

    public func descriptorURL() throws -> URL { try descriptorURL(product: "") }

    public func descriptorURL(product: String) throws -> URL {
        try file(naming.descriptorName(product: product))
    }

    public func archiveURL(for release: AppRelease, product: String) throws -> URL {
        try file(naming.archiveName(for: release, product: product))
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

    func descriptorData(product: String = "") async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let url = try descriptorURL(product: product)
            try Self.checkFile(url)
            return try Data(contentsOf: url)
        }.value
    }
}
