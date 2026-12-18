import Darwin
import Foundation

extension UpdateFiles {
    /// Best effort only. A missed pass can wait until the next successful upgrade.
    func pruneBackups(excluding completed: UUID, now: Date) {
        let fm = FileManager.default
        guard let root = try? fm.attributesOfItem(atPath: directory.path),
              root[.type] as? FileAttributeType == .typeDirectory,
              let lock = try? UpdateLock(directory: directory) else { return }
        defer { lock.unlock() }

        // A new transaction may have started after we removed our own journal.
        // Even a damaged journal must protect its backup.
        guard let entries = try? fm.contentsOfDirectory(atPath: directory.path),
              !entries.contains(journal.lastPathComponent) else { return }

        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        for name in entries {
            guard let token = UUID(uuidString: name), name == token.uuidString,
                  token != completed else { continue }
            let folder = stage(token)
            do {
                guard try isHistoricalBackup(folder, before: cutoff) else { continue }
                // Only remove the validated bundle. Leave any newly added siblings alone.
                try fm.removeItem(at: folder.appendingPathComponent(host.appName))
                _ = rmdir(folder.path)
            } catch {
                continue
            }
        }
    }

    private func isHistoricalBackup(_ folder: URL, before cutoff: Date) throws -> Bool {
        let fm = FileManager.default
        // Inspect each component without following symbolic links. Use the age of
        // the staging directory, not the creation date of the bundled application.
        let attributes = try fm.attributesOfItem(atPath: folder.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let created = attributes[.creationDate] as? Date, created < cutoff,
              let modified = attributes[.modificationDate] as? Date, modified < cutoff,
              try fm.contentsOfDirectory(atPath: folder.path) == [host.appName] else { return false }

        let app = folder.appendingPathComponent(host.appName)
        let contents = app.appendingPathComponent("Contents")
        let plist = contents.appendingPathComponent("Info.plist")
        let binary = app.appendingPathComponent(host.binary)
        for path in [app, contents, contents.appendingPathComponent("MacOS")] {
            guard try fm.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType == .typeDirectory
            else { return false }
        }
        guard try fm.attributesOfItem(atPath: plist.path)[.type] as? FileAttributeType == .typeRegular,
              try fm.attributesOfItem(atPath: binary.path)[.type] as? FileAttributeType == .typeRegular,
              fm.isExecutableFile(atPath: binary.path) else { return false }

        // Older backups can predate the helper and MacAppUpdater-specific keys.
        let data = try Data(contentsOf: plist)
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return info["CFBundlePackageType"] as? String == "APPL" &&
            info["CFBundleIdentifier"] as? String == host.id &&
            info["CFBundleExecutable"] as? String == host.executable
    }
}
