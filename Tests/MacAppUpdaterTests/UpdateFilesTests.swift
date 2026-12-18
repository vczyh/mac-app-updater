import MacAppUpdaterCore
import CryptoKit
import Foundation
import Testing
@testable import MacAppUpdater

struct UpdateFilesTests {
    private let key = Curve25519.Signing.PrivateKey()
    private let data = Data("test archive".utf8)
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private let host = try! Host(info: ["CFBundleIdentifier":"example.Sample","CFBundleExecutable":"Sample"])

    private var files: UpdateFiles {
        UpdateFiles(directory: dir, publicKey: key.publicKey.rawRepresentation, version: "0.2.0", build: "10", host: host)
    }

    private func descriptor(_ version: String, build: String = "11", os: String = AppRelease.platform, arch: String = AppRelease.architecture) throws -> SignedUpdate {
        let release = AppRelease(version: version, build: build, os: os, arch: arch, minimumOS: 15,
                                 bytes: data.count, digest: Data(SHA256.hash(data: data)))
        let payload = try JSONEncoder().encode(release)
        return SignedUpdate(payload: payload, signature: try key.signature(for: payload))
    }

    private func download() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let source = dir.appendingPathComponent("input")
        try data.write(to: source)
        try files.store(descriptor("0.4.0"), temporary: source)
    }

    @Test func newerPackageSupersedesPendingOnlyAfterVerification() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try download()
        let existing = try files.validate(descriptor("0.4.0"))
        let latest = try files.validate(descriptor("0.5.0"))
        #expect(files.recommendation(latest: latest, pending: existing, manual: false) == .download)
        #expect(files.recommendation(latest: existing, pending: existing, manual: true) == .ready(existing))
        let corrupt = dir.appendingPathComponent("corrupt")
        try Data("bad".utf8).write(to: corrupt)
        #expect(throws: UpdateFailure.self) { try files.store(descriptor("0.5.0"), temporary: corrupt) }
        guard case .ready(let kept) = try files.next() else { Issue.record("Lost previous download"); return }
        #expect(kept == existing)
        try files.store(descriptor("0.5.0"), temporary: files.archive)
        guard case .ready(let replacement) = try files.next() else { Issue.record("No replacement"); return }
        #expect(replacement == latest)
        #expect(throws: UpdateFailure.self) { try files.store(descriptor("0.4.0"), temporary: files.archive) }
    }

    @Test func retryIsExplicitAndOnlySuppressesTheFailedBuild() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try download()
        let job = UpdateTransaction(version: "0.4.0", build: "11", token: UUID())
        try files.recordFailure(job, reason: "crashed")
        let bad = try files.validate(descriptor("0.4.0"))
        let rebuilt = try files.validate(descriptor("0.4.0", build: "12"))
        let newer = try files.validate(descriptor("0.5.0"))
        #expect(files.recommendation(latest: bad, pending: bad, manual: false) == .suppressed)
        #expect(files.recommendation(latest: bad, pending: nil, manual: true) == .retry)
        #expect(files.recommendation(latest: rebuilt, pending: bad, manual: false) == .download)
        #expect(files.recommendation(latest: newer, pending: nil, manual: false) == .download)
        try files.record(job)
        try files.complete(job)
        #expect(files.failure == nil)
    }

    @Test func concurrentInstallAndDownloadAreRejected() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try download()
        let lock = try UpdateLock(directory: dir)
        #expect(throws: UpdateFailure.self) { try UpdateLock(directory: dir) }
        #expect(throws: UpdateFailure.self) { try files.store(descriptor("0.5.0"), temporary: files.archive) }
        lock.unlock()
        try UpdateLock(directory: dir).unlock()
    }

    @Test func interruptedExchangeChecksBothDirectoryIdentities() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let installer = AppInstaller(files: files, application: dir.appendingPathComponent("Sample.app"))
        var job = UpdateTransaction(version: "0.4.0", build: "11", token: UUID())
        job.phase = .prepared
        let stage = files.stage(job.token).appendingPathComponent("Sample.app")
        let fm = FileManager.default
        func identity(_ url: URL) throws -> String {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            return "\(attributes[.systemNumber]!):\(attributes[.systemFileNumber]!)"
        }
        job.oldIdentity = try identity(installer.application)
        job.newIdentity = try identity(stage)
        try files.record(job)
        #expect(try !installer.switched(job))
        try UpdateFiles.exchange(installer.application, stage)
        #expect(try installer.switched(job))
        #expect(throws: UpdateFailure.self) { try installer.cancel(job) }
        // A damaged backup must not replace the active application.
        #expect(throws: UpdateFailure.self) { try installer.rollback(job, reason: "timeout") }
        #expect(try installer.switched(job))
        try fm.moveItem(at: stage, to: dir.appendingPathComponent("saved"))
        _ = try identity(stage)
        #expect(throws: UpdateFailure.self) { try installer.switched(job) }
        #expect(fm.fileExists(atPath: files.journal.path))
    }

    @Test func legacyFlatDownloadAndDirectLaunchRemainReadable() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try data.write(to: files.archive)
        try JSONEncoder().encode(descriptor("0.4.0")).write(to: files.pending)
        let job = UpdateTransaction(version: "0.4.0", build: "11", token: UUID())
        try files.record(job)
        guard case .ready(let pending) = try files.next() else { Issue.record("Lost interrupted installation"); return }
        #expect(pending.version == "0.4.0")
        try files.record(job)
        let updated = UpdateFiles(directory: dir, publicKey: files.publicKey, version: job.version, build: job.build, host: host)
        guard case .resume(let transaction) = try updated.next() else { Issue.record("Lost daemon repair"); return }
        #expect(transaction.token == job.token)
        #expect(transaction.phase == nil)
        try updated.complete(transaction)
        guard case .check = try updated.next() else { Issue.record("Expected cleanup"); return }
    }

    @Test func postInstallRepairPreservesDownload() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try download()
        let repair = UpdateTransaction(version: files.version, build: files.build, token: UUID(), replacesApp: false, error: "failed")
        try files.record(repair)
        guard case .resume(let job) = try files.next() else { Issue.record("Missing repair"); return }
        try files.complete(job)
        guard case .ready = try files.next() else { Issue.record("Lost pending download"); return }
    }

    @Test func validatesSignedPlatformAndAssetNames() throws {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        #expect(AppRelease.descriptorFilename == "update-darwin-\(arch).json")
        let release = try files.validate(descriptor("1.0.0"))
        #expect(release.filename(product: host.name) == "Sample-1.0.0-darwin-\(arch).zip")
        #expect(throws: UpdateFailure.self) { try files.validate(descriptor("1.0.0", os: "linux")) }
    }

    @Test func rejectsTamperingWrongArchAndDowngrade() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = SignedUpdate(payload: try descriptor("1.0.0").payload, signature: Data())
        #expect(throws: UpdateFailure.self) { try files.validate(bad) }
        #expect(throws: UpdateFailure.self) { try files.validate(descriptor("1.0.0", arch: "other")) }
        #expect(throws: UpdateFailure.self) { try files.store(descriptor("0.1.0"), temporary: dir) }
        try download()
        try Data("test Archive".utf8).write(to: files.archive)
        #expect(throws: UpdateFailure.self) { try files.next() }
        #expect(!FileManager.default.fileExists(atPath: files.pending.path))
    }

    @Test func exchangeCanBeReversed() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try data.write(to: files.pending)
        try Data().write(to: files.archive)
        try UpdateFiles.exchange(files.pending, files.archive)
        #expect(try Data(contentsOf: files.archive) == data)
        try UpdateFiles.exchange(files.pending, files.archive)
        #expect(try Data(contentsOf: files.pending) == data)
    }
}

extension UpdateFilesTests {
    @Test func localSourcePreservesOriginalAndChecksDigest() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("本地 Releases")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = LocalDirectorySource(directory: folder)
        let signed = try descriptor("1.2.3")
        let manifest = folder.appendingPathComponent("update-darwin-\(AppRelease.architecture).json")
        try JSONEncoder().encode(signed).write(to: manifest)
        let read = try await source.descriptorData()
        let release = try files.validate(JSONDecoder().decode(SignedUpdate.self, from: read))
        let zip = try source.archiveURL(for: release, product: "Sample")
        #expect(zip.lastPathComponent == "Sample-1.2.3-darwin-\(AppRelease.architecture).zip")
        #expect(throws: UpdateFailure.self) { try source.archiveURL(for: release, product: "../Outside") }
        try Data(repeating: 0, count: data.count).write(to: zip)
        #expect(throws: UpdateFailure.self) { try files.store(signed, temporary: zip) }
        try data.write(to: zip)
        try LocalDirectorySource.checkFile(zip, bytes: release.bytes)
        #expect(throws: UpdateFailure.self) { try LocalDirectorySource.checkFile(zip, bytes: release.bytes + 1) }
        try files.store(signed, temporary: zip)
        try files.clearDownload()
        #expect(try Data(contentsOf: zip) == data)
    }

    @Test func localSourceRejectsInvalidDescriptors() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let remote = LocalDirectorySource(directory: URL(string: "https://example.org")!)
        #expect(throws: UpdateFailure.self) { try remote.descriptorURL() }
        let source = LocalDirectorySource(directory: dir)
        let url = try source.descriptorURL()
        await #expect(throws: (any Error).self) { try await source.descriptorData() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let target = dir.appendingPathComponent("target")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        await #expect(throws: UpdateFailure.self) { try await source.descriptorData() }
        try FileManager.default.removeItem(at: url)
        try Data(count: 1024 * 1024 + 1).write(to: url)
        await #expect(throws: UpdateFailure.self) { try await source.descriptorData() }
    }
}
