import Foundation
@testable import MacAppUpdaterCore
import Testing

struct BackupCleanupTests {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let host = try! Host(info: ["CFBundleIdentifier": "example.Sample", "CFBundleExecutable": "Sample"])
    private var files: UpdateFiles {
        UpdateFiles(directory: root.appendingPathComponent("Updates"), publicKey: Data(),
                    version: "2.0.0", build: "2", host: host)
    }
    private let week: TimeInterval = 7 * 24 * 60 * 60
    private var later: Date { Date().addingTimeInterval(week + 3600) }

    // Model a legacy backup without the modern helper or updater metadata.
    private func backup(_ folder: URL, id: String = "example.Sample") throws {
        let contents = folder.appendingPathComponent("Sample.app/Contents")
        try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": id, "CFBundleExecutable": "Sample"]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
        let executable = contents.appendingPathComponent("MacOS/Sample")
        try Data("fixture".utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    @Test func successfulUpgradePrunesOnlyExpiredBackups() throws {
        defer { try? fm.removeItem(at: root) }
        let old = files.stage(UUID())
        let touched = files.stage(UUID())
        try backup(old)
        try backup(touched)
        let now = later
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: touched.path)
        let job = UpdateTransaction(version: files.version, build: files.build, token: UUID())
        try backup(files.stage(job.token))
        try files.record(job)
        try files.complete(job, now: now)
        #expect(!fm.fileExists(atPath: old.path))
        #expect(fm.fileExists(atPath: touched.path))
        #expect(!fm.fileExists(atPath: files.stage(job.token).path))
        #expect(!fm.fileExists(atPath: files.journal.path))
    }

    @Test func sevenDaysIsNotExpiredAndCompletedTokenIsExcluded() throws {
        defer { try? fm.removeItem(at: root) }
        let token = UUID()
        let folder = files.stage(token)
        try backup(folder)
        let attrs = try fm.attributesOfItem(atPath: folder.path)
        let modified = try #require(attrs[.modificationDate] as? Date)
        files.pruneBackups(excluding: UUID(), now: modified.addingTimeInterval(week))
        #expect(fm.fileExists(atPath: folder.path))
        files.pruneBackups(excluding: token, now: later)
        #expect(fm.fileExists(atPath: folder.path))
    }

    @Test func busyLockOrJournalPreventsDeletion() throws {
        defer { try? fm.removeItem(at: root) }
        let job = UpdateTransaction(version: files.version, build: files.build, token: UUID())
        let folder = files.stage(job.token)
        try backup(folder)
        let lock = try UpdateLock(directory: files.directory)
        files.pruneBackups(excluding: UUID(), now: later)
        lock.unlock()
        #expect(fm.fileExists(atPath: folder.path))
        try files.record(job)
        files.pruneBackups(excluding: UUID(), now: later)
        #expect(fm.fileExists(atPath: folder.path))
        try Data("invalid".utf8).write(to: files.journal)
        files.pruneBackups(excluding: UUID(), now: later)
        #expect(fm.fileExists(atPath: folder.path))
    }

    @Test func staleCompletionCannotRemoveANewerTransaction() throws {
        defer { try? fm.removeItem(at: root) }
        let first = UpdateTransaction(version: files.version, build: files.build, token: UUID())
        let next = UpdateTransaction(version: "3.0.0", build: "3", token: UUID())
        try backup(files.stage(next.token))
        try files.record(next)
        #expect(throws: UpdateFailure.self) { try files.complete(first, now: later) }
        #expect(try files.transaction().token == next.token)
        #expect(fm.fileExists(atPath: files.stage(next.token).path))
    }

    @Test func repairAndOrdinaryStartupLeaveBackupsAlone() throws {
        defer { try? fm.removeItem(at: root) }
        let folder = files.stage(UUID())
        try backup(folder)
        let repair = UpdateTransaction(version: files.version, build: files.build,
                                       token: UUID(), replacesApp: false)
        try files.record(repair)
        try files.complete(repair, now: later)
        _ = try files.next()
        #expect(fm.fileExists(atPath: folder.path))
    }

    @Test func preserveUnrelatedContentsAndLinks() throws {
        defer { try? fm.removeItem(at: root) }
        let external = root.appendingPathComponent("external")
        let ordinary = files.directory.appendingPathComponent("Pending")
        let other = files.stage(UUID())
        let extra = files.stage(UUID())
        let invalid = files.stage(UUID())
        let link = files.stage(UUID())
        let linkedApp = files.stage(UUID())
        let valid = files.stage(UUID())
        for path in [external, ordinary, extra, invalid, valid] { try backup(path) }
        try backup(other, id: "example.Other")
        try Data().write(to: extra.appendingPathComponent(".hidden"))
        try Data().write(to: invalid.appendingPathComponent("Sample.app/Contents/Info.plist"))
        try fm.createSymbolicLink(at: link, withDestinationURL: external)
        try fm.createDirectory(at: linkedApp, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: linkedApp.appendingPathComponent(host.appName),
                                  withDestinationURL: external.appendingPathComponent(host.appName))
        files.pruneBackups(excluding: UUID(), now: later)
        for path in [ordinary, other, extra, invalid, link, linkedApp, external] {
            #expect(fm.fileExists(atPath: path.appendingPathComponent(host.appName).appendingPathComponent(host.binary).path))
        }
        #expect(!fm.fileExists(atPath: valid.path))
    }
}
