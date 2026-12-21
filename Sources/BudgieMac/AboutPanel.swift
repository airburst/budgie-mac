import AppKit
import BudgieMacKit
import SwiftUI

/// S-058: BudgieMac > About shows the version, the build number, and a link to
/// what's new. The link and Help > What's New open the What's New window, so
/// nobody needs an app that opens Markdown.
@MainActor
enum AboutPanel {
    static var changelog: URL? { Bundle.main.url(forResource: "CHANGELOG", withExtension: "md") }
    /// Where the link goes if the window can't take it: the release notes online.
    static let releasesURL = URL(string: "https://github.com/airburst/budgie-mac/releases")!
    /// Opens a SwiftUI window, for code outside a view (set by ContentView).
    static var openWindowAction: OpenWindowAction?

    static func show() {
        let credits = NSMutableAttributedString(string: "A native Mac version of Budgie. Your data stays on this Mac.\n\n",
                                                attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                                                             .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(string: "What's New", attributes: [
            .link: releasesURL, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
        ]))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        credits.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
        creditsView()?.delegate = LinkHandler.shared
    }

    /// The About panel's credits text, which holds the What's New link.
    static func creditsView() -> NSTextView? {
        func find(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.string.contains("What's New") { return text }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        for window in NSApp.windows where window.isVisible {
            if let view = window.contentView, let found = find(view) { return found }
        }
        return nil
    }

    static func openWhatsNew() {
        if let openWindowAction { openWindowAction(id: WhatsNewView.windowID) } else { NSWorkspace.shared.open(releasesURL) }
    }

    /// Opens the What's New window in place of the link's web page.
    private final class LinkHandler: NSObject, NSTextViewDelegate {
        static let shared = LinkHandler()

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            MainActor.assumeIsolated { AboutPanel.openWhatsNew() }
            return true
        }
    }
}

/// S-058: the changelog as a small window, newest release first.
struct WhatsNewView: View {
    static let windowID = "whats-new"
    private let releases = AboutPanel.changelog
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        .map { Changelog($0).releases } ?? []

    var body: some View {
        Group {
            if releases.isEmpty {
                ContentUnavailableView("No Release Notes", systemImage: "doc.text",
                                       description: Text("This copy of BudgieMac has no release notes."))
            } else {
                Form {
                    ForEach(releases) { release in
                        Section(release.version) {
                            ForEach(Array(release.changes.enumerated()), id: \.offset) { _, change in
                                Text((try? AttributedString(markdown: change)) ?? AttributedString(change))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .frame(minWidth: 420, idealWidth: 520, minHeight: 320, idealHeight: 600)
        .noInitialFocus()
    }
}
