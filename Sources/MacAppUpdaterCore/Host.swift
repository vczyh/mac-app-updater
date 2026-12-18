import Foundation

package struct Host: Sendable {
    package static let helper = "Contents/Helpers/MacAppUpdaterHelper"
    package static let unbundled = try! Host(info: [
        "CFBundleIdentifier": "MacAppUpdater.unbundled", "CFBundleExecutable": "App"
    ])
    package let id: String
    package let name: String
    package let executable: String
    package let folder: String
    package let resources: [String]
    package let executables: [String]

    package init(info: [String: Any]) throws {
        guard let id = info["CFBundleIdentifier"] as? String,
              let executable = info["CFBundleExecutable"] as? String else {
            throw UpdateFailure("Missing application identity.")
        }
        let name = info["MacAppUpdaterProductName"] as? String ?? info["CFBundleName"] as? String ?? executable
        let folder = info["MacAppUpdaterStorageName"] as? String ?? id
        guard [id, executable, name, folder].allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
            !$0.contains("/") && !$0.contains("\0") }) else { throw UpdateFailure("Invalid application identity.") }
        self.id = id
        self.name = name
        self.executable = executable
        self.folder = folder
        resources = info["MacAppUpdaterRequiredFiles"] as? [String] ?? []
        executables = info["MacAppUpdaterRequiredExecutables"] as? [String] ?? []
    }

    package var appName: String { name + ".app" }
    package var archiveName: String { name + ".zip" }
    package var binary: String { "Contents/MacOS/" + executable }
    package func directory(enabled: Bool) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folder).appendingPathComponent(enabled ? "Updates" : "LocalRepair")
    }
}
