import Foundation

/// Expand once so values supplied by the host are never interpreted as templates.
struct UpdateNaming: Sendable {
    let descriptor: String
    let archive: String

    func descriptorName(product: String) throws -> String {
        try Self.render(descriptor, product: product, release: nil)
    }

    func archiveName(for release: AppRelease, product: String) throws -> String {
        try Self.render(archive, product: product, release: release)
    }

    static func tag(_ template: String, for release: AppRelease, product: String) throws -> String {
        let tag = try render(template, product: product, release: release)
        // A single Git ref component, without a refs/tags/ prefix.
        guard !tag.hasPrefix("."), !tag.hasSuffix("."), !tag.hasSuffix(".lock"),
              !tag.contains(".."), !tag.contains("@{"),
              !tag.contains(where: { " ~^:?*[".contains($0) }) else {
            throw UpdateFailure("Invalid GitHub release tag: \(tag)")
        }
        return tag
    }

    private static func render(_ template: String, product: String, release: AppRelease?) throws -> String {
        var values = ["{os}": release?.os ?? AppRelease.platform,
                      "{arch}": release?.arch ?? AppRelease.architecture]
        if !product.isEmpty { values["{product}"] = product }
        if let release {
            values["{version}"] = release.version
            values["{build}"] = release.build
        }

        var remaining = template[...]
        var result = ""
        while let brace = remaining.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            guard remaining[brace] == "{", let end = remaining[brace...].firstIndex(of: "}") else {
                throw UpdateFailure("Unmatched brace in update template: \(template)")
            }
            result += remaining[..<brace]
            let token = remaining[brace...end]
            guard let value = values[String(token)] else {
                throw UpdateFailure("Unknown or unavailable update placeholder: \(token)")
            }
            result += value
            remaining = remaining[remaining.index(after: end)...]
        }
        result += remaining
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              result != ".", result != "..", !result.contains("/"), !result.contains("\\"),
              result.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw UpdateFailure("An update name must be a single nonempty path component.")
        }
        return result
    }
}
