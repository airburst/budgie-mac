import Testing
@testable import BudgieMacKit

/// S-058: the What's New window reads CHANGELOG.md.
@Suite("Changelog")
struct ChangelogTests {
    @Test("Reads releases and their changes, newest first")
    func parse() {
        let log = Changelog("""
        # BudgieMac changelog

        ## 1.4.1

        - The window opens on the start page
        - A long change
          that wraps onto a second line

        ## 1.4.0

        - Payees remember their category (S-081)
        """)
        #expect(log.releases == [
            .init(version: "1.4.1", changes: ["The window opens on the start page", "A long change that wraps onto a second line"]),
            .init(version: "1.4.0", changes: ["Payees remember their category (S-081)"]),
        ])
    }

    @Test("Ignores text before the first release")
    func preamble() {
        #expect(Changelog("# Title\n\nSome intro.\n").releases.isEmpty)
    }
}
