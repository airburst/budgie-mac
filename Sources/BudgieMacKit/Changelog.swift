import Foundation

/// S-058: CHANGELOG.md read into releases, for the What's New window.
/// Each `## <version>` starts a release; each `- ` line is one change, and
/// indented lines after it continue it.
public struct Changelog: Equatable, Sendable {
    public struct Release: Equatable, Sendable, Identifiable {
        public var version: String
        public var changes: [String]
        public var id: String { version }

        public init(version: String, changes: [String]) {
            self.version = version
            self.changes = changes
        }
    }

    public var releases: [Release]

    public init(_ text: String) {
        var releases: [Release] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                releases.append(Release(version: String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces), changes: []))
            } else if releases.isEmpty || trimmed.isEmpty {
                continue
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                releases[releases.count - 1].changes.append(String(trimmed.dropFirst(2)))
            } else if !releases[releases.count - 1].changes.isEmpty, line.first?.isWhitespace == true {
                let last = releases[releases.count - 1].changes.count - 1
                releases[releases.count - 1].changes[last] += " " + trimmed
            } else {
                releases[releases.count - 1].changes.append(trimmed)
            }
        }
        self.releases = releases
    }
}
