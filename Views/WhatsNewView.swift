import SwiftUI

struct WhatsNewEntry {
    let version: String
    /// Localized bullets. `LocalizedStringResource` (not `String`) so Xcode
    /// extracts each one into the string catalog and resolves it at display time.
    let items: [LocalizedStringResource]
}

/// Hardcoded changelog — add a new entry at the top before each release and
/// delete the oldest so the list stays at `maxWhatsNewEntries`.
///
/// The dialog only shows entries newer than the user's last-seen version
/// (`relevantEntries`), so this list is the backlog for users who skipped
/// releases. It is capped because every bullet has to be translated into
/// every supported language; someone more than `maxWhatsNewEntries` releases
/// behind simply sees the most recent ones.
let maxWhatsNewEntries = 4

let whatsNewEntries: [WhatsNewEntry] = [
    WhatsNewEntry(version: "1.8.3", items: [
        "New: Better shadows — the shadow under a screenshot is now a soft two-layer shadow that adapts to the background, and the Shadow slider goes further, so it still shows on dark backgrounds.",
        "Fixed: applying a template to several open images no longer freezes the editor while they render.",
        "Fixed: choosing None for the template in one window no longer clears the Templates menu in your other windows.",
        "Fixed: if the image behind a template’s background is missing, SimplShot now shows a gray background and tells you, instead of failing to apply the template.",
        "Fixed: applying a template to a PDF page shifted its annotations.",
    ]),
    WhatsNewEntry(version: "1.8.2", items: [
        "New: Magnifier — draw a circle over any part of a screenshot to enlarge it under a glass lens. Click the tool again to set the zoom (2× by default), then move or resize the lens like any other shape.",
    ]),
    WhatsNewEntry(version: "1.8.1", items: [
        "New: Rotate text — drag the handle above a text bubble to turn it to any angle, or hold Shift to snap to 15° steps. Rotated text stays rotated when you rotate or flip the image.",
        "New: Scale text from its corners — drag a corner handle to resize the text and its bubble together, or an edge handle to change how wide the text wraps.",
        "New: Text without a background — text now has its own Text Color and Background Color. Choose No Fill for plain lettering, and SimplShot suggests the text colour that reads best against the background you choose.",
        "New: Choose a font for your text — Sans-serif, Serif, Handwritten, or any font installed on your Mac.",
        "Fixed: the text cursor sometimes didn’t appear after placing a text bubble. It now shows up every time, and Esc or ⌘Return finishes editing. Thanks to Matt Ormianek (@MattOrmianek on GitHub) for the report.",
        "Settings › Shortcuts now explains that a shortcut needs ⌘, ⌥ or ⌃ — the recorder ignores a bare key or Shift plus a key.",
    ]),
    WhatsNewEntry(version: "1.7.8", items: [
        "Fixed: copying or saving with the crop tool still open ignored the crop. Save & Copy, Save, Save As and Print now apply it first, and the button reads Save & Copy while you crop. Thanks to Matt Ormianek (@MattOrmianek on GitHub) for the report.",
        "New: Highlight — sweep the tool across text to mark it like a real highlighter pen. It snaps to whole words and lines on PDFs and screenshots alike, the text underneath stays crisp, and darker colours turn the text white so it stays readable.",
        "Solid Colors has a new palette of 18 shades, arranged in ramps from dark to light. Templates that used a retired colour switch to the closest new one.",
    ]),
]

struct WhatsNewView: View {
    let entries: [WhatsNewEntry]
    var onDismiss: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            // Header
            VStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                Text("What's New in SimplShot")
                    .font(.title2)
                    .fontWeight(.semibold)
            }
            .padding(.top, 24)
            .padding(.bottom, 16)

            // Changelog
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(entries, id: \.version) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Version \(entry.version)")
                                .font(.headline)
                            ForEach(Array(entry.items.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 8) {
                                    Text("•")
                                        .foregroundStyle(.secondary)
                                    Text(item)
                                }
                                .font(.body)
                            }
                        }
                    }
                }
                .padding(.horizontal, 24)
            }
            .frame(maxHeight: 260)

            // Dismiss button
            Button("Continue") {
                onDismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 16)
            .padding(.bottom, 24)
        }
        .frame(width: 380)
    }
}

// MARK: - Version check logic

struct WhatsNewService {
    private static let lastSeenVersionKey = "WhatsNewLastSeenVersion"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    static var shouldShow: Bool {
        let lastSeen = UserDefaults.standard.string(forKey: lastSeenVersionKey)
        // Don't show on fresh install (no previous version recorded)
        guard let lastSeen, !lastSeen.isEmpty else {
            markAsSeen()
            return false
        }
        return lastSeen != currentVersion && !whatsNewEntries.isEmpty
    }

    static func markAsSeen() {
        UserDefaults.standard.set(currentVersion, forKey: lastSeenVersionKey)
    }

    /// Returns entries newer than the last seen version (or all if parsing fails),
    /// capped at `maxWhatsNewEntries` so a user returning after many releases sees
    /// the most recent ones rather than an unbounded wall of text.
    static func relevantEntries(since lastSeen: String? = nil) -> [WhatsNewEntry] {
        let previous = lastSeen ?? UserDefaults.standard.string(forKey: lastSeenVersionKey) ?? "0"
        return Array(
            whatsNewEntries
                .filter { compareVersions($0.version, isNewerThan: previous) }
                .prefix(maxWhatsNewEntries)
        )
    }

    private static func compareVersions(_ a: String, isNewerThan b: String) -> Bool {
        let aParts = a.split(separator: ".").compactMap { Int($0) }
        let bParts = b.split(separator: ".").compactMap { Int($0) }
        let count = max(aParts.count, bParts.count)
        for i in 0..<count {
            let av = i < aParts.count ? aParts[i] : 0
            let bv = i < bParts.count ? bParts[i] : 0
            if av > bv { return true }
            if av < bv { return false }
        }
        return false
    }
}
