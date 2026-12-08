import Foundation
import ServiceManagement
#if APPSTORE
import AppKit
#endif

extension Notification.Name {
    /// Posted when `AppSettings.hideMenuBarIcon` changes. `AppDelegate` observes
    /// it to show/hide the status item without the settings pane having to reach
    /// into the app delegate.
    static let menuBarIconVisibilityChanged = Notification.Name("SimplShotMenuBarIconVisibilityChanged")
}

/// What the editor's Copy button (and its shortcut) does with a single image.
enum EditorCopyBehavior: String, CaseIterable, Identifiable {
    /// Save any edits, copy, and close the editor.
    case closeEditor
    /// Copy only: nothing is written to disk and the editor stays open.
    case keepOpen

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .closeEditor: return String(localized: "Copy / Save & Copy")
        case .keepOpen:    return String(localized: "Copy & Keep Open")
        }
    }
}

enum ScreenshotFormat: String, Codable, CaseIterable {
    case png
    case jpeg
    case heic
    #if !APPSTORE
    case webp
    #endif

    var fileExtension: String {
        switch self {
        case .png:  return "png"
        case .jpeg: return "jpeg"
        case .heic: return "heic"
        #if !APPSTORE
        case .webp: return "webp"
        #endif
        }
    }
    /// Uses rawValue.uppercased() for all cases except WebP which needs mixed case.
    var displayName: String {
        rawValue == "webp" ? "WebP" : rawValue.uppercased()
    }
    /// Type flag for the `screencapture` CLI. WebP is not supported by
    /// screencapture — area captures use PNG and convert afterwards.
    var screencaptureType: String {
        switch self {
        case .png:  return "png"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        #if !APPSTORE
        case .webp: return "png"
        #endif
        }
    }
}

/// In-app UI language override.
///
/// macOS already supports a per-app language in System Settings › General ›
/// Language & Region › Applications, but it is buried, so we expose the same
/// mechanism here: writing `AppleLanguages` into our own defaults domain makes
/// the bundle resolve `.lproj` / string-catalog lookups in that language.
///
/// The change only takes effect on the next launch, because the bundle picks its
/// localization once at startup — callers should offer a relaunch.
enum AppLanguage: String, CaseIterable, Identifiable {
    /// Follow the macOS system language (no override).
    case system
    // Ordered alphabetically by English language name.
    case english = "en"
    case french = "fr"
    case german = "de"
    case japanese = "ja"
    case russian = "ru"
    case chineseSimplified = "zh-Hans"

    var id: String { rawValue }

    /// Each language is shown in its OWN script and never translated, so a user
    /// who lands in the wrong language by mistake can still find their way back —
    /// only `.system` follows the current UI language, since it names a behaviour
    /// rather than a language. This matches System Settings › Language & Region.
    var displayName: String {
        switch self {
        case .system:            return String(localized: "System")
        case .english:           return "English"
        case .french:            return "Français"
        case .german:            return "Deutsch"
        case .japanese:          return "日本語"
        case .russian:           return "Русский"
        case .chineseSimplified: return "简体中文"
        }
    }

    /// The value currently stored in our defaults domain.
    static var current: AppLanguage {
        guard let raw = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.appLanguage),
              let lang = AppLanguage(rawValue: raw) else { return .system }
        return lang
    }

    /// Persist the choice and set/clear the `AppleLanguages` override.
    func apply() {
        let defaults = UserDefaults.standard
        defaults.set(rawValue, forKey: Constants.UserDefaultsKeys.appLanguage)
        if self == .system {
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set([rawValue], forKey: "AppleLanguages")
        }
    }
}

@Observable
class AppSettings {
#if !APPSTORE
    var widthPresets: [WidthPreset] {
        didSet { savePresets() }
    }
    var aspectRatios: [AspectRatio] {
        didSet { saveRatios() }
    }
    var selectedWidthID: UUID? {
        didSet {
            if let id = selectedWidthID {
                UserDefaults.standard.set(id.uuidString, forKey: Constants.UserDefaultsKeys.selectedWidthID)
            }
        }
    }
    var selectedRatioID: UUID? {
        didSet {
            if let id = selectedRatioID {
                UserDefaults.standard.set(id.uuidString, forKey: Constants.UserDefaultsKeys.selectedRatioID)
            }
        }
    }
    var selectedWidthPreset: WidthPreset? {
        widthPresets.first { $0.id == selectedWidthID }
    }
    var selectedAspectRatio: AspectRatio? {
        aspectRatios.first { $0.id == selectedRatioID }
    }
    var enabledWidthPresets: [WidthPreset] {
        widthPresets.filter(\.isEnabled)
    }
    var enabledAspectRatios: [AspectRatio] {
        aspectRatios.filter(\.isEnabled)
    }
#endif

    var screenshotFormat: ScreenshotFormat {
        didSet { UserDefaults.standard.set(screenshotFormat.rawValue, forKey: Constants.UserDefaultsKeys.screenshotFormat) }
    }
    var screenshotSaveURL: URL {
        didSet {
            UserDefaults.standard.set(screenshotSaveURL.path, forKey: Constants.UserDefaultsKeys.screenshotSaveURL)
#if APPSTORE
            Self.storeBookmark(for: screenshotSaveURL)
#endif
        }
    }
    var screenshotTemplate: ScreenshotTemplate {
        didSet { saveTemplate() }
    }

    var editorTemplates: [EditorTemplatePreset] {
        didSet { saveEditorTemplates() }
    }

    var selectedEditorTemplateID: UUID? {
        didSet {
            UserDefaults.standard.set(selectedEditorTemplateID?.uuidString, forKey: Constants.UserDefaultsKeys.selectedEditorTemplateID)
        }
    }

    var defaultCaptureTemplateID: UUID? {
        didSet {
            UserDefaults.standard.set(defaultCaptureTemplateID?.uuidString, forKey: Constants.UserDefaultsKeys.defaultCaptureTemplateID)
        }
    }

    var openEditorAfterCapture: Bool {
        didSet { UserDefaults.standard.set(openEditorAfterCapture, forKey: Constants.UserDefaultsKeys.openEditorAfterCapture) }
    }

    /// Hides the status-bar icon. The app keeps running: re-opening it (Spotlight,
    /// Finder, Dock) pops the menu and leaves the icon hidden — see
    /// `AppDelegate.applicationShouldHandleReopen`.
    var hideMenuBarIcon: Bool {
        didSet {
            UserDefaults.standard.set(hideMenuBarIcon, forKey: Constants.UserDefaultsKeys.hideMenuBarIcon)
            NotificationCenter.default.post(name: .menuBarIconVisibilityChanged, object: nil)
        }
    }

    var editorCopyBehavior: EditorCopyBehavior {
        didSet { UserDefaults.standard.set(editorCopyBehavior.rawValue, forKey: Constants.UserDefaultsKeys.editorCopyBehavior) }
    }

    var editorUseTemplateBackground: Bool {
        didSet { UserDefaults.standard.set(editorUseTemplateBackground, forKey: Constants.UserDefaultsKeys.editorUseTemplateBackground) }
    }

    var editorShowProSidebar: Bool {
        didSet { UserDefaults.standard.set(editorShowProSidebar, forKey: Constants.UserDefaultsKeys.editorShowProSidebar) }
    }

    /// Which mode should the editor start in when images are opened (e.g. from Finder).
    var defaultEditorModeOnOpen: DefaultEditorModeSetting {
        didSet { UserDefaults.standard.set(defaultEditorModeOnOpen.rawValue, forKey: Constants.UserDefaultsKeys.defaultEditorModeOnOpen) }
    }

    /// The most recently active editor mode, recorded when the editor closes.
    /// Backs the "Last Used" option in `defaultEditorModeOnOpen`.
    var lastUsedEditorMode: EditorMode {
        didSet { UserDefaults.standard.set(lastUsedEditorMode.rawValue, forKey: Constants.UserDefaultsKeys.lastUsedEditorMode) }
    }

    /// Paths to user-added custom background images, stored in Application Support.
    var customBackgroundImages: [String] {
        didSet { saveCustomBackgroundImages() }
    }

    /// User-picked custom solid colors for the Color Backgrounds category.
    var customColors: [CodableColor] {
        didSet { saveCustomColors() }
    }

    /// User-built gradients from the gradient editor, shown after the built-in
    /// ones in the Gradients category.
    var customGradients: [CustomGradient] {
        didSet { saveCustomGradients() }
    }

    var selectedEditorTemplate: EditorTemplatePreset? {
        editorTemplates.first { $0.id == selectedEditorTemplateID }
    }

    var defaultCaptureTemplatePreset: EditorTemplatePreset? {
        editorTemplates.first { $0.id == defaultCaptureTemplateID }
    }

    var defaultCaptureTemplate: ScreenshotTemplate {
        let fallback = screenshotTemplate
        guard let preset = defaultCaptureTemplatePreset else { return fallback }
        return ScreenshotTemplate(
            isEnabled: fallback.isEnabled && preset.wallpaperSource != nil,
            wallpaperSource: preset.wallpaperSource ?? fallback.wallpaperSource,
            padding: preset.padding,
            cornerRadius: preset.cornerRadius,
            watermarkSettings: preset.watermarkSettings
        )
    }

    var startAtLogin: Bool {
        didSet {
            do {
                if startAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                print("Failed to update login item: \(error)")
                // Revert to actual state on failure
                startAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    init() {
        // Enable launch at login by default on first run.
        // SMAppService.status == .notRegistered means the app has never registered;
        // .enabled/.requiresApproval/.notFound all indicate a prior decision was made.
        let service = SMAppService.mainApp
        if service.status == .notRegistered {
            try? service.register()
        }
        self.startAtLogin = service.status == .enabled

        // Load editor-after-capture preference (defaults to true)
        if UserDefaults.standard.object(forKey: Constants.UserDefaultsKeys.openEditorAfterCapture) != nil {
            self.openEditorAfterCapture = UserDefaults.standard.bool(forKey: Constants.UserDefaultsKeys.openEditorAfterCapture)
        } else {
            self.openEditorAfterCapture = true
        }

        // Menu-bar icon visibility (defaults to visible)
        self.hideMenuBarIcon = UserDefaults.standard.bool(forKey: Constants.UserDefaultsKeys.hideMenuBarIcon)

        self.editorCopyBehavior = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.editorCopyBehavior)
            .flatMap(EditorCopyBehavior.init(rawValue:)) ?? .closeEditor

        // Load template background preference (defaults to false)
        self.editorUseTemplateBackground = UserDefaults.standard.bool(forKey: Constants.UserDefaultsKeys.editorUseTemplateBackground)

        // Load pro sidebar preference (defaults to false)
        self.editorShowProSidebar = UserDefaults.standard.bool(forKey: Constants.UserDefaultsKeys.editorShowProSidebar)

        // Default mode when opening images (e.g. from Finder). Defaults to "Last Used"
        // so the editor sticks with the user's prior choice. For a brand-new user,
        // `lastUsedEditorMode` defaults to `.annotate` below, so the very first open
        // resolves to Annotate naturally.
        if let raw = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.defaultEditorModeOnOpen),
           let setting = DefaultEditorModeSetting(rawValue: raw) {
            self.defaultEditorModeOnOpen = setting
        } else {
            self.defaultEditorModeOnOpen = .lastUsed
        }

        // Last used mode — defaults to Annotate (the historical behavior, and the
        // mode a brand-new user lands in on first launch via the "Last Used" default).
        if let raw = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.lastUsedEditorMode),
           let mode = EditorMode(rawValue: raw) {
            self.lastUsedEditorMode = mode
        } else {
            self.lastUsedEditorMode = .annotate
        }

        // Load custom background images
        self.customBackgroundImages = UserDefaults.standard.stringArray(forKey: Constants.UserDefaultsKeys.customBackgroundImages) ?? []

        // Load custom colors
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.customColors),
           let colors = try? JSONDecoder().decode([CodableColor].self, from: data) {
            self.customColors = colors
        } else {
            self.customColors = []
        }

        // Load custom gradients
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.customGradients),
           let gradients = try? JSONDecoder().decode([CustomGradient].self, from: data) {
            self.customGradients = gradients
        } else {
            self.customGradients = []
        }
        self.editorTemplates = []
        self.selectedEditorTemplateID = nil
        self.defaultCaptureTemplateID = nil

#if !APPSTORE
        // Load width presets
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.widthPresets),
           let presets = try? JSONDecoder().decode([WidthPreset].self, from: data) {
            self.widthPresets = presets
        } else {
            self.widthPresets = Constants.defaultWidthPresets
        }

        // Load aspect ratios
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.aspectRatios),
           let ratios = try? JSONDecoder().decode([AspectRatio].self, from: data) {
            self.aspectRatios = ratios
        } else {
            self.aspectRatios = Constants.defaultAspectRatios
        }
#endif

        // Load screenshot format
        if let raw = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.screenshotFormat),
           let format = ScreenshotFormat(rawValue: raw) {
            self.screenshotFormat = format
        } else {
            self.screenshotFormat = .png
        }

        // Load save URL
#if APPSTORE
        if let url = Self.resolveBookmark() {
            self.screenshotSaveURL = url
        } else if let path = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.screenshotSaveURL) {
            self.screenshotSaveURL = URL(fileURLWithPath: path)
        } else {
            self.screenshotSaveURL = Constants.defaultScreenshotURL
        }
#else
        if let path = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.screenshotSaveURL) {
            self.screenshotSaveURL = URL(fileURLWithPath: path)
        } else {
            self.screenshotSaveURL = Constants.defaultScreenshotURL
        }
#endif

        // Load screenshot template
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.screenshotTemplate),
           let template = try? JSONDecoder().decode(ScreenshotTemplate.self, from: data) {
            self.screenshotTemplate = template
        } else {
            self.screenshotTemplate = .default
        }

#if !APPSTORE
        // Load persisted selections
        if let str = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.selectedWidthID) {
            self.selectedWidthID = UUID(uuidString: str)
        }
        if let str = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.selectedRatioID) {
            self.selectedRatioID = UUID(uuidString: str)
        }

        // Default selections to first items if nothing persisted
        if selectedWidthID == nil || selectedWidthPreset == nil {
            selectedWidthID = widthPresets.first?.id
        }
        if selectedRatioID == nil || selectedAspectRatio == nil {
            selectedRatioID = aspectRatios.first?.id
        }
#endif

        let currentRatioID: UUID?
#if !APPSTORE
        currentRatioID = selectedRatioID
#else
        currentRatioID = nil
#endif

        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.editorTemplates),
           let templates = try? JSONDecoder().decode([EditorTemplatePreset].self, from: data),
           !templates.isEmpty {
            self.editorTemplates = templates
        } else {
            self.editorTemplates = [.default(from: self.screenshotTemplate, aspectRatioID: currentRatioID)]
        }

        if let str = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.selectedEditorTemplateID) {
            self.selectedEditorTemplateID = UUID(uuidString: str)
        }
        if selectedEditorTemplateID == nil || selectedEditorTemplate == nil {
            selectedEditorTemplateID = editorTemplates.first?.id
        }
        if let str = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.defaultCaptureTemplateID) {
            self.defaultCaptureTemplateID = UUID(uuidString: str)
        }
        if defaultCaptureTemplateID == nil || defaultCaptureTemplatePreset == nil {
            defaultCaptureTemplateID = selectedEditorTemplateID ?? editorTemplates.first?.id
        }
    }

#if !APPSTORE
    private func savePresets() {
        if let data = try? JSONEncoder().encode(widthPresets) {
            UserDefaults.standard.set(data, forKey: Constants.UserDefaultsKeys.widthPresets)
        }
    }

    private func saveRatios() {
        if let data = try? JSONEncoder().encode(aspectRatios) {
            UserDefaults.standard.set(data, forKey: Constants.UserDefaultsKeys.aspectRatios)
        }
    }
#endif

    private func saveTemplate() {
        if let data = try? JSONEncoder().encode(screenshotTemplate) {
            UserDefaults.standard.set(data, forKey: Constants.UserDefaultsKeys.screenshotTemplate)
        }
    }

    private func saveEditorTemplates() {
        if let data = try? JSONEncoder().encode(editorTemplates) {
            UserDefaults.standard.set(data, forKey: Constants.UserDefaultsKeys.editorTemplates)
        }
    }

    private func saveCustomBackgroundImages() {
        UserDefaults.standard.set(customBackgroundImages, forKey: Constants.UserDefaultsKeys.customBackgroundImages)
    }

    private func saveCustomColors() {
        if let data = try? JSONEncoder().encode(customColors) {
            UserDefaults.standard.set(data, forKey: Constants.UserDefaultsKeys.customColors)
        }
    }

    private func saveCustomGradients() {
        if let data = try? JSONEncoder().encode(customGradients) {
            UserDefaults.standard.set(data, forKey: Constants.UserDefaultsKeys.customGradients)
        }
    }

    func addCustomGradient(_ gradient: CustomGradient) {
        customGradients.append(gradient)
    }

    /// Replaces a gradient in place, keeping its position in the grid.
    func updateCustomGradient(_ gradient: CustomGradient) {
        guard let index = customGradients.firstIndex(where: { $0.id == gradient.id }) else { return }
        customGradients[index] = gradient
    }

    func removeCustomGradient(id: UUID) {
        customGradients.removeAll { $0.id == id }
    }

    func addCustomColor(_ color: CodableColor) {
        guard !customColors.contains(color) else { return }
        customColors.append(color)
    }

    func removeCustomColor(_ color: CodableColor) {
        customColors.removeAll { $0 == color }
    }

    func removeEditorTemplate(id: UUID) {
        guard editorTemplates.count > 1,
              let removedIndex = editorTemplates.firstIndex(where: { $0.id == id })
        else { return }

        let replacementIndex = removedIndex == 0 ? 1 : removedIndex - 1
        let replacementID = editorTemplates[replacementIndex].id
        editorTemplates.remove(at: removedIndex)

        if selectedEditorTemplateID == id {
            selectedEditorTemplateID = replacementID
        }
        if defaultCaptureTemplateID == id {
            defaultCaptureTemplateID = selectedEditorTemplateID ?? editorTemplates.first?.id
        }
    }

    /// Copies the image at `sourceURL` into the app's Application Support directory and
    /// adds the new path to `customBackgroundImages`. Returns the stored path.
    @discardableResult
    func addCustomBackgroundImage(from sourceURL: URL) -> String? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let bgDir = appSupport.appendingPathComponent("SimplShot/CustomBackgrounds")
        try? fm.createDirectory(at: bgDir, withIntermediateDirectories: true)

        let fileName = UUID().uuidString + "." + sourceURL.pathExtension
        let destURL = bgDir.appendingPathComponent(fileName)
        do {
            try fm.copyItem(at: sourceURL, to: destURL)
            let path = destURL.path
            customBackgroundImages.append(path)
            return path
        } catch {
            print("Failed to copy custom background image: \(error)")
            return nil
        }
    }

    /// Removes a custom background image from the list and deletes the file.
    func removeCustomBackgroundImage(at path: String) {
        customBackgroundImages.removeAll { $0 == path }
        try? FileManager.default.removeItem(atPath: path)
    }

#if APPSTORE
    /// True when the user has not yet picked a save folder via NSOpenPanel.
    var needsSaveFolderSelection: Bool {
        UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.screenshotSaveBookmark) == nil
    }

    /// Persist a security-scoped bookmark so the sandbox remembers access.
    static func storeBookmark(for url: URL) {
        do {
            let data = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(data, forKey: Constants.UserDefaultsKeys.screenshotSaveBookmark)
        } catch {
            print("Failed to store bookmark: \(error)")
        }
    }

    /// Resolve a previously stored security-scoped bookmark.
    static func resolveBookmark() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: Constants.UserDefaultsKeys.screenshotSaveBookmark) else {
            return nil
        }
        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                // Re-store the refreshed bookmark
                storeBookmark(for: url)
            }
            _ = url.startAccessingSecurityScopedResource()
            return url
        } catch {
            print("Failed to resolve bookmark: \(error)")
            return nil
        }
    }

    /// Show an NSOpenPanel for the user to pick a save folder. Returns the chosen URL, or nil if cancelled.
    @MainActor
    static func promptForSaveFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose where SimplShot should save screenshots.")
        panel.directoryURL = Constants.suggestedScreenshotURL.deletingLastPathComponent()
        panel.nameFieldStringValue = Constants.suggestedScreenshotURL.lastPathComponent

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }
        return url
    }
#endif
}
