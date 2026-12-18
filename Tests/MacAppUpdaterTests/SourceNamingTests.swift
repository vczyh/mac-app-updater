import Foundation
import MacAppUpdater
import Testing

struct SourceNamingTests {
    private let release = AppRelease(version: "1.2.3", build: "42", os: AppRelease.platform,
                                     arch: AppRelease.architecture, minimumOS: 15,
                                     bytes: 1, digest: Data(count: 32))
    private let directory = URL(fileURLWithPath: "/tmp/Test Releases", isDirectory: true)
    private let base = "https://github.com/owner/repo/releases"

    @Test func defaultURLsRemainCompatible() throws {
        let github = GitHubReleaseSource(repository: "owner/repo")
        let local = LocalDirectorySource(directory: directory)
        let json = AppRelease.descriptorFilename
        let zip = release.filename(product: "Sample")
        #expect(try github.descriptorURL().absoluteString == "\(base)/latest/download/\(json)")
        #expect(try github.archiveURL(for: release, product: "Sample").absoluteString ==
                "\(base)/download/v1.2.3/\(zip)")
        #expect(try local.descriptorURL() == directory.appendingPathComponent(json))
        #expect(try local.archiveURL(for: release, product: "Sample") == directory.appendingPathComponent(zip))
    }

    @Test func templateURLsThroughProtocol() throws {
        let source: any UpdateSource = GitHubReleaseSource(
            repository: "owner/repo", descriptor: "{product}.{os}.{arch}.json",
            tag: "{product}-{version}-b{build}", archive: "{os}-{arch}-{version}-{build}-{product}.zip")
        let arch = AppRelease.architecture
        #expect(try source.descriptorURL(product: "Sample").absoluteString ==
                "\(base)/latest/download/Sample.darwin.\(arch).json")
        #expect(try source.archiveURL(for: release, product: "Sample").absoluteString ==
                "\(base)/download/Sample-1.2.3-b42/darwin-\(arch)-1.2.3-42-Sample.zip")
        #expect(throws: UpdateFailure.self) { try source.descriptorURL() }
    }

    @Test func literalAndPartialOverrides() throws {
        let github = GitHubReleaseSource(repository: "owner/repo", descriptor: "latest.json",
                                         tag: "stable", archive: "my app.zip")
        #expect(try github.descriptorURL().lastPathComponent == "latest.json")
        #expect(try github.archiveURL(for: release, product: "Sample").absoluteString ==
                "\(base)/download/stable/my%20app.zip")
        let local = LocalDirectorySource(directory: directory, archive: "{build}.{build}.zip")
        #expect(try local.descriptorURL().lastPathComponent == AppRelease.descriptorFilename)
        #expect(try local.archiveURL(for: release, product: "Sample").lastPathComponent == "42.42.zip")
    }

    @Test func valuesAreNotExpandedTwice() throws {
        let local = LocalDirectorySource(directory: directory, descriptor: "{product}.json")
        let product = "测试 {build}"
        #expect(try local.descriptorURL(product: product).lastPathComponent == product + ".json")
        let source = GitHubReleaseSource(repository: "owner/repo", archive: "{product}.zip")
        let url = try source.archiveURL(for: release, product: "Test #1")
        #expect(url.fragment == nil)
        #expect(url.lastPathComponent == "Test #1.zip")
    }

    @Test func rejectInvalidNamesAndUnavailableTokens() {
        for name in ["", " ", ".", "..", "/abs", "../archive", "dir/file", "a\\b", "x\0y", "x\ny",
                     "{missing}", "{}", "{{os}}", "bad{", "bad}", "{arch}}"] {
            let local = LocalDirectorySource(directory: directory, descriptor: name)
            let github = GitHubReleaseSource(repository: "owner/repo", archive: name)
            #expect(throws: UpdateFailure.self) { try local.descriptorURL(product: "App") }
            #expect(throws: UpdateFailure.self) { try github.archiveURL(for: release, product: "App") }
        }
        for name in ["{version}.json", "{build}.json"] {
            let source = GitHubReleaseSource(repository: "owner/repo", descriptor: name)
            #expect(throws: UpdateFailure.self) { try source.descriptorURL(product: "App") }
        }
        for tag in ["../v1", "v{unknown}", "release {build}", ".hidden", "v1.lock", "a..b", "v1~"] {
            let source = GitHubReleaseSource(repository: "owner/repo", tag: tag)
            #expect(throws: UpdateFailure.self) { try source.archiveURL(for: release, product: "App") }
        }
        let local = LocalDirectorySource(directory: directory, descriptor: "{product}.json")
        #expect(throws: UpdateFailure.self) { try local.descriptorURL(product: "../Outside") }
    }

    @Test func existingCustomSourcesNeedNoChanges() throws {
        struct ExistingSource: UpdateSource {
            func descriptorURL() throws -> URL { URL(string: "https://example.org/update.json")! }
            func archiveURL(for release: AppRelease, product: String) throws -> URL {
                URL(string: "https://example.org/update.zip")!
            }
        }
        let source: any UpdateSource = ExistingSource()
        #expect(try source.descriptorURL(product: "App") == source.descriptorURL())
    }
}
