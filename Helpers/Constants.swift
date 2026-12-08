import Foundation

enum Constants {
    static let defaultWidthPresets: [WidthPreset] = [
        WidthPreset(width: 960, isBuiltIn: true, isEnabled: true),
        WidthPreset(width: 1280, isBuiltIn: true, isEnabled: true),
        WidthPreset(width: 1440, isBuiltIn: true, isEnabled: true),
        WidthPreset(width: 1920, isBuiltIn: true, isEnabled: false),
    ]

    static let defaultAspectRatios: [AspectRatio] = [
        AspectRatio(widthComponent: 16, heightComponent: 9, isBuiltIn: true, isEnabled: true),
        AspectRatio(widthComponent: 4, heightComponent: 3, isBuiltIn: true, isEnabled: true),
        AspectRatio(widthComponent: 3, heightComponent: 2, isBuiltIn: true, isEnabled: false),
        AspectRatio(widthComponent: 1, heightComponent: 1, isBuiltIn: true, isEnabled: true),
    ]

    static let defaultScreenshotURL: URL = {
#if APPSTORE
        // Sandboxed: fall back to the app container until the user picks a
        // folder via NSOpenPanel (which grants user-selected.read-write access).
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("SimplShot/Screenshots")
#else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/SimplShot Screenshots")
#endif
    }()

    /// The URL shown in the NSOpenPanel when prompting the user to choose a
    /// save folder for the first time (App Store build only).
    static let suggestedScreenshotURL: URL = {
        let base = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        return base.appendingPathComponent("SimplShot Screenshots")
    }()

    enum UserDefaultsKeys {
        static let widthPresets = "widthPresets"
        static let aspectRatios = "aspectRatios"
        static let screenshotFormat = "screenshotFormat"
        static let screenshotSaveURL = "screenshotSaveURL"
        static let selectedWidthID = "selectedWidthID"
        static let selectedRatioID = "selectedRatioID"
        static let selectedAppBundleID = "selectedAppBundleID"
        static let screenshotTemplate = "screenshotTemplate"
        static let openEditorAfterCapture = "openEditorAfterCapture"
        static let editorWindowSize = "editorWindowSize"
        static let editorUseTemplateBackground = "editorUseTemplateBackground"
        static let editorShowProSidebar = "editorShowProSidebar"
        /// Stored default mode when opening images: "annotate" | "edit" | "view" | "lastUsed".
        static let defaultEditorModeOnOpen = "defaultEditorModeOnOpen"
        static let editorCopyBehavior = "editorCopyBehavior"
        /// Records the user's most recently active mode for the "Last Used" setting.
        static let lastUsedEditorMode = "lastUsedEditorMode"
        static let hasShownPermissionOnboarding = "hasShownPermissionOnboarding"
        /// Language override: an `AppLanguage.rawValue`, or absent for "System".
        /// The actual switch is done by writing `AppleLanguages` (see `AppLanguage.apply`).
        static let appLanguage = "appLanguage"
        static let screenshotSaveBookmark = "screenshotSaveBookmark"
        static let customBackgroundImages = "customBackgroundImages"
        static let customColors = "customColors"
        /// User-built gradients from the gradient editor.
        static let customGradients = "customGradients"
        static let annotationSaveCount = "annotationSaveCount"
        static let editorTemplates = "editorTemplates"
        static let selectedEditorTemplateID = "selectedEditorTemplateID"
        static let defaultCaptureTemplateID = "defaultCaptureTemplateID"
        static let editorSidebarCollapsedSections = "editorSidebarCollapsedSections"
        static let editorSidebarBackgroundType = "editorSidebarBackgroundType"
        /// The emoji the sticker tool currently stamps.
        static let stickerEmoji = "stickerEmoji"
        /// Recently picked sticker emoji, most recent first, newline-separated —
        /// a separator no emoji contains, so multi-scalar sequences (flags,
        /// ZWJ, variation selectors) survive the round trip intact.
        static let stickerRecentEmoji = "stickerRecentEmoji"
        static let screenRecordingWasEverGranted = "screenRecordingWasEverGranted"
        static let screenRecordingLastGrantDate = "screenRecordingLastGrantDate"
        static let screenRecordingHasRequested = "screenRecordingHasRequested"
        static let displayPixelDimensions = "displayPixelDimensions"
        /// Hides the status-bar item. The menu stays reachable by re-opening the
        /// app (Spotlight/Finder) — see `AppDelegate.applicationShouldHandleReopen`.
        static let hideMenuBarIcon = "hideMenuBarIcon"
        /// Whether the one-time "how to get back to the menu" explainer was shown.
        static let hasShownHideMenuBarIconNotice = "hasShownHideMenuBarIconNotice"
    }
}
