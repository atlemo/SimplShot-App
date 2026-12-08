import SwiftUI
import StoreKit
import UniformTypeIdentifiers
import AppKit
import CoreImage
import ImageIO
import PDFKit
import KeyboardShortcuts
#if !APPSTORE
import WebP
#endif

/// Root view for the screenshot editor window.
struct EditorView: View {
    /// All image URLs loaded into this editor session.
    let imageURLs: [URL]

    /// Template for applying a background. Falls back to `.default` so the
    /// editor can always add/change a gradient even when no template was passed.
    let template: ScreenshotTemplate

    /// Optional app settings for reading/writing persisted editor preferences.
    var appSettings: AppSettings?

    /// When true, start with "Original" aspect ratio regardless of app defaults.
    var preferOriginalAspectRatio: Bool = false

    /// Callback when the editor is done (save or discard) — closes the window.
    var onDismiss: () -> Void = {}
    var onModeChange: (EditorMode) -> Void = { _ in }
    var onEditModeAvailabilityChange: (Bool) -> Void = { _ in }

    // Multi-image session state
    @State private var sessions: [ImageSession] = []
    @State private var activeSessionID: UUID?
    /// Set to true while restoreSessionState is mutating @State, so the
    /// onChange observers don't treat session-switches as user edits
    /// (which would re-shift annotations or overwrite app defaults).
    @State private var isRestoringSession: Bool = false
    /// True while applyEditorTemplate writes its batch of template properties.
    /// The per-property onChange handlers skip their annotation shifts during
    /// the batch — applyEditorTemplate defers one authoritative shift instead.
    @State private var isApplyingTemplatePreset: Bool = false
    /// Bumped by THIS window's template picker, once per pick — including a
    /// re-pick of the template that is already selected (the way back from
    /// "Name *" to the saved look). Applying is driven by this counter, NOT by
    /// `onChange(of: appSettings.selectedEditorTemplateID)`: that id is shared
    /// by every editor window, so observing it made a pick in one window
    /// re-style (and synchronously re-render) every image in every other open
    /// editor, and a re-pick of the same id changed nothing so never applied.
    @State private var templatePickSerial: Int = 0
    /// The template THIS window has selected. `appSettings.selectedEditorTemplateID`
    /// is shared by every editor window and persisted, so it is only the "last
    /// template picked anywhere" that a newly opened image starts from — it is
    /// never cleared. "None" (and clearing the background) deselects here only:
    /// writing nil to the shared id made every other window's picker read
    /// "None" with Save disabled, and left the next image opened with nothing
    /// to apply until the app was relaunched.
    @State private var windowTemplateID: UUID?
    /// The missing wallpaper file this window has already told the user about,
    /// so a slider drag re-rendering over it doesn't raise the sheet per frame.
    @State private var reportedMissingWallpaper: String?
    /// Set while a coalesced display re-render is already queued, so the many
    /// template-property onChange handlers that fire together (e.g. applying a
    /// template changes ~7 settings at once) trigger only one render.
    @State private var displayRefreshScheduled: Bool = false
    /// Latest-wins bookkeeping for the asynchronous display-render pipeline,
    /// including the annotation shift that must commit atomically with the
    /// re-rendered bitmap.
    @State private var renderCoordinator = DisplayRenderCoordinator()

    private var activeSession: ImageSession? {
        sessions.first(where: { $0.id == activeSessionID })
    }

    /// Convenience accessor — the active session's URL.
    private var imageURL: URL {
        activeSession?.imageURL ?? imageURLs[0]
    }

    /// True when the active session is a PDF page — hides template/background UI.
    private var isPDFSession: Bool {
        activeSession?.isPDF ?? false
    }

    /// True if the active PDF document (all sessions sharing pdfGroupID) has any
    /// edits. Active-session edits live in @State; other-session edits live on
    /// the ImageSession itself. Used to switch the toolbar's "Save All" → "Done"
    /// when nothing has been changed.
    private var activeSessionHasEdits: Bool {
        if !annotations.isEmpty { return true }
        if !photoAdjustments.isDefault { return true }
        if watermarkSettings.isEnabled { return true }
        if selectedWallpaper != nil { return true }
        if !undoStack.isEmpty { return true }
        return false
    }

    private var anySessionHasEdits: Bool {
        // Only groups still open count — closing a whole PDF (e.g. Trash) drops
        // its sessions but leaves its id in the structural-edit set.
        if sessions.contains(where: { $0.pdfGroupID.map(pdfStructureEditedGroups.contains) ?? false }) {
            return true
        }
        if activeSessionHasEdits { return true }
        for session in sessions where session.id != activeSessionID {
            if sessionHasEdits(session) { return true }
        }
        return false
    }

    private var pdfDocumentHasEdits: Bool {
        guard let groupID = activeSession?.pdfGroupID else { return false }
        if pdfStructureEditedGroups.contains(groupID) { return true }
        // Active session — @State is the live source of truth for these fields.
        if !annotations.isEmpty { return true }
        if photoAdjustments != .default { return true }
        if watermarkSettings.isEnabled { return true }
        if !undoStack.isEmpty { return true }
        // Other pages in the same PDF group — read directly from ImageSession.
        for session in sessions where session.pdfGroupID == groupID && session.id != activeSessionID {
            if !session.annotations.isEmpty { return true }
            if session.photoAdjustments != .default { return true }
            if session.watermarkSettings.isEnabled { return true }
        }
        return false
    }

    /// Where the active session's image is in its load cycle. Decoding a large
    /// file takes real time, so the canvas must distinguish "still decoding"
    /// from "decode failed" — otherwise the error placeholder flashes for every
    /// slow image and then the picture appears anyway.
    enum ImageLoadState {
        case loading
        case ready
        case failed
    }

    @State private var image: NSImage?
    @State private var imageLoadState: ImageLoadState = .loading
    @State private var rawImage: NSImage?
    @State private var currentDisplayCGImage: CGImage?
    @State private var imageMetadata: ImageMetadata?
    @State private var dpiScaleFactor: CGFloat = 1.0  // For high-DPI images (1.0 = 72 DPI, 2.0 = 144 DPI, etc.)
    @State private var imagePixelSize: CGSize = .zero
    /// The display's backing scale factor (e.g. 2.0 on Retina, 3.0 on 3× displays).
    /// Used in export rendering to scale strokes and other elements to image resolution.
    @State private var displayBackingScale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2.0
    /// nil = no background; non-nil = background enabled with that wallpaper.
    @State private var selectedWallpaper: WallpaperSource? = nil
    /// Local copies of template padding/cornerRadius for live editing in the bottom toolbar.
    @State private var editorAspectRatioID: UUID? = nil
    @State private var editorPadding: Int = 80
    @State private var editorCornerRadius: Int = 24

    /// Persistent renderer so `flattenNativeCorners` cache survives across slider ticks.
    @State private var templateRenderer = TemplateRenderer()

    // Annotation state
    @State private var annotations: [Annotation] = []
    @State private var selectedAnnotationID: UUID?
    @State private var currentTool: AnnotationTool = .freeDraw
    @State private var currentStyle: AnnotationStyle = AnnotationStyle()
    /// Emoji the sticker tool stamps. Persisted (and so shared across editor
    /// windows) because it is a tool setting, not per-image state.
    @AppStorage(Constants.UserDefaultsKeys.stickerEmoji)
    private var currentStickerEmoji: String = StickerGeometry.defaultEmoji

    // Crop state
    @State private var isCropping: Bool = false
    @State private var cropRect: CGRect = .zero
    /// Selected crop aspect-ratio preset (`.free` = unconstrained).
    @State private var cropAspectPreset: CropAspectPreset = .free
    /// Orientation applied to `cropAspectPreset`: false = landscape (3:2),
    /// true = portrait (2:3). Toggled by the swap button next to the picker.
    @State private var cropAspectPortrait: Bool = false
    /// Non-destructive crop in raw screenshot pixel space.
    /// Applied before the gradient so rawImage is never mutated by crop.
    @State private var screenshotCropRect: CGRect = .zero
    /// Saved crop rect before entering crop mode, so cancel restores it.
    @State private var preCropScreenshotCropRect: CGRect = .zero
    /// Pre-crop undo snapshot, captured at the start of enterCropMode() so that
    /// applyCrop() can push the correct pre-crop state rather than the expanded-image state.
    @State private var preCropSnapshot: EditorSnapshot? = nil
    /// Additional fine straighten angle (degrees) being dragged this crop session.
    /// Reset to 0 on entering crop mode; baked into `straightenAngle` on Apply.
    @State private var straightenDialAngle: Double = 0
    /// True while the user is actively dragging a crop handle or the straighten
    /// slider — drives the straightening grid's visibility.
    @State private var isAdjustingCrop: Bool = false

    // Zoom state
    @State private var zoomLevel: CGFloat = 1.0  // 1.0 = fit to view
    @State private var fitScale: CGFloat = 0.5   // computed base scale to fit image
    @State private var lastViewSize: CGSize = .zero  // cached for re-fitting after image swap
    /// Transient pinch-zoom bookkeeping. Lives in a reference-type box (not
    /// individual @State values) because magnify ticks arrive faster than the
    /// canvas can re-layout, and mutating plain @State on every tick would
    /// invalidate the view tree without driving any UI.
    @State private var magnifyState = MagnifyGestureState()

    @Environment(\.requestReview) private var requestReview

    // 3-in-1 mode state
    /// The active editor mode. Controls which sidebar content and canvas interactions are shown.
    /// Initialized in `init` from the explicit `initialMode` or `.annotate` as the fallback.
    @State private var editorMode: EditorMode
    /// Non-destructive photo adjustments applied via Core Image in the display pipeline.
    @State private var photoAdjustments: PhotoAdjustments = .default
    /// Number of 90° clockwise rotations applied to the raw image (0–3).
    /// Applied at the top of the display pipeline; screenshotCropRect and
    /// annotations live in the rotated-raw coordinate space.
    @State private var rotationSteps: Int = 0
    /// Fine straighten angle (degrees) applied after `rotationSteps` and before
    /// crop in the display pipeline. screenshotCropRect and annotations live in
    /// the resulting straightened coordinate space.
    @State private var straightenAngle: Double = 0
    /// Mirror flags, applied after the straighten and before the crop.
    /// `screenshotCropRect` and annotations live in the flipped space — see
    /// `toggleFlip(horizontal:)`, which mirrors them when a flag changes.
    @State private var flipHorizontal: Bool = false
    @State private var flipVertical: Bool = false
    /// Shared Core Image context for photo adjustments. Created once, reused every frame.
    @State private var ciContext: CIContext = CIContext()

    // Sidebar — always Pro mode (simple floating toolbar has been removed).
    // NavigationSplitView drives sidebar visibility; showProSidebar is a derived bool.
    @State private var columnVisibility: NavigationSplitViewVisibility
    @State private var shadowIntensity: Double = 1.0
    @State private var screenshotAlignment: CanvasAlignment = .middleCenter
    @State private var watermarkSettings: WatermarkSettings = WatermarkSettings()
    @FocusState private var isCopyButtonFocused: Bool
    /// Counts "Copy & Keep Open" copies still showing their "Copied" label.
    @State private var copiedFeedbackCount = 0

    init(
        imageURL: URL,
        template: ScreenshotTemplate? = nil,
        appSettings: AppSettings? = nil,
        preferOriginalAspectRatio: Bool = false,
        initialMode: EditorMode? = nil,
        onDismiss: @escaping () -> Void = {},
        onModeChange: @escaping (EditorMode) -> Void = { _ in },
        onEditModeAvailabilityChange: @escaping (Bool) -> Void = { _ in }
    ) {
        self.init(
            imageURLs: [imageURL],
            template: template,
            appSettings: appSettings,
            preferOriginalAspectRatio: preferOriginalAspectRatio,
            initialMode: initialMode,
            onDismiss: onDismiss,
            onModeChange: onModeChange,
            onEditModeAvailabilityChange: onEditModeAvailabilityChange
        )
    }

    init(
        imageURLs: [URL],
        template: ScreenshotTemplate? = nil,
        appSettings: AppSettings? = nil,
        preferOriginalAspectRatio: Bool = false,
        initialMode: EditorMode? = nil,
        onDismiss: @escaping () -> Void = {},
        onModeChange: @escaping (EditorMode) -> Void = { _ in },
        onEditModeAvailabilityChange: @escaping (Bool) -> Void = { _ in }
    ) {
        precondition(!imageURLs.isEmpty, "EditorView requires at least one image URL")
        self.imageURLs = imageURLs
        let resolvedTemplate = template ?? appSettings?.defaultCaptureTemplate ?? .default
        self.template = resolvedTemplate
        self.appSettings = appSettings
        self.preferOriginalAspectRatio = preferOriginalAspectRatio
        self.onDismiss = onDismiss
        self.onModeChange = onModeChange
        self.onEditModeAvailabilityChange = onEditModeAvailabilityChange

        let newSessions = imageURLs.map { ImageSession(imageURL: $0) }
        _sessions = State(initialValue: newSessions)
        _activeSessionID = State(initialValue: newSessions.first?.id)
        _windowTemplateID = State(initialValue: appSettings?.selectedEditorTemplateID)

        // Resolve the starting editor mode: explicit caller override > Annotate default.
        // Callers that go through the user's preference (e.g. AppDelegate when opening
        // from Finder) resolve the setting themselves and pass the concrete mode in.
        _editorMode = State(initialValue: initialMode ?? .annotate)

        // Always start with the sidebar shown — simple mode has been removed.
        _columnVisibility = State(initialValue: .all)
        // The watermark is part of the template, so it auto-applies only when the
        // user has templates enabled in Settings ("Apply selected template to
        // screenshots"). With the toggle off the image opens with no watermark,
        // matching the no-background behaviour in `onAppear`.
        let useTemplate = appSettings?.screenshotTemplate.isEnabled ?? false
        _watermarkSettings = State(initialValue:
            useTemplate ? resolvedTemplate.watermarkSettings : WatermarkSettings()
        )
#if !APPSTORE
        _editorAspectRatioID = State(initialValue:
            preferOriginalAspectRatio ? nil : appSettings?.selectedRatioID
        )
#endif
    }

    init(
        sessions: [ImageSession],
        appSettings: AppSettings? = nil,
        onDismiss: @escaping () -> Void = {},
        onModeChange: @escaping (EditorMode) -> Void = { _ in },
        onEditModeAvailabilityChange: @escaping (Bool) -> Void = { _ in }
    ) {
        precondition(!sessions.isEmpty, "EditorView requires at least one session")
        self.imageURLs = sessions.map { $0.imageURL }
        self.template = appSettings?.defaultCaptureTemplate ?? .default
        self.appSettings = appSettings
        self.preferOriginalAspectRatio = false
        self.onDismiss = onDismiss
        self.onModeChange = onModeChange
        self.onEditModeAvailabilityChange = onEditModeAvailabilityChange

        _sessions = State(initialValue: sessions)
        _activeSessionID = State(initialValue: sessions.first?.id)
        _windowTemplateID = State(initialValue: appSettings?.selectedEditorTemplateID)
        // PDFs open in View mode (reading-first); raster sessions in Annotate.
        let isPDF = sessions.first?.pdfPageSource != nil
        _editorMode = State(initialValue: isPDF ? .view : .annotate)
        _columnVisibility = State(initialValue: .all)
        _watermarkSettings = State(initialValue: WatermarkSettings())
    }

    private var showProSidebar: Bool { columnVisibility != .detailOnly }
    /// Binding<Bool> adapter so child views (toolbar, sidebar) don't need to know
    /// about NavigationSplitViewVisibility directly.
    private var showProSidebarBinding: Binding<Bool> {
        Binding(
            get: { columnVisibility != .detailOnly },
            set: { columnVisibility = $0 ? .all : .detailOnly }
        )
    }

    // Undo
    @State private var undoStack: [EditorSnapshot] = []
    /// Push order of `undoStack`'s entries, parallel to it. Only needed to
    /// interleave correctly with `pdfStructureUndoStack` — a page edit belongs
    /// to the document, not to any one session's stack, so the two are ordered
    /// against a shared clock rather than merged.
    @State private var undoSequences: [Int] = []
    @State private var undoClock = 0
    @State private var pdfStructureUndoStack: [PDFStructureUndoEntry] = []
    /// Whether the reorder drag in progress has already recorded its undo entry,
    /// so a drag collapses into one entry however many hover steps it makes.
    /// Reset when a drag starts rather than when one ends: a drag abandoned
    /// outside the strip never reports an end, and a stuck flag would silently
    /// make the next reorder un-undoable.
    @State private var pageDragPushedUndo = false
    /// Pages ticked in the thumbnail strip (⌘/⇧-click). Drives multi-page
    /// drags and the × button; always contains the page on screen.
    @State private var stripSelection: Set<UUID> = []
    /// Stable identity for this editor window, so a thumbnail dropped back into
    /// its own strip is a reorder and one from elsewhere is an insert. @State
    /// rather than a `let`: the view struct is rebuilt on every render, and a
    /// `let` initialiser would mint a new id each time.
    @State private var windowIdentity = UUID()
    /// True while pages from another editor window hover over this canvas.
    @State private var isPageDropTargeted = false

    /// One reversible page edit: what the document's structure was, and what the
    /// strip looked like, before it.
    private struct PDFStructureUndoEntry {
        let groupID: UUID
        let sequence: Int
        let sessions: [ImageSession]
        let activeSessionID: UUID?
        let structure: PDFService.PDFStructureSnapshot
    }

    // Alerts
    @State private var showTrashAlert: Bool = false

    /// "Apply background & effects to all open images" — when on, the active
    /// image's wallpaper, padding, corner radius, shadow, alignment and aspect
    /// ratio are mirrored onto every other open image as they're edited.
    @State private var applyTemplateToAllImages = false
    /// Drives the confirm alert shown when enabling the toggle would overwrite
    /// other images' individual template edits.
    @State private var showApplyToAllConfirm = false
    /// Debounce token for the coalesced sibling template re-render.
    @State private var siblingSyncToken = 0
    /// Debounce token for refreshing the active image's own thumbnail as its
    /// display image changes (so the strip updates without leaving the image).
    @State private var activeThumbnailToken = 0
    @State private var keyMonitor: Any?
    @State private var magnifyMonitor: Any?
    @State private var scrollZoomMonitor: Any?
    /// Extra margin around the canvas that keeps a pinch-zoom anchor reachable
    /// (see `ZoomAnchorGeometry.AxisInset`). Reset by any non-anchored zoom.
    @State private var zoomInsetX = ZoomAnchorGeometry.AxisInset()
    @State private var zoomInsetY = ZoomAnchorGeometry.AxisInset()
    @State private var middleMouseMonitor: Any?
    @State private var flagsMonitor: Any?
    @State private var showingCopyCursor: Bool = false
    @State private var middleMouseDragOrigin: NSPoint?
    @State private var middleMouseScrollOrigin: NSPoint?
    @State private var nsScrollView: NSScrollView?
    @State private var canvasViewportFrame: CGRect = .zero
    // In-document find (PDF only).
    @State private var isFindBarVisible = false
    @State private var findQuery = ""
    @State private var findMatches: [PDFSelection] = []
    @State private var currentMatchIndex = 0
    @State private var findFocusToken = 0
    // Parsed PDF outline (table of contents), cached per document group.
    @State private var pdfOutlineNodes: [PDFOutlineNode] = []
    @State private var outlineGroupID: UUID?
    /// PDF groups whose page set or page order has been edited (pages added,
    /// deleted or reordered). Structural edits live on the shared `PDFDocument`,
    /// not on any one `ImageSession`, so `sessionHasEdits` can't see them — this
    /// is what makes "Done" become "Save All" and what makes an overwrite save
    /// actually re-export a document whose pages changed but whose annotations
    /// didn't.
    @State private var pdfStructureEditedGroups: Set<UUID> = []
    @State private var showPDFInfo = false
    // Continuous (scroll-all-pages) reading mode — View mode + PDF only.
    @State private var pdfContinuousScroll = false
    @State private var continuousScrollTarget: Int?
    @State private var continuousVisiblePage = 0
    /// The NSWindow hosting this editor. Captured via WindowAccessor so the
    /// local key-event monitor can scope its handling to events targeted at
    /// this window (when multiple editor windows are open).
    @State private var hostingWindow: NSWindow?


    /// The actual scale applied to the image: fitScale * zoomLevel.
    /// Units: view-points per image-pixel.
    private var effectiveScale: CGFloat {
        fitScale * zoomLevel
    }

    /// The zoom percentage relative to the image's *natural* size.
    /// Natural size is when effectiveScale == 1/dpiScaleFactor: a normal 72-DPI
    /// image shows 1 image pixel per logical point at 100%, while a 144-DPI (2×)
    /// screenshot shows 2 image pixels per point at 100% (i.e. it opens at half
    /// its pixel dimensions, the size it was captured to be viewed at).
    private var displayZoomPercent: CGFloat {
        // Continuous PDF scrolling has its own scale model: zoom 1.0 == fit-to-width,
        // which reads as 100%. effectiveScale (single-page) doesn't apply there.
        if isContinuousPDF { return zoomLevel * 100 }
        guard effectiveScale > 0 else { return 100 }
        return effectiveScale * dpiScaleFactor * 100
    }

    /// The screenshot content's bounding rect inside the display canvas, in image-pixel space.
    /// When a gradient is active this is the inset screenshot region; otherwise the full canvas.
    private var screenshotBoundsInDisplay: CGRect {
        if selectedWallpaper != nil, !screenshotCropRect.isEmpty {
            let offset = screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: screenshotCropRect.size,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
            return CGRect(x: offset.x, y: offset.y,
                          width: screenshotCropRect.width, height: screenshotCropRect.height)
        }
        return CGRect(origin: .zero, size: imagePixelSize)
    }

    private let zoomSteps: [CGFloat] = [0.25, 0.5, 0.75, 1.0, 1.5, 2.0, 3.0]
    private let minZoomLevel: CGFloat = 0.25
    private let maxZoomLevel: CGFloat = 5.0
    private var editorAspectRatios: [AspectRatio] {
#if !APPSTORE
        appSettings?.enabledAspectRatios ?? Constants.defaultAspectRatios
#else
        Constants.defaultAspectRatios
#endif
    }
    private var selectedEditorAspectRatio: AspectRatio? {
        guard let id = editorAspectRatioID else { return nil }
        return editorAspectRatios.first(where: { $0.id == id })
    }
    /// The template this window has selected (see `windowTemplateID`).
    private var windowTemplate: EditorTemplatePreset? {
        guard let id = windowTemplateID else { return nil }
        return appSettings?.editorTemplates.first { $0.id == id }
    }
    private var hasUnsavedTemplateChanges: Bool {
        guard let template = windowTemplate else { return false }
        return template.wallpaperSource != selectedWallpaper
            || template.padding != editorPadding
            || template.cornerRadius != editorCornerRadius
            || template.shadowIntensity != shadowIntensity
            || template.aspectRatioID != editorAspectRatioID
            || template.alignment != screenshotAlignment
            || template.watermarkSettings != watermarkSettings
    }

    var body: some View {
        bodyWithObservers
            // Kept on this outer layer (not in `bodyWithObservers`) so the long
            // observer chain stays within the Swift type-checker's budget.
            .onChange(of: templateSignature) { _, _ in
                guard !isRestoringSession, applyTemplateToAllImages else { return }
                scheduleSiblingTemplateSync()
            }
            .alert("Apply to all open images?", isPresented: $showApplyToAllConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Apply to All") { confirmApplyTemplateToAllImages() }
            } message: {
                Text("This replaces every other open image's background and effects with the current image's style. Annotations, crops and photo adjustments are kept.")
            }
    }

    // Split into two computed properties to help the Swift type checker
    // with the long chain of .onChange modifiers.

    private var bodyBase: some View {
        navigationContent
            .onAppear {
            if let active = activeSession, active.isHistoryRestore || active.image != nil {
                // Session restored from Capture History — the full editor state
                // (annotations, crop, template, zoom) lives in the session.
                // Don't apply the default template (it would shift annotations).
                // The display bitmaps were dropped when the entry was recorded;
                // loadImage rebuilds them from the in-memory raw image (raster)
                // or the in-memory PDFDocument (PDF pages).
                // Clear the flags: the editor owns these sessions now, and the
                // history encode-in-flight guard must stop touching them.
                for session in sessions { session.isHistoryRestore = false }
                restoreSessionState(from: active)
                if active.image == nil {
                    loadImage()
                } else {
                    updateFitScale(viewSize: lastViewSize)
                }
                preloadThumbnails()
                installKeyMonitorIfNeeded()
                onModeChange(editorMode)
                onEditModeAvailabilityChange(!isPDFSession)
                return
            }
            if let appSettings {
                editorPadding = template.padding
                editorCornerRadius = template.cornerRadius
                // Templates (background, padding, shadow) never auto-apply to a
                // PDF — only screenshots get the beautification treatment by
                // default. PDFs would need an explicit opt-in.
                //
                // And only when the user has turned templates on in Settings
                // ("Apply selected template to screenshots",
                // `screenshotTemplate.isEnabled`). With the toggle off the
                // screenshot opens as-is — `selectedWallpaper` stays nil.
                // Previously the editor's selected template (which defaults to the
                // first in the list) was applied unconditionally, so every
                // screenshot got a background regardless of the setting.
                if !isPDFSession,
                   appSettings.screenshotTemplate.isEnabled,
                   let savedTemplate = windowTemplate {
                    applyEditorTemplate(savedTemplate)
                }
            }
            loadImage()
            propagateInitialTemplateToOtherSessions()
            preloadThumbnails()
            installKeyMonitorIfNeeded()
            refreshPDFOutlineIfNeeded()
            onModeChange(editorMode)
            onEditModeAvailabilityChange(!isPDFSession)
        }
        .background(WindowAccessor { hostingWindow = $0 })
        .onReceive(NotificationCenter.default.publisher(for: .editorModeCommand)) { notification in
            guard notification.object as? NSWindow === hostingWindow,
                  let rawMode = notification.userInfo?["mode"] as? String,
                  let mode = EditorMode(rawValue: rawMode),
                  mode != .edit || !isPDFSession,
                  !isCropping          // crop owns the sidebar — finish it first
            else { return }
            editorMode = mode
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorActionCommand)) { notification in
            guard notification.object as? NSWindow === hostingWindow,
                  let action = notification.userInfo?["action"] as? String
            else { return }
            handleMenuAction(action)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            // Record this editor's sessions into Capture History so they can be
            // restored with annotations still editable. Flush + save first so
            // the recorded state matches what's on screen.
            guard hostingWindow != nil,
                  notification.object as? NSWindow === hostingWindow
            else { return }
            flushPendingDisplayRender()
            saveActiveSessionState()
            CaptureHistoryService.shared.recordSessions(sessions)
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onDeleteCommand(perform: deleteSelected)
        .onExitCommand {
            if isCropping {
                cancelCrop()
            }
        }
        .onChange(of: selectedWallpaper) { oldValue, newValue in
            guard !isRestoringSession else { return }
            let wasEnabled = oldValue != nil
            let isEnabled = newValue != nil
            appSettings?.editorUseTemplateBackground = isEnabled
            if let newValue {
                appSettings?.screenshotTemplate.wallpaperSource = newValue
            }
            if let rawImage {
                if wasEnabled != isEnabled, !isApplyingTemplatePreset {
                    let cropSize = screenshotCropRect.isEmpty ? rawImage.size : screenshotCropRect.size
                    let oldOrigin = wasEnabled ? screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: editorPadding, aspectRatio: selectedEditorAspectRatio?.ratio, alignment: screenshotAlignment) : .zero
                    let newOrigin = isEnabled ? screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: editorPadding, aspectRatio: selectedEditorAspectRatio?.ratio, alignment: screenshotAlignment) : .zero
                    deferAnnotationShift(by: CGPoint(x: newOrigin.x - oldOrigin.x, y: newOrigin.y - oldOrigin.y))
                }
                scheduleDisplayRefresh()
            }
        }
        .onChange(of: editorPadding) { oldValue, newValue in
            guard !isRestoringSession else { return }
            appSettings?.screenshotTemplate.padding = newValue
            if selectedWallpaper != nil, let rawImage {
                if !isApplyingTemplatePreset {
                    let cropSize = screenshotCropRect.isEmpty ? rawImage.size : screenshotCropRect.size
                    let oldOrigin = screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: oldValue, aspectRatio: selectedEditorAspectRatio?.ratio, alignment: screenshotAlignment)
                    let newOrigin = screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: newValue, aspectRatio: selectedEditorAspectRatio?.ratio, alignment: screenshotAlignment)
                    deferAnnotationShift(by: CGPoint(x: newOrigin.x - oldOrigin.x, y: newOrigin.y - oldOrigin.y))
                }
                scheduleDisplayRefresh()
            }
        }
        .onChange(of: editorAspectRatioID) { oldID, newID in
            guard !isRestoringSession else { return }
            if selectedWallpaper != nil, let rawImage {
                if !isApplyingTemplatePreset {
                    let cropSize = screenshotCropRect.isEmpty ? rawImage.size : screenshotCropRect.size
                    let oldRatio = aspectRatioValue(for: oldID)
                    let newRatio = aspectRatioValue(for: newID)
                    // Pass the current alignment — omitting it defaulted to
                    // .middleCenter and computed a wrong shift for any other
                    // alignment.
                    let oldOrigin = screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: editorPadding, aspectRatio: oldRatio, alignment: screenshotAlignment)
                    let newOrigin = screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: editorPadding, aspectRatio: newRatio, alignment: screenshotAlignment)
                    deferAnnotationShift(by: CGPoint(x: newOrigin.x - oldOrigin.x, y: newOrigin.y - oldOrigin.y))
                }
                scheduleDisplayRefresh()
            }
        }
        .onChange(of: editorCornerRadius) { _, newValue in
            guard !isRestoringSession else { return }
            appSettings?.screenshotTemplate.cornerRadius = newValue
            if selectedWallpaper != nil, rawImage != nil {
                scheduleDisplayRefresh()
            }
        }
        .onChange(of: photoAdjustments) { _, _ in
            guard !isRestoringSession else { return }
            if rawImage != nil {
                scheduleDisplayRefresh()
            }
        }
    }

    private var bodyWithObservers: some View {
        bodyBase
        .onChange(of: screenshotAlignment) { oldAlignment, newAlignment in
            guard !isRestoringSession else { return }
            if selectedWallpaper != nil, let rawImage {
                if !isApplyingTemplatePreset {
                    let cropSize = screenshotCropRect.isEmpty ? rawImage.size : screenshotCropRect.size
                    let oldOrigin = screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: editorPadding, aspectRatio: selectedEditorAspectRatio?.ratio, alignment: oldAlignment)
                    let newOrigin = screenshotOriginInTemplatedCanvas(screenshotPixelSize: cropSize, padding: editorPadding, aspectRatio: selectedEditorAspectRatio?.ratio, alignment: newAlignment)
                    deferAnnotationShift(by: CGPoint(x: newOrigin.x - oldOrigin.x, y: newOrigin.y - oldOrigin.y))
                }
                scheduleDisplayRefresh()
            }
        }
        .onChange(of: columnVisibility) { _, newValue in
            appSettings?.editorShowProSidebar = (newValue != .detailOnly)
        }
        .onChange(of: editorMode) { _, newMode in
            // Persist the last-used mode so the "Last Used" default-on-open option works.
            appSettings?.lastUsedEditorMode = newMode
            onModeChange(newMode)
        }
        .onChange(of: isPDFSession) { _, isPDF in
            onEditModeAvailabilityChange(!isPDF)
        }
        .onChange(of: imagePixelSize) { _, _ in
            updateFitScale(viewSize: lastViewSize)
        }
        .onChange(of: shadowIntensity) { _, _ in
            guard !isRestoringSession else { return }
            if selectedWallpaper != nil, rawImage != nil {
                scheduleDisplayRefresh()
            }
        }
        .onChange(of: isCropping) { _, newValue in
            guard !isRestoringSession else { return }
            if newValue {
                enterCropMode()
            }
        }
        .onChange(of: selectedAnnotationID) { _, newID in
            guard !isRestoringSession else { return }
            if let id = newID,
               let ann = annotations.first(where: { $0.id == id }) {
                currentStyle = ann.style
            }
        }
        .onChange(of: currentTool) { _, newTool in
            guard !isRestoringSession else { return }
            handleToolChange(newTool)
        }
        // Runs inside an onChange (as the old id observer did) rather than
        // straight from the picker's AppKit action, so applyEditorTemplate's
        // writes land during a SwiftUI update and their own onChange handlers
        // fire while isApplyingTemplatePreset is still set — from an AppKit
        // action the async reset could win that race and double-shift.
        .onChange(of: templatePickSerial) { _, _ in
            guard let template = windowTemplate else { return }
            applyTemplateToAllSessions(template)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSView.frameDidChangeNotification,
            object: nsScrollView?.documentView
        )) { _ in
            // The canvas finished resizing for an in-flight pinch-zoom step —
            // apply the scroll-anchor correction now, in the same pass as the
            // resize, instead of racing it from a detached async block (which
            // made content visibly shift and settle on every zoom step).
            guard let origin = magnifyState.pendingScrollOrigin,
                  let scrollView = nsScrollView else { return }
            finishZoomAnchorCorrection(scrollView: scrollView, origin: origin)
        }
        .onChange(of: zoomLevel) { _, newValue in
            // Anything but an anchored pinch/scroll step (zoom buttons, Fit,
            // Actual Size) puts the page back where it normally sits.
            if abs(newValue - magnifyState.expectedZoom) > 1e-9 {
                zoomInsetX = ZoomAnchorGeometry.AxisInset()
                zoomInsetY = ZoomAnchorGeometry.AxisInset()
            }
        }
        .onChange(of: imagePixelSize) { _, _ in
            zoomInsetX = ZoomAnchorGeometry.AxisInset()
            zoomInsetY = ZoomAnchorGeometry.AxisInset()
        }
        .alert("Delete Screenshot?", isPresented: $showTrashAlert) {
            Button("Delete", role: .destructive) {
                trashScreenshot()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The file will be moved to the Trash.")
        }
        .sheet(isPresented: $showPDFInfo) {
            if let doc = pdfDocument {
                PDFInfoView(
                    document: doc,
                    page: activePDFPage(),
                    url: activeSession?.pdfPageSource?.sourceURL,
                    onClose: { showPDFInfo = false }
                )
            }
        }
    }

    // MARK: - Navigation Content

    private var navigationContent: some View {
        HStack(spacing: 0) {
            // Sidebar is hidden in View mode; can be collapsed via toggle in Annotate/Edit.
            if editorMode != .view && showProSidebar {
                sidebarContent
                    .transition(.move(edge: .leading))
            }
            detailContent
        }
        // Scoped animation: only animates the sidebar's insertion/removal transition.
        .animation(.easeInOut(duration: 0.2), value: showProSidebar)
        .animation(.easeInOut(duration: 0.2), value: editorMode)
        // Top controls are NOT a window toolbar — see `topActionBar`, which lives
        // inside `detailContent` (right of the sidebar) so it follows the content
        // and slides with the sidebar, mirroring the bottom toolbar.
    }

    // MARK: - Toolbar Trailing Action

    /// The copy-behaviour setting only covers the cases where the trailing
    /// button would read "Copy" / "Save & Copy" — "Done" and "Save All" behave
    /// as always.
    private var copyBehaviorApplies: Bool {
        sessions.count <= 1 && !(isPDFSession && !pdfDocumentHasEdits)
    }

    /// True when the trailing button only copies.
    private var copyKeepsEditorOpen: Bool {
        copyBehaviorApplies && appSettings?.editorCopyBehavior == .keepOpen
    }

    /// The trailing button and the customizable Copy shortcut.
    private func performPrimaryAction() {
        guard copyKeepsEditorOpen else {
            saveOverwrite()
            return
        }
        guard copyToClipboardSilent() else { return }
        copiedFeedbackCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedFeedbackCount -= 1
        }
    }

    /// Trailing save/done/copy button label (depends on session count, PDF edit
    /// state, and whether anything's been edited).
    private var saveActionLabel: String {
        if copyKeepsEditorOpen {
            return copiedFeedbackCount > 0 ? String(localized: "Copied") : String(localized: "Copy & Keep Open")
        }
        let isMulti = sessions.count > 1
        let isPDFDone = isPDFSession && !pdfDocumentHasEdits
        let hasEdits = anySessionHasEdits
        if isPDFDone { return String(localized: "Done") }
        if isMulti { return hasEdits ? String(localized: "Save All") : String(localized: "Done") }
        // A pending crop is committed by this button (see `commitPendingCrop`),
        // which makes it a save — say so before the click, not after.
        return hasEdits || isCropping ? String(localized: "Save & Copy") : String(localized: "Copy")
    }

    private var saveActionHelp: String {
        if copyKeepsEditorOpen { return String(localized: "Copy the image to your clipboard and keep editing") }
        let isMulti = sessions.count > 1
        let isPDFDone = isPDFSession && !pdfDocumentHasEdits
        let hasEdits = anySessionHasEdits
        if isPDFDone { return String(localized: "Close the document") }
        if isMulti { return hasEdits ? String(localized: "Save all open images and close") : String(localized: "Close all images") }
        return hasEdits ? String(localized: "Save, close and copy the image to your clipboard") : String(localized: "Copy the image to your clipboard")
    }

    /// Width of the Annotate/Edit sidebar (kept in sync with `sidebarContent`).
    private let sidebarWidth: CGFloat = 260
    /// Space reserved for the macOS window controls when content extends into a
    /// transparent full-size title bar and the detail view starts at x=0.
    private let titlebarLeadingControlInset: CGFloat = 82

    // MARK: - Sidebar Content

    private var sidebarContent: some View {
        EditorSidebarView(
            editorMode: $editorMode,
            photoAdjustments: $photoAdjustments,
            imageMetadata: imageMetadata,
            showProSidebar: showProSidebarBinding,
            currentTool: $currentTool,
            currentStyle: $currentStyle,
            currentStickerEmoji: $currentStickerEmoji,
            selectedAnnotationID: $selectedAnnotationID,
            annotations: $annotations,
            isCropping: $isCropping,
            cropAspectPreset: $cropAspectPreset,
            cropAspectPortrait: $cropAspectPortrait,
            straightenDialAngle: $straightenDialAngle,
            isAdjustingCrop: $isAdjustingCrop,
            isPDFSession: isPDFSession,
            selectedWallpaper: $selectedWallpaper,
            padding: $editorPadding,
            cornerRadius: $editorCornerRadius,
            shadowIntensity: $shadowIntensity,
            screenshotAlignment: $screenshotAlignment,
            aspectRatios: editorAspectRatios,
            selectedAspectRatioID: $editorAspectRatioID,
            editorTemplates: appSettings?.editorTemplates ?? [],
            selectedEditorTemplateID: Binding(
                get: { windowTemplateID },
                set: { id in
                    windowTemplateID = id
                    // nil is "None" / background cleared — a deselect for THIS
                    // window only (the sidebar clears the look itself). A pick
                    // also becomes the shared "last used" template.
                    if let id {
                        appSettings?.selectedEditorTemplateID = id
                        templatePickSerial &+= 1
                    }
                }
            ),
            hasUnsavedTemplateChanges: hasUnsavedTemplateChanges,
            hasTemplate: !isPDFSession,
            customBackgroundImages: appSettings?.customBackgroundImages ?? [],
            onAddCustomImage: addCustomBackgroundImage,
            onRemoveCustomImage: removeCustomBackgroundImage,
            customColors: appSettings?.customColors ?? [],
            onAddCustomColor: { appSettings?.addCustomColor($0) },
            onRemoveCustomColor: { appSettings?.removeCustomColor($0) },
            customGradients: appSettings?.customGradients ?? [],
            onAddCustomGradient: { appSettings?.addCustomGradient($0) },
            onUpdateCustomGradient: { appSettings?.updateCustomGradient($0) },
            onRemoveCustomGradient: { appSettings?.removeCustomGradient(id: $0) },
            onOverwriteTemplate: overwriteSelectedTemplate,
            onSaveAsNewTemplate: saveAsNewTemplate,
            canUndo: canUndo,
            onApplyCrop: applyCrop,
            onCancelCrop: cancelCrop,
            onEnterCrop: { isCropping = true; currentTool = .crop },
            onFlipHorizontal: flipImageHorizontally,
            onFlipVertical: flipImageVertically,
            onRotateLeft: rotateLeft,
            onRotateRight: rotateRight,
            onUndo: undo,
            onDone: saveOverwrite,
            watermarkSettings: watermarkSettingsBinding,
            onPickWatermarkImage: pickWatermarkImage,
            imagePixelSize: imagePixelSize,
            onResizeImage: resizeImage,
            applyToAllImagesAvailable: applyToAllImagesAvailable,
            applyTemplateToAllImages: applyTemplateToAllImagesBinding
        )
        .frame(width: sidebarWidth)
        .background(.thickMaterial)
    }

    // MARK: - Top Action Bar

    @AppStorage("debugSimulateSonomaAppearance") private var simulateSonoma = false

    /// Glass on macOS 26 (unless the Sonoma-appearance debug flag is set) — same
    /// rule `EditorBottomToolbarView` uses, so both bars share one material.
    private var topBarUseGlass: Bool {
        guard #available(macOS 26, *) else { return false }
        return !simulateSonoma
    }

    @ViewBuilder
    private func topBarGlassContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if #available(macOS 26, *), !simulateSonoma {
            GlassEffectContainer(spacing: 8) { content() }
        } else {
            content()
        }
    }

    /// Top controls in three zones (mirrors `EditorBottomToolbarView`): Undo
    /// (+ PDF page nav) in glass pills on the leading edge — same x-position as
    /// the bottom bar's pixel-dimensions readout — the glass-pill mode toggle
    /// centred, and the prominent blue Save/Copy button trailing. Both side zones
    /// expand equally so the toggle centres over the canvas; living in
    /// `detailContent` (right of the sidebar) makes the whole bar slide with it.
    private var topActionBar: some View {
        topBarGlassContainer {
            HStack(alignment: .center, spacing: 0) {
                // Leading — Undo, then PDF page navigator (PDF sessions only),
                // each in its own glass pill.
                HStack(spacing: 8) {
                    // Present in every mode, disabled when there is nothing to
                    // undo. View mode used to substitute an inert placeholder
                    // here — which silently took ⌘Z with it, because the
                    // shortcut lives on this button. That was fine while View
                    // mode was read-only, but page add/delete/reorder happen in
                    // the strip, which View mode shows.
                    Button(action: undo) {
                        Image(systemName: "arrow.uturn.backward")
                            .frame(width: 34, height: 34)
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(ToolbarHoverButtonStyle())
                    .help("Undo")
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!canUndo)
                    .pillBackground(useGlass: topBarUseGlass)

                    if isPDFSession {
                        pdfPageNavigator
                            .pillBackground(useGlass: topBarUseGlass)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Centre — mode toggle (draws its own glass pill)
                EditorModeToggle(editorMode: $editorMode, isPDFSession: isPDFSession, isDisabled: isCropping)

                // Trailing — Save / Copy (primary)
                Group {
                    if #available(macOS 26, *), topBarUseGlass {
                        Button(action: performPrimaryAction) {
                            Text(saveActionLabel)
                                .padding(.horizontal, 6)
                        }
                        .buttonStyle(.glassProminent)
                        .focused($isCopyButtonFocused)
                    } else {
                        Button(action: performPrimaryAction) {
                            Text(saveActionLabel)
                                .padding(.horizontal, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .focused($isCopyButtonFocused)
                    }
                }
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .help(saveActionHelp)
                // Same choice as Settings › Capture & Edit, only where it has an effect.
                .contextMenu {
                    if copyBehaviorApplies, let appSettings {
                        Picker("Copy button:", selection: Binding(
                            get: { appSettings.editorCopyBehavior },
                            set: { appSettings.editorCopyBehavior = $0 }
                        )) {
                            ForEach(EditorCopyBehavior.allCases) { behavior in
                                Text(behavior.displayName).tag(behavior)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
                .keyboardShortcut(copyKeepsEditorOpen ? nil : KeyboardShortcut("s", modifiers: .command))
                // ⌘S must still save when the button itself only copies.
                .background {
                    if copyKeepsEditorOpen {
                        Button(action: saveOverwrite) { EmptyView() }
                            .keyboardShortcut("s", modifiers: .command)
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .defaultFocus($isCopyButtonFocused, true)
            .padding(.leading, topActionBarLeadingPadding)
            .padding(.trailing, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
    }

    private var topActionBarLeadingPadding: CGFloat {
        let basePadding: CGFloat = 12
        return detailContentStartsAtWindowLeadingEdge
            ? basePadding + titlebarLeadingControlInset
            : basePadding
    }

    private var detailContentStartsAtWindowLeadingEdge: Bool {
        editorMode == .view || !showProSidebar
    }

    // MARK: - Detail Content

    private var detailContent: some View {
        VStack(spacing: 0) {
            topActionBar
            // Canvas and thumbnail strip are siblings (not an overlay) so the
            // strip reserves its own width — the canvas `GeometryReader` then
            // measures only the visible area, keeping fit-to-window and page
            // content clear of the strip in every mode.
            HStack(spacing: 0) {
                GeometryReader { geo in
                    Group {
                        if isContinuousPDF, let doc = pdfDocument {
                            // Read-only scroll through all PDF pages (View mode).
                            ContinuousPDFView(
                                document: doc,
                                scrollTarget: $continuousScrollTarget,
                                visiblePage: $continuousVisiblePage,
                                zoom: zoomLevel,
                                onScrollView: { nsScrollView = $0 },
                                insetX: zoomInsetX,
                                insetTop: zoomInsetY.lead,
                                highlights: { searchHighlights(on: $0) },
                                activeHighlight: { activeSearchHighlight(on: $0) },
                                onOpenURL: openPDFLinkURL,
                                onGoToDestination: goToPDFDestination
                            )
                        } else if let image {
                            // Indicators stay enabled at all zoom levels: toggling them at
                            // the 1.0 boundary forced a scroller reconfiguration mid-gesture.
                            // Overlay scrollers auto-hide when the content fits anyway.
                            ScrollView([.horizontal, .vertical], showsIndicators: true) {
                                EditorCanvasView(
                                    image: image,
                                    imagePixelSize: imagePixelSize,
                                    scale: effectiveScale,
                                    displayBackingScale: displayBackingScale,
                                    dpiScaleFactor: dpiScaleFactor,
                                    editorMode: editorMode,
                                    pdfPageSource: activeSession?.pdfPageSource,
                                    searchHighlights: searchHighlightsForActivePage,
                                    activeSearchHighlight: activeSearchHighlightForPage,
                                    onOpenPDFURL: openPDFLinkURL,
                                    onGoToPDFDestination: goToPDFDestination,
                                    onFlipPDFPage: { goToAdjacentPDFPage($0) },
                                    shadowIntensity: 0,
                                    showBorderOutline: selectedWallpaper == nil,
                                    annotations: $annotations,
                                    selectedAnnotationID: $selectedAnnotationID,
                                    currentTool: $currentTool,
                                    currentStyle: $currentStyle,
                                    currentStickerEmoji: $currentStickerEmoji,
                                    cropRect: $cropRect,
                                    isCropping: $isCropping,
                                    cropBoundsRect: screenshotBoundsInDisplay,
                                    cropAspectRatio: cropAspectPreset.ratio(portrait: cropAspectPortrait),
                                    straightenDialAngle: straightenDialAngle,
                                    showCropGrid: isAdjustingCrop,
                                    watermarkSettings: watermarkSettings,
                                    onCommit: pushUndo,
                                    onCropAdjustBegan: { isAdjustingCrop = true },
                                    onCropAdjustEnded: { isAdjustingCrop = false }
                                )
                                .padding(ZoomAnchorGeometry.canvasPadding)
                                .padding(.leading, zoomInsetX.lead)
                                .padding(.trailing, zoomInsetX.trail)
                                .padding(.top, zoomInsetY.lead)
                                .padding(.bottom, zoomInsetY.trail)
                                // Centre the page in the viewport when it is
                                // smaller than the visible area. A ScrollView
                                // does NOT do this on its own here — it pins the
                                // content to the top-leading corner, so a
                                // zoomed-out image sat in the corner with all the
                                // slack below and to the right. Growing the
                                // content to at least the viewport splits that
                                // slack evenly; when the image is larger, its own
                                // size drives scrolling on both axes, unchanged.
                                // Same fix as the continuous PDF view, which
                                // anchors `.top` instead.
                                .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                                .background(ScrollViewAccessor { nsScrollView = $0 })
                            }
                        } else if imageLoadState == .loading {
                            // Decoding a large file takes a moment — show progress
                            // rather than the failure placeholder.
                            VStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading image…")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            // .failed, or a load that reported success but produced
                            // no displayable image.
                            ContentUnavailableView("Unable to load image", systemImage: "photo.badge.exclamationmark")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .onAppear {
                        lastViewSize = geo.size
                        canvasViewportFrame = geo.frame(in: .global)
                        updateFitScale(viewSize: geo.size)
                    }
                    .onChange(of: geo.size) { _, newSize in
                        lastViewSize = newSize
                        canvasViewportFrame = geo.frame(in: .global)
                        updateFitScale(viewSize: newSize)
                    }
                }
                // Find bar overlays the canvas (not the strip) so it stays
                // centred over the page content.
                .overlay(alignment: .top) {
                    if isFindBarVisible {
                        PDFFindBar(
                            query: $findQuery,
                            currentMatch: currentMatchIndex,
                            totalMatches: findMatches.count,
                            focusToken: findFocusToken,
                            onNext: findNext,
                            onPrevious: findPrevious,
                            onClose: closeFindBar
                        )
                        .padding(.top, 12)
                        .onChange(of: findQuery) { _, _ in runSearch() }
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: isFindBarVisible)
                .overlay {
                    if isPageDropTargeted {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }
                // Pages from another editor window, and files from outside,
                // land at the end when dropped on the canvas. The strip is the
                // precise target, but it isn't shown for a window holding a
                // single image — which would otherwise make that window
                // impossible to drop into.
                .onDrop(of: [.simplShotThumbnail, .fileURL], delegate: EditorCanvasPageDropDelegate(
                    windowID: windowIdentity,
                    isTargeted: $isPageDropTargeted,
                    onAcceptSessions: { acceptDraggedSessions($0, at: sessions.count) },
                    onAcceptFiles: { insertDroppedFiles($0, at: sessions.count) }
                ))

                // Always shown for a PDF, even single-page: the strip is where
                // pages are added, deleted and reordered, so hiding it below two
                // pages would make a one-page document uneditable.
                if sessions.count > 1 || isPDFSession {
                    ThumbnailStripView(
                        sessions: sessions,
                        activeID: thumbnailActiveID,
                        selection: $stripSelection,
                        windowID: windowIdentity,
                        onSelect: { selectPageSession($0) },
                        onRemove: { removeSessions($0) },
                        canRemove: sessions.count > 1,
                        onMove: { movePage(from: $0, to: $1) },
                        onMoveBegan: { pageDragPushedUndo = false },
                        onMoveSelection: { movePages($0, to: $1) },
                        onInsert: { insertDroppedFiles($0, at: $1) },
                        onAddPages: isPDFSession ? { promptToAddPages() } : nil,
                        onPrepareDrag: {
                            flushPendingDisplayRender()
                            saveActiveSessionState()
                        },
                        onAcceptSessions: { acceptDraggedSessions($0, at: $1) },
                        outline: pdfOutlineNodes,
                        activePageIndex: activeSession?.pdfPageSource?.pageIndex,
                        onSelectOutline: { selectOutlineNode($0) }
                    )
                    .padding(.leading, 8)
                    .padding(.trailing, 12)
                    .padding(.vertical, 12)
                }
            }

            EditorBottomToolbarView(
                fileName: imageURL.lastPathComponent,
                imagePixelSize: imagePixelSize,
                aspectRatios: editorAspectRatios,
                selectedAspectRatioID: $editorAspectRatioID,
                padding: $editorPadding,
                cornerRadius: $editorCornerRadius,
                useTemplateBackground: selectedWallpaper != nil,
                hideSliders: showProSidebar,
                onTrash: { showTrashAlert = true },
                onCancel: cancelEdits,
                onSaveAs: saveAs,
                annotationsCount: annotations.count,
                displayZoomPercent: Int(displayZoomPercent),
                onZoomOut: zoomOut,
                onZoomIn: zoomIn,
                onZoomReset: { zoomLevel = 1.0; syncZoomToPDFGroup() },
                onFitWidth: fitToWidth,
                onActualSize: actualSize
            )
            .offset(y: -3)
        }
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .ignoresSafeArea(.container, edges: .top)
    }

    // MARK: - Zoom

    private func updateFitScale(viewSize: CGSize) {
        guard imagePixelSize.width > 0, imagePixelSize.height > 0,
              viewSize.width > 0, viewSize.height > 0 else { return }
        // Content in the scroll view adds:
        // - 56pt top clearance for the floating toolbar overlay
        // - 20pt padding on the other three sides
        let horizontalChrome: CGFloat = 40  // 20pt left + 20pt right
        let verticalChrome: CGFloat = 40    // 20pt top + 20pt bottom
        let fitFudge: CGFloat = 2           // avoid off-by-1 scrollbar due rounding

        let availableWidth = max(viewSize.width - horizontalChrome - fitFudge, 100)
        let availableHeight = max(viewSize.height - verticalChrome - fitFudge, 100)
        let scaleX = availableWidth / imagePixelSize.width
        let scaleY = availableHeight / imagePixelSize.height

        // Pick up the backing scale of the screen this window is actually on
        // (an editor dragged to a 1×/3× secondary display would otherwise use
        // the key screen's scale). Falls back to NSScreen.main before the
        // window reference is captured.
        displayBackingScale = (hostingWindow?.screen ?? NSScreen.main)?.backingScaleFactor ?? 2.0

        let fitToView = min(scaleX, scaleY)
        if isPDFSession {
            // PDFs render as live vector at any scale, so fit them to the viewport
            // and enlarge if needed (like a PDF viewer).
            fitScale = fitToView
        } else {
            // Raster images: show at natural 1:1 size (accounting for DPI scale),
            // but scale down if too big to fit in the viewport.
            // For 2x images (144 DPI), cap at 0.5 so they display at half size (natural).
            let trueSizeCap = 1.0 / dpiScaleFactor
            fitScale = min(fitToView, trueSizeCap)
        }
    }

    private func zoomIn() {
        if let next = zoomSteps.first(where: { $0 > zoomLevel }) {
            zoomLevel = min(next, maxZoomLevel)
            syncZoomToPDFGroup()
        }
    }

    private func zoomOut() {
        if let prev = zoomSteps.last(where: { $0 < zoomLevel }) {
            zoomLevel = max(prev, minZoomLevel)
            syncZoomToPDFGroup()
        }
    }

    /// Zoom preset: natural size (100%). For a normal image this is 1 image
    /// pixel == 1 logical point; for a 144-DPI (2×) screenshot it is 2 image
    /// pixels == 1 logical point, matching the size it was captured to be viewed at.
    private func actualSize() {
        // Continuous PDF: "100%" is the fit-to-width baseline (zoom 1.0).
        if isContinuousPDF { zoomLevel = 1.0; syncZoomToPDFGroup(); return }
        guard fitScale > 0 else { return }
        let naturalScale = 1.0 / dpiScaleFactor
        zoomLevel = min(max(naturalScale / fitScale, minZoomLevel), maxZoomLevel)
        syncZoomToPDFGroup()
    }

    /// Zoom preset: scale the full image/page to fit the available viewport.
    /// Unlike the default fit scale for raster screenshots, this command can scale
    /// up past true size because the user explicitly asked to fill the view.
    private func zoomToFit() {
        // Continuous PDF: fitting means fit-to-width (zoom 1.0).
        if isContinuousPDF { zoomLevel = 1.0; syncZoomToPDFGroup(); return }
        guard fitScale > 0,
              imagePixelSize.width > 0,
              imagePixelSize.height > 0,
              lastViewSize.width > 0,
              lastViewSize.height > 0 else { return }

        let availableWidth = max(lastViewSize.width - 42, 100) // 40 chrome + 2 fudge
        let availableHeight = max(lastViewSize.height - 42, 100)
        let target = min(availableWidth / imagePixelSize.width, availableHeight / imagePixelSize.height)
        zoomLevel = min(max(target / fitScale, minZoomLevel), maxZoomLevel)
        syncZoomToPDFGroup()
    }

    /// Zoom preset: scale so the image width fills the available viewport width.
    private func fitToWidth() {
        // Continuous PDF: pages already fit the viewport width at zoom 1.0.
        if isContinuousPDF { zoomLevel = 1.0; syncZoomToPDFGroup(); return }
        guard fitScale > 0, imagePixelSize.width > 0, lastViewSize.width > 0 else { return }
        let availableWidth = max(lastViewSize.width - 42, 100) // 40 chrome + 2 fudge
        let target = availableWidth / imagePixelSize.width
        zoomLevel = min(max(target / fitScale, minZoomLevel), maxZoomLevel)
        syncZoomToPDFGroup()
    }

    /// When the active session belongs to a PDF group, mirror the current zoom level
    /// to all sibling pages so every page in the document zooms together.
    private func syncZoomToPDFGroup() {
        guard let groupID = activeSession?.pdfGroupID else { return }
        for session in sessions where session.pdfGroupID == groupID && session.id != activeSessionID {
            session.zoomLevel = zoomLevel
        }
    }

    /// Binding passed to the sidebar for watermark settings.
    /// When `isEnabled` is toggled, the new value is mirrored to all sibling
    /// PDF sessions so enabling/disabling affects the whole document at once.
    private var watermarkSettingsBinding: Binding<WatermarkSettings> {
        Binding(
            get: { watermarkSettings },
            set: { [self] newValue in
                let enabledChanged = newValue.isEnabled != watermarkSettings.isEnabled
                watermarkSettings = newValue
                if enabledChanged, let groupID = activeSession?.pdfGroupID {
                    for session in sessions where session.pdfGroupID == groupID && session.id != activeSessionID {
                        session.watermarkSettings.isEnabled = newValue.isEnabled
                    }
                }
            }
        )
    }

    // MARK: - Image Loading

    /// Pre-loads thumbnails for all non-active sessions on a background queue.
    /// Intentionally does NOT populate `session.image` / `session.rawImage` — that way
    /// the first activation of a session falls into the `loadImage()` path and
    /// gets the editor's current template (wallpaper, padding) applied properly.
    /// Decode every not-yet-loaded session in the background so the user can
    /// click any thumbnail in the strip with no perceptible delay. Each session
    /// ends up with a cached `rawImage`, `metadata`, `screenshotCropRect`,
    /// `image`, and `thumbnail` — exactly what an active load would produce.
    private func preloadThumbnails() {
        let targets = sessions.filter { $0.id != activeSessionID && $0.rawImage == nil }
        guard !targets.isEmpty else { return }
        // Render preloaded PDF pages at the same backing scale as the active page
        // so every page's imagePixelSize is pointSize × backingScale. Switching to
        // a preloaded session reuses this image (loadImage is skipped when
        // session.image != nil), so a lighter scale here would make those pages
        // display smaller than page 0.
        let backingScale = displayBackingScale
        Self.imageLoadQueue.async {
            for session in targets {
                let decoded: (nsImage: NSImage, cgImage: CGImage)?
                if let pdfSource = session.pdfPageSource,
                   let cg = pdfSource.renderPage(backingScale: backingScale) {
                    let size = NSSize(width: cg.width, height: cg.height)
                    let img = NSImage(size: size)
                    img.addRepresentation(NSBitmapImageRep(cgImage: cg))
                    decoded = (img, cg)
                } else if let img = NSImage(contentsOf: session.imageURL),
                          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    decoded = (img, cg)
                } else {
                    continue
                }
                guard let decoded else { continue }
                let metadata = ImageMetadata.load(from: session.imageURL)
                DispatchQueue.main.async { [weak session] in
                    guard let session, session.rawImage == nil else { return }
                    // Cache decoded data on the session so a later switch is instant.
                    session.rawImage = decoded.nsImage
                    session.metadata = metadata
                    session.dpiScaleFactor = metadata.dpiScaleFactor
                    // Same guard as applyLoaded: don't clobber a restored crop.
                    if session.screenshotCropRect.isEmpty {
                        let (sw, sh) = Self.rotatedDims(width: CGFloat(decoded.cgImage.width),
                                                        height: CGFloat(decoded.cgImage.height),
                                                        steps: session.rotationSteps)
                        session.screenshotCropRect = CGRect(x: 0, y: 0, width: sw, height: sh)
                    }
                    // Produce session.image + thumbnail via the non-active-session renderer.
                    renderSessionDisplay(session)
                }
            }
        }
    }

    /// Copy the editor's resolved template defaults (set up in `.onAppear` for the
    /// first session) onto every other session, so switching to a never-activated
    /// image renders with the same wallpaper/padding/etc. instead of bare defaults.
    private func propagateInitialTemplateToOtherSessions() {
        guard let active = activeSession else { return }
        for session in sessions where session.id != active.id {
            session.editorPadding = active.editorPadding
            session.editorCornerRadius = active.editorCornerRadius
            // Never carry a template background onto a PDF page.
            session.selectedWallpaper = session.isPDF ? nil : active.selectedWallpaper
            session.shadowIntensity = active.shadowIntensity
            session.editorAspectRatioID = active.editorAspectRatioID
            session.screenshotAlignment = active.screenshotAlignment
            session.watermarkSettings = active.watermarkSettings
        }
    }

    /// Apply a template preset to every open image so all of them switch to the
    /// new look at once. The active session goes through the @State path so the
    /// existing onChange machinery (appSettings persistence, annotation shift)
    /// fires normally; the rest are updated in place and re-rendered.
    private func applyTemplateToAllSessions(_ template: EditorTemplatePreset) {
        // The active image re-renders through the ordinary async pipeline (its
        // onChange handlers schedule it; commitDisplayImage refreshes its
        // thumbnail). There used to be a `main.async { flushPendingDisplayRender() }`
        // here — a full SYNCHRONOUS render on the main thread that the queued
        // async render then repeated. Nothing needs it: every reader of session
        // state (switch, save, export, close, drag) flushes first.
        applyEditorTemplate(template)

        for session in sessions where session.id != activeSessionID {
            applyTemplate(template, toSession: session)
        }
    }

    /// Apply a template's settings to a non-active session, shift its annotations
    /// to compensate for the new template-canvas offset, and re-render its display
    /// image if its raw image has been loaded.
    private func applyTemplate(_ template: EditorTemplatePreset, toSession session: ImageSession) {
        let newAspectRatioID = normalizedAspectRatioID(template.aspectRatioID)

        let cropSize = session.screenshotCropRect.isEmpty
            ? (session.rawImage?.size ?? session.imagePixelSize)
            : session.screenshotCropRect.size

        let oldRatio = editorAspectRatios.first(where: { $0.id == session.editorAspectRatioID })?.ratio
        let newRatio = editorAspectRatios.first(where: { $0.id == newAspectRatioID })?.ratio

        let oldOrigin: CGPoint = (session.selectedWallpaper != nil)
            ? screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: cropSize,
                padding: session.editorPadding,
                aspectRatio: oldRatio,
                alignment: session.screenshotAlignment)
            : .zero
        // A PDF page never takes the background (it is forced to nil below), so
        // its canvas does not move. Testing only `template.wallpaperSource` here
        // shifted a PDF page's annotations by the template padding on every
        // apply, over a page that rendered exactly as before.
        let newOrigin: CGPoint = (template.wallpaperSource != nil && !session.isPDF)
            ? screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: cropSize,
                padding: template.padding,
                aspectRatio: newRatio,
                alignment: template.alignment)
            : .zero
        let delta = CGPoint(x: newOrigin.x - oldOrigin.x, y: newOrigin.y - oldOrigin.y)

        // Only what changes the display bitmap needs a re-render. The watermark
        // is drawn as an overlay, and a PDF page ignores the template entirely.
        let newWallpaper = session.isPDF ? nil : template.wallpaperSource
        let bitmapChanges = !session.isPDF && (
            session.selectedWallpaper != newWallpaper
            || session.editorPadding != template.padding
            || session.editorCornerRadius != template.cornerRadius
            || session.shadowIntensity != template.shadowIntensity
            || session.screenshotAlignment != template.alignment
            || session.editorAspectRatioID != newAspectRatioID)

        if (delta.x != 0 || delta.y != 0), !session.annotations.isEmpty {
            session.annotations = session.annotations.map { ann in
                var a = ann
                a.startPoint = CGPoint(x: ann.startPoint.x + delta.x, y: ann.startPoint.y + delta.y)
                a.endPoint = CGPoint(x: ann.endPoint.x + delta.x, y: ann.endPoint.y + delta.y)
                if !ann.points.isEmpty {
                    a.points = ann.points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
                }
                return a
            }
        }

        // Never apply a template background to a PDF page.
        session.selectedWallpaper = newWallpaper
        session.editorPadding = template.padding
        session.editorCornerRadius = template.cornerRadius
        session.shadowIntensity = template.shadowIntensity
        session.screenshotAlignment = template.alignment
        session.editorAspectRatioID = newAspectRatioID
        session.watermarkSettings = template.watermarkSettings

        // Sessions that have never been activated have no rawImage; their new
        // template settings will be picked up on first activation by loadImage.
        // Off the main thread: N open images used to mean N full template
        // renders blocking the UI before the pick even showed.
        if bitmapChanges, session.rawImage != nil {
            renderSessionDisplayInBackground(session)
        }
    }

    // MARK: - Apply Background & Effects To All Images

    /// True when the toggle should be offered: more than one raster image is
    /// open. PDF pages never take a background, so they don't count.
    private var applyToAllImagesAvailable: Bool {
        sessions.filter { !$0.isPDF }.count > 1
    }

    /// The template fields mirrored by "apply to all". Used as one `onChange`
    /// trigger so a change to any of them syncs the others.
    private struct TemplateSignature: Equatable {
        var wallpaper: WallpaperSource?
        var padding: Int
        var cornerRadius: Int
        var shadow: Double
        var alignment: CanvasAlignment
        var aspectRatioID: UUID?
    }
    private var templateSignature: TemplateSignature {
        TemplateSignature(
            wallpaper: selectedWallpaper, padding: editorPadding,
            cornerRadius: editorCornerRadius, shadow: shadowIntensity,
            alignment: screenshotAlignment, aspectRatioID: editorAspectRatioID
        )
    }

    /// Binding for the sidebar toggle. Turning it on while other images carry
    /// diverging template edits routes through a confirmation first.
    private var applyTemplateToAllImagesBinding: Binding<Bool> {
        Binding(
            get: { applyTemplateToAllImages },
            set: { newValue in
                if newValue {
                    if otherImagesDivergeFromActiveTemplate() {
                        showApplyToAllConfirm = true   // ask before overwriting
                    } else {
                        applyTemplateToAllImages = true
                    }
                } else {
                    applyTemplateToAllImages = false
                }
            }
        )
    }

    /// True if any other open image's background/effects differ from the active
    /// image's — i.e. enabling "apply to all" would overwrite individual edits.
    private func otherImagesDivergeFromActiveTemplate() -> Bool {
        for session in sessions
        where session.id != activeSessionID && !session.isPDF {
            if session.selectedWallpaper != selectedWallpaper
                || session.editorPadding != editorPadding
                || session.editorCornerRadius != editorCornerRadius
                || session.shadowIntensity != shadowIntensity
                || session.screenshotAlignment != screenshotAlignment
                || session.editorAspectRatioID != editorAspectRatioID {
                return true
            }
        }
        return false
    }

    /// Confirm-handler for the alert: enable the toggle and push the active
    /// image's style onto every other open image right away.
    private func confirmApplyTemplateToAllImages() {
        applyTemplateToAllImages = true
        flushPendingDisplayRender()
        applyCurrentTemplateToOtherImages()
    }

    /// Coalesced (debounced) sibling sync used during live edits, so a slider
    /// drag re-renders the other images once it settles, not every tick.
    private func scheduleSiblingTemplateSync() {
        guard applyTemplateToAllImages, applyToAllImagesAvailable else { return }
        siblingSyncToken &+= 1
        let token = siblingSyncToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard token == siblingSyncToken else { return }   // superseded
            applyCurrentTemplateToOtherImages()
        }
    }

    /// Run any pending sibling sync immediately (before a session switch/save).
    private func flushSiblingTemplateSync() {
        guard applyTemplateToAllImages else { return }
        siblingSyncToken &+= 1   // cancel any pending debounce
        applyCurrentTemplateToOtherImages()
        // Callers (session switch) run this AFTER flushPendingDisplayRender, so
        // the renders it just queued must land here, before they read sessions.
        flushPendingSiblingRenders()
    }

    /// Copies the active image's background + effects (wallpaper, padding,
    /// corner radius, shadow, alignment, aspect ratio) onto every other open
    /// image, shifting each one's annotations to track the new template canvas
    /// and re-rendering it. Watermark, photo adjustments, crop, rotation and
    /// annotations stay per-image; PDF pages are skipped (they take no
    /// background). Mirrors `applyTemplate(_:toSession:)` but reads live @State
    /// instead of a preset and leaves the watermark untouched.
    private func applyCurrentTemplateToOtherImages() {
        let activeRatio = selectedEditorAspectRatio?.ratio
        for session in sessions
        where session.id != activeSessionID && !session.isPDF {
            // Already in step — nothing to shift or render. This is the common
            // case right after a template pick with "apply to all" on: the pick
            // has just set every sibling, and the templateSignature sync that
            // follows 150ms later used to re-render all of them a second time.
            if session.selectedWallpaper == selectedWallpaper
                && session.editorPadding == editorPadding
                && session.editorCornerRadius == editorCornerRadius
                && session.shadowIntensity == shadowIntensity
                && session.screenshotAlignment == screenshotAlignment
                && session.editorAspectRatioID == editorAspectRatioID {
                continue
            }
            let cropSize = session.screenshotCropRect.isEmpty
                ? (session.rawImage?.size ?? session.imagePixelSize)
                : session.screenshotCropRect.size
            let oldRatio = editorAspectRatios.first(where: { $0.id == session.editorAspectRatioID })?.ratio
            let oldOrigin: CGPoint = (session.selectedWallpaper != nil)
                ? screenshotOriginInTemplatedCanvas(
                    screenshotPixelSize: cropSize, padding: session.editorPadding,
                    aspectRatio: oldRatio, alignment: session.screenshotAlignment)
                : .zero
            let newOrigin: CGPoint = (selectedWallpaper != nil)
                ? screenshotOriginInTemplatedCanvas(
                    screenshotPixelSize: cropSize, padding: editorPadding,
                    aspectRatio: activeRatio, alignment: screenshotAlignment)
                : .zero
            let delta = CGPoint(x: newOrigin.x - oldOrigin.x, y: newOrigin.y - oldOrigin.y)
            if (delta.x != 0 || delta.y != 0), !session.annotations.isEmpty {
                session.annotations = session.annotations.map { ann in
                    var a = ann
                    a.startPoint = CGPoint(x: ann.startPoint.x + delta.x, y: ann.startPoint.y + delta.y)
                    a.endPoint = CGPoint(x: ann.endPoint.x + delta.x, y: ann.endPoint.y + delta.y)
                    if !ann.points.isEmpty {
                        a.points = ann.points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
                    }
                    return a
                }
            }
            session.selectedWallpaper = selectedWallpaper
            session.editorPadding = editorPadding
            session.editorCornerRadius = editorCornerRadius
            session.shadowIntensity = shadowIntensity
            session.screenshotAlignment = screenshotAlignment
            session.editorAspectRatioID = editorAspectRatioID
            if session.rawImage != nil {
                renderSessionDisplayInBackground(session)
            }
        }
    }

    /// The display-pipeline inputs for a NON-active session — the session-side
    /// twin of `displayRenderSpec()`, so both go through the one
    /// `composeDisplayImage` instead of a hand-kept copy of the pipeline.
    private func displayRenderSpec(for session: ImageSession) -> DisplayRenderSpec {
        DisplayRenderSpec(
            rotationSteps: session.rotationSteps,
            straightenAngle: session.straightenAngle,
            flipHorizontal: session.flipHorizontal,
            flipVertical: session.flipVertical,
            screenshotCropRect: session.screenshotCropRect,
            photoAdjustments: session.photoAdjustments,
            // Templates never apply to PDF pages (same guard as displayRenderSpec()).
            wallpaper: session.isPDF ? nil : session.selectedWallpaper,
            padding: session.editorPadding,
            cornerRadius: session.editorCornerRadius,
            aspectRatio: editorAspectRatios.first(where: { $0.id == session.editorAspectRatioID })?.ratio,
            shadowIntensity: session.shadowIntensity,
            alignment: session.screenshotAlignment,
            backingScale: displayBackingScale
        )
    }

    /// Writes a rendered display image into a non-active session — the
    /// session-side twin of `commitDisplayImage`.
    private func commitSessionDisplay(_ displayCG: CGImage, to session: ImageSession) {
        let size = CGSize(width: displayCG.width, height: displayCG.height)
        let nsImage = NSImage(size: size)
        nsImage.addRepresentation(NSBitmapImageRep(cgImage: displayCG))
        session.image = nsImage
        session.currentDisplayCGImage = displayCG
        session.imagePixelSize = size
        session.cropRect = CGRect(origin: .zero, size: size)
        session.generateThumbnail(from: nsImage)
    }

    /// Synchronous render of a non-active session: updates its display image,
    /// derived metadata, and thumbnail before returning. Supersedes any
    /// background render still owed for it.
    ///
    /// Runs on `displayRenderQueue` (`.sync`) like `applyDisplayImage`, so a
    /// session's TemplateRenderer caches are only ever touched by one render at
    /// a time — a background job for the same session may be mid-flight.
    private func renderSessionDisplay(_ session: ImageSession) {
        renderCoordinator.cancelSiblingRender(session.id)
        guard let rawImg = session.rawImage,
              let source = rawImg.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }
        let spec = displayRenderSpec(for: session)
        let baseTemplate = template
        let renderer = session.templateRenderer
        let context = ciContext
        let displayCG = Self.displayRenderQueue.sync {
            Self.composeDisplayImage(source: source, spec: spec, template: baseTemplate,
                                     renderer: renderer, ciContext: context)
        }
        commitSessionDisplay(displayCG, to: session)
    }

    /// Queues a render of a non-active session on `displayRenderQueue` instead
    /// of blocking the main thread — applying a template to N open images used
    /// to run N full renders on main before the UI could respond.
    ///
    /// Until it commits, the session's `image` is the previous look while its
    /// settings and annotations are already the new ones. Every reader of
    /// session display state calls `flushPendingDisplayRender()` first (switch,
    /// save, export, print, close, drag), and that renders anything still owed
    /// synchronously — keep that true for any new reader.
    private func renderSessionDisplayInBackground(_ session: ImageSession) {
        guard session.rawImage != nil else { return }
        renderCoordinator.requestSiblingRender(session.id)
        pumpSiblingRenders()
    }

    /// Starts the next owed sibling render. One job on the queue at a time, so
    /// the active image's renders (and any `.sync` flush) wait behind at most
    /// one sibling instead of the whole backlog. Inputs are read when the job
    /// STARTS, so a queued session always renders its latest state.
    private func pumpSiblingRenders() {
        while !renderCoordinator.siblingRenderInFlight,
              let next = renderCoordinator.nextSiblingRender() {
            let id = next.id, token = next.token
            guard id != activeSessionID,
                  let session = sessions.first(where: { $0.id == id }),
                  let source = session.rawImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            else {
                // Gone, now active (its own pipeline owns it), or not decoded.
                renderCoordinator.cancelSiblingRender(id)
                continue
            }
            let spec = displayRenderSpec(for: session)
            let baseTemplate = template
            let renderer = session.templateRenderer
            let context = ciContext
            renderCoordinator.siblingRenderInFlight = true
            Self.displayRenderQueue.async {
                let displayCG = Self.composeDisplayImage(source: source, spec: spec, template: baseTemplate,
                                                         renderer: renderer, ciContext: context)
                DispatchQueue.main.async {
                    renderCoordinator.siblingRenderInFlight = false
                    // Dropped if a newer request or a synchronous flush has
                    // superseded it — that one renders the current state.
                    if renderCoordinator.completeSiblingRender(id, token: token),
                       let session = sessions.first(where: { $0.id == id }) {
                        commitSessionDisplay(displayCG, to: session)
                    }
                    pumpSiblingRenders()
                }
            }
        }
    }

    /// Renders, synchronously, every sibling whose background render has not
    /// committed yet. Called from `flushPendingDisplayRender()`.
    private func flushPendingSiblingRenders() {
        for id in renderCoordinator.drainSiblingRenders() {
            // The active image is owned by its own pipeline; rendering it from
            // the session's (possibly stale) fields would overwrite it.
            guard id != activeSessionID,
                  let session = sessions.first(where: { $0.id == id }) else { continue }
            renderSessionDisplay(session)
        }
    }

    /// Decode the active session's image off the main thread. The UI stays
    /// responsive while the (potentially ~100ms) PNG decode runs in the
    /// background; results are dispatched back to main when ready.
    private func loadImage() {
        guard let session = activeSession else {
            imageLoadState = .failed
            return
        }
        let currentID = session.id
        let backingScale = displayBackingScale

        // The canvas shows a spinner until this load resolves. Both outcomes
        // (`applyLoaded` / `applyLoadFailure`) are reported back on main.
        imageLoadState = .loading

        // Restored Capture History session: the raw image is still in memory
        // (as a decoded bitmap or lossless PNG bytes) — rebuild the display
        // from it instead of re-decoding from disk. The disk file is NOT a
        // valid raw source here: a save-overwrite bakes annotations into it,
        // so reloading it would double-apply them.
        if !session.isPDF, let raw = session.rawImage,
           let rawCG = raw.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let metadata = session.metadata ?? ImageMetadata.load(from: session.imageURL)
            applyLoaded(image: raw, cgImage: rawCG, metadata: metadata, sessionID: currentID)
            return
        }
        if !session.isPDF, let data = session.rawImageData {
            let pointSize = session.rawImagePointSize
            let sessionMetadata = session.metadata
            let url = session.imageURL
            Self.imageLoadQueue.async {
                guard let rep = NSBitmapImageRep(data: data),
                      let cg = rep.cgImage
                else {
                    DispatchQueue.main.async { applyLoadFailure(sessionID: currentID) }
                    return
                }
                let size = pointSize == .zero
                    ? NSSize(width: cg.width, height: cg.height)
                    : NSSize(width: pointSize.width, height: pointSize.height)
                let nsImage = NSImage(size: size)
                nsImage.addRepresentation(NSBitmapImageRep(cgImage: cg))
                let metadata = sessionMetadata ?? ImageMetadata.load(from: url)
                DispatchQueue.main.async {
                    applyLoaded(image: nsImage, cgImage: cg, metadata: metadata, sessionID: currentID)
                }
            }
            return
        }

        // PDF path
        if let pdfSource = session.pdfPageSource {
            let sourceURL = pdfSource.sourceURL
            Self.imageLoadQueue.async {
                guard let cgImage = pdfSource.renderPage(backingScale: backingScale) else {
                    DispatchQueue.main.async { applyLoadFailure(sessionID: currentID) }
                    return
                }
                let metadata = ImageMetadata.load(from: sourceURL)
                let size = NSSize(width: cgImage.width, height: cgImage.height)
                let nsImage = NSImage(size: size)
                nsImage.addRepresentation(NSBitmapImageRep(cgImage: cgImage))
                DispatchQueue.main.async {
                    applyLoaded(image: nsImage, cgImage: cgImage, metadata: metadata, sessionID: currentID)
                }
            }
            return
        }

        // Non-PDF (image file on disk)
        let url = session.imageURL
        Self.imageLoadQueue.async {
            guard let nsImage = NSImage(contentsOf: url),
                  // Force decode here off the main thread.
                  let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
            else {
                DispatchQueue.main.async { applyLoadFailure(sessionID: currentID) }
                return
            }
            let metadata = ImageMetadata.load(from: url)
            DispatchQueue.main.async {
                applyLoaded(image: nsImage, cgImage: cgImage, metadata: metadata, sessionID: currentID)
            }
        }
    }

    /// Main-thread continuation for a `loadImage` that couldn't produce an image.
    /// Only surfaces the error if that session is still the active one — a failed
    /// background load for a session the user already left must not replace the
    /// canvas they're looking at.
    private func applyLoadFailure(sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        imageLoadState = .failed
    }

    /// Background queue for image decoding. Concurrent so multiple sessions can
    /// be pre-decoded in parallel if we ever add prefetch.
    private static let imageLoadQueue = DispatchQueue(
        label: "com.simplshot.imageLoad",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Main-thread continuation for `loadImage`. Writes the decoded image back
    /// to the originating session (so a later return-visit is instant), and if
    /// that session is still active, reflects into @State to trigger display.
    private func applyLoaded(image nsImage: NSImage, cgImage: CGImage, metadata: ImageMetadata, sessionID: UUID) {
        guard let originalSession = sessions.first(where: { $0.id == sessionID }) else { return }

        // Always populate the originating session so a later switch back is fast.
        originalSession.rawImage = nsImage
        originalSession.metadata = metadata
        originalSession.dpiScaleFactor = metadata.dpiScaleFactor
        // Initialize the crop to the full (rotated) image — but only for fresh
        // sessions. A session restored from Capture History arrives here with
        // its saved crop; resetting it would discard the user's crop.
        if originalSession.screenshotCropRect.isEmpty {
            let (sw, sh) = Self.rotatedDims(width: CGFloat(cgImage.width),
                                            height: CGFloat(cgImage.height),
                                            steps: originalSession.rotationSteps)
            originalSession.screenshotCropRect = CGRect(x: 0, y: 0, width: sw, height: sh)
        }

        if activeSessionID == sessionID {
            // Reflect into @State and trigger the active display pipeline.
            // dpiScaleFactor must be set before applyDisplayImage so the fit-scale
            // pass uses it, and before saveActiveSessionState so the @State value
            // (not a stale default) is the one persisted back to the session.
            rawImage = nsImage
            imageMetadata = metadata
            dpiScaleFactor = metadata.dpiScaleFactor
            screenshotCropRect = originalSession.screenshotCropRect
            applyDisplayImage(from: nsImage)
            imageLoadState = .ready
            saveActiveSessionState()
        } else {
            // User has navigated away. Pre-render the display image into the
            // session so that when they come back, no work is needed.
            renderSessionDisplay(originalSession)
        }
    }

    /// Coalesces display re-renders into a single request on the next runloop
    /// tick. Applying a template mutates ~7 @State properties at once, each
    /// firing its own onChange; without coalescing that would start ~7 renders.
    private func scheduleDisplayRefresh() {
        guard !displayRefreshScheduled else { return }
        displayRefreshScheduled = true
        DispatchQueue.main.async {
            displayRefreshScheduled = false
            startDisplayRender()
        }
    }

    /// Serial queue for display-pipeline renders (rotate → crop → adjust →
    /// template). Serial so the active session's TemplateRenderer caches are
    /// only ever touched by one render at a time; latest-wins via generations.
    private static let displayRenderQueue = DispatchQueue(
        label: "com.simplshot.displayRender",
        qos: .userInteractive
    )

    /// Snapshot of every input the display render reads, captured on the main
    /// thread so the background pass touches no @State.
    private struct DisplayRenderSpec {
        var rotationSteps: Int
        var straightenAngle: Double
        var flipHorizontal: Bool
        var flipVertical: Bool
        var screenshotCropRect: CGRect
        var photoAdjustments: PhotoAdjustments
        var wallpaper: WallpaperSource?
        var padding: Int
        var cornerRadius: Int
        var aspectRatio: Double?
        var shadowIntensity: Double
        var alignment: CanvasAlignment
        var backingScale: CGFloat
    }

    private func displayRenderSpec() -> DisplayRenderSpec {
        DisplayRenderSpec(
            rotationSteps: rotationSteps,
            straightenAngle: straightenAngle,
            flipHorizontal: flipHorizontal,
            flipVertical: flipVertical,
            screenshotCropRect: screenshotCropRect,
            photoAdjustments: photoAdjustments,
            wallpaper: isPDFSession ? nil : selectedWallpaper,
            padding: editorPadding,
            cornerRadius: editorCornerRadius,
            aspectRatio: selectedEditorAspectRatio?.ratio,
            shadowIntensity: shadowIntensity,
            alignment: screenshotAlignment,
            backingScale: displayBackingScale
        )
    }

    /// Starts a latest-wins background render of the display image, keeping the
    /// main thread free during slider drags. Stale queued requests are skipped
    /// before doing any work; each completed render commits atomically — the
    /// bitmap, the derived sizes, and the annotation shift snapshotted for it —
    /// so annotations can never move ahead of the image they are drawn over.
    private func startDisplayRender() {
        guard let rawImage else { return }
        guard let sourceCG = rawImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            // Non-bitmap source — the synchronous path has a fallback for it.
            applyDisplayImage(from: rawImage)
            return
        }

        let generation = renderCoordinator.advanceGeneration()
        renderCoordinator.hasUncommittedRender = true
        let shiftTarget = renderCoordinator.cumulativeShift
        let spec = displayRenderSpec()
        let renderer = templateRenderer
        let context = ciContext
        let baseTemplate = template

        Self.displayRenderQueue.async {
            // Superseded while queued — skip without rendering.
            guard renderCoordinator.isCurrent(generation) else { return }
            let displayCG = Self.composeDisplayImage(
                source: sourceCG,
                spec: spec,
                template: baseTemplate,
                renderer: renderer,
                ciContext: context
            )
            DispatchQueue.main.async {
                // Progressive latest-wins: commit anything newer than the last
                // commit (so the preview keeps updating mid-drag even when every
                // render is superseded before it finishes), drop renders that
                // lost to a newer commit (e.g. a synchronous flush).
                guard generation > renderCoordinator.lastCommittedGeneration else { return }
                renderCoordinator.lastCommittedGeneration = generation
                if renderCoordinator.isCurrent(generation) {
                    renderCoordinator.hasUncommittedRender = false
                }
                shiftAnnotations(by: renderCoordinator.takeShift(upTo: shiftTarget))
                commitDisplayImage(displayCG)
            }
        }
    }

    /// Synchronously completes any pending display work (accumulated annotation
    /// shift + in-flight background render) so @State reflects the freshest
    /// template settings. Call before exports, session switches, and geometry
    /// edits that read annotation positions.
    private func flushPendingDisplayRender() {
        // Other open images first: their settings and annotations may already
        // be ahead of a bitmap still rendering in the background, and every
        // caller of this is about to read session state.
        flushPendingSiblingRenders()
        guard renderCoordinator.isDirty, let rawImg = rawImage else { return }
        applyDisplayImage(from: rawImg)
    }

    /// Synchronous render + commit. Used by one-shot edits (crop, rotate,
    /// resize, image load) that need the result immediately. Also flushes any
    /// annotation shift the async pipeline still owes and supersedes in-flight
    /// background renders, so this path always commits the freshest state.
    private func applyDisplayImage(from source: NSImage) {
        shiftAnnotations(by: renderCoordinator.takeShift(upTo: renderCoordinator.cumulativeShift))
        renderCoordinator.lastCommittedGeneration = renderCoordinator.advanceGeneration()
        renderCoordinator.hasUncommittedRender = false

        guard let cgSourceOriginal = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            image = source
            currentDisplayCGImage = nil
            imagePixelSize = source.size
            cropRect = CGRect(origin: .zero, size: source.size)
            return
        }

        // Run on the render queue (synchronously) so the TemplateRenderer's
        // caches stay confined to one render at a time.
        let spec = displayRenderSpec()
        let displayCG = Self.displayRenderQueue.sync {
            Self.composeDisplayImage(
                source: cgSourceOriginal,
                spec: spec,
                template: template,
                renderer: templateRenderer,
                ciContext: ciContext
            )
        }
        commitDisplayImage(displayCG)
    }

    /// The display pipeline: rotation → non-destructive crop → photo
    /// adjustments → template compositing. Pure function of its inputs (no
    /// @State access) so it can run on the render queue.
    private static func composeDisplayImage(
        source cgSourceOriginal: CGImage,
        spec: DisplayRenderSpec,
        template: ScreenshotTemplate,
        renderer: TemplateRenderer,
        ciContext: CIContext
    ) -> CGImage {
        // Apply rotation FIRST so all subsequent geometry (crop, adjustments,
        // template) operates in the rotated coordinate space. screenshotCropRect
        // and annotations are also stored in this rotated-raw coord space.
        var cgSource = rotateCGImage90(cgSourceOriginal, steps: spec.rotationSteps, ciContext: ciContext)
            ?? cgSourceOriginal

        // Apply fine straighten after the 90° rotation, before crop. Expands the
        // canvas to the rotated bounding box (transparent corners), which the
        // auto-inscribed crop always excludes.
        if spec.straightenAngle != 0,
           let straightened = rotateCGImageArbitrary(cgSource, degrees: spec.straightenAngle, ciContext: ciContext) {
            cgSource = straightened
        }

        // Mirror before the crop, so screenshotCropRect and annotations keep a
        // 1:1 (unmirrored) mapping to what is displayed — `toggleFlip` mirrors
        // them once when a flag changes, and every consumer downstream, applyCrop
        // included, can go on treating display space as source space.
        if spec.flipHorizontal || spec.flipVertical,
           let flipped = flipCGImage(cgSource,
                                     horizontal: spec.flipHorizontal,
                                     vertical: spec.flipVertical,
                                     ciContext: ciContext) {
            cgSource = flipped
        }

        // Apply non-destructive crop to the (rotated) raw screenshot before compositing.
        var croppedCG = cgSource
        if !spec.screenshotCropRect.isEmpty {
            let fullBounds = CGRect(x: 0, y: 0,
                                    width: CGFloat(cgSource.width), height: CGFloat(cgSource.height))
            let clampedCrop = spec.screenshotCropRect.intersection(fullBounds)
            // Through the renderer so the same source + crop yields the same
            // CGImage instance — its flatten cache is keyed by identity.
            if !clampedCrop.isEmpty, clampedCrop != fullBounds,
               let cropped = renderer.croppedSource(cgSource, to: clampedCrop) {
                croppedCG = cropped
            }
        }

        // Apply photo adjustments (non-destructive CI filter chain).
        // Runs in Edit mode when any slider is non-default, but the result is
        // always available for export regardless of current mode.
        if !spec.photoAdjustments.isDefault {
            croppedCG = spec.photoAdjustments.apply(to: croppedCG, ciContext: ciContext)
        }

        var displayCG = croppedCG
        if let wallpaper = spec.wallpaper {
            // Build a template with the current editor slider values and selected wallpaper,
            // applied to the already-cropped screenshot (never the raw+wallpaper composite).
            var editorTemplate = template
            editorTemplate.padding = spec.padding
            editorTemplate.cornerRadius = spec.cornerRadius
            editorTemplate.wallpaperSource = wallpaper
            editorTemplate.watermarkSettings = WatermarkSettings()
            do {
                displayCG = try renderer.applyTemplate(
                    editorTemplate,
                    to: croppedCG,
                    backingScale: spec.backingScale,
                    targetAspectRatio: spec.aspectRatio,
                    shadowIntensity: spec.shadowIntensity,
                    alignment: spec.alignment
                )
            } catch {
                // The editor's state already says the template is applied, so
                // a silent fall-back to the bare image is a lie. A missing
                // wallpaper file no longer lands here (see
                // `TemplateRenderer.missingWallpaperPath`); this is context /
                // image allocation failing.
                NSLog("SimplShot: template render failed: \(error.localizedDescription)")
            }
        }
        return displayCG
    }

    /// Writes a rendered display image into @State in one transaction, keeping
    /// fitScale in step so the canvas doesn't re-fit on a later frame.
    private func commitDisplayImage(_ displayCG: CGImage) {
        let size = CGSize(width: displayCG.width, height: displayCG.height)
        let nsImage = NSImage(size: size)
        nsImage.addRepresentation(NSBitmapImageRep(cgImage: displayCG))
        image = nsImage
        currentDisplayCGImage = displayCG
        imagePixelSize = size
        // A render that lands while the crop tool is live must not stamp the full
        // canvas over the user's pending selection: with a wallpaper the canvas is
        // bigger than the croppable screenshot region, so the selection would jump
        // outside its own bounds (background included) until the next handle drag
        // re-clamped it. Keep it — the transform paths (toggleFlip / rotate) each
        // re-apply their own mapped selection immediately after this returns, and
        // the paths that *end* a crop set cropRect explicitly.
        let canvas = CGRect(origin: .zero, size: size)
        if isCropping {
            let kept = cropRect.intersection(canvas)
            cropRect = kept.isEmpty ? canvas : kept
        } else {
            cropRect = canvas
        }
        updateFitScale(viewSize: lastViewSize)
        reportMissingWallpaperIfNeeded()
        // Keep the active image's own thumbnail in step with its live display,
        // so the strip updates while you stay on the image (e.g. changing the
        // background) instead of only after switching away and back.
        scheduleActiveThumbnailRefresh()
    }

    /// Tells the user once when the background image behind the current template
    /// can't be loaded; the canvas is drawn with a plain gray stand-in so the
    /// layout (and annotation positions) still match the template.
    private func reportMissingWallpaperIfNeeded() {
        guard let missing = templateRenderer.missingWallpaperPath else {
            reportedMissingWallpaper = nil
            return
        }
        guard reportedMissingWallpaper != missing else { return }
        reportedMissingWallpaper = missing
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = String(localized: "Background image not found")
            alert.informativeText = String(localized: "The image for this background is missing or can't be read, so a plain gray background is shown instead. Choose another background.")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "OK"))
            if let window = hostingWindow {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    /// Debounced refresh of the active session's thumbnail from its current
    /// display image. Debounced because a slider drag commits many frames — only
    /// the last needs a new thumbnail. Skipped when no strip is shown.
    private func scheduleActiveThumbnailRefresh() {
        guard sessions.count > 1 else { return }
        activeThumbnailToken &+= 1
        let token = activeThumbnailToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard token == activeThumbnailToken, let active = activeSession else { return }
            active.generateThumbnail(from: image)
        }
    }

    // MARK: - Crop

    /// Commits an in-progress crop before anything reads the display image for
    /// export. Mid-crop the display isn't cropped yet — and with a wallpaper it
    /// is expanded to the full screenshot — so exporting it wrote the uncropped
    /// image. `applyCrop` already falls back to `cancelCrop` for an unchanged
    /// selection.
    private func commitPendingCrop() {
        guard isCropping else { return }
        applyCrop()
    }

    private func applyCrop() {
        flushPendingDisplayRender()

        // Fine straighten is applied here (no-wallpaper only — see the gating on
        // the sidebar slider). It composes the dial angle onto the cumulative
        // `straightenAngle`, recomputes `screenshotCropRect` in the new
        // straightened-from-raw space, and rotates annotations about the display
        // center so they stay glued. Handled separately and returns early.
        if straightenDialAngle != 0, selectedWallpaper == nil,
           let rawImg = rawImage,
           let rawCG = rawImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            applyStraightenCrop(rawCG: rawCG, rawImg: rawImg)
            return
        }

        // Compute the gradient offset so we can convert display-space cropRect
        // back to raw screenshot pixel space.
        let gradientOffset: CGPoint
        if selectedWallpaper != nil, !screenshotCropRect.isEmpty {
            gradientOffset = screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: screenshotCropRect.size,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        } else {
            gradientOffset = .zero
        }

        // Convert the display-space crop rect to raw-screenshot-relative coords.
        let rawRelativeCrop = CGRect(
            x: cropRect.minX - gradientOffset.x,
            y: cropRect.minY - gradientOffset.y,
            width: cropRect.width,
            height: cropRect.height
        )

        // If the crop covers the full current screenshot or is unchanged, cancel crop mode
        // (restore pre-crop state) instead of leaving annotations stranded in full-image coords.
        let currentScreenshotBounds = CGRect(origin: .zero, size: screenshotCropRect.size)
        guard rawRelativeCrop != currentScreenshotBounds,
              !rawRelativeCrop.isEmpty
        else {
            cancelCrop()
            return
        }

        // Clamp to current screenshot bounds.
        let clampedRawRelative = rawRelativeCrop.intersection(currentScreenshotBounds)
        guard !clampedRawRelative.isEmpty else {
            cancelCrop()
            return
        }

        // Build the new screenshotCropRect in original raw image pixel space.
        let newScreenshotCropRect = CGRect(
            x: screenshotCropRect.minX + clampedRawRelative.minX,
            y: screenshotCropRect.minY + clampedRawRelative.minY,
            width: clampedRawRelative.width,
            height: clampedRawRelative.height
        )

        guard newScreenshotCropRect != screenshotCropRect else {
            cancelCrop()
            return
        }

        // Push the pre-crop state captured in enterCropMode() so undo restores the
        // correct cropped image (not the expanded full-image intermediate state).
        if let snapshot = preCropSnapshot {
            pushUndoSnapshot(snapshot)
            preCropSnapshot = nil
        } else {
            pushUndo()
        }

        // Compute annotation shift: accounts for both crop origin movement and
        // any change in the gradient offset (which can shift if aspect ratio is used).
        let newGradientOffset: CGPoint
        if selectedWallpaper != nil {
            newGradientOffset = screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: newScreenshotCropRect.size,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        } else {
            newGradientOffset = .zero
        }

        let annotationShift = CGPoint(
            x: (newGradientOffset.x - gradientOffset.x) - clampedRawRelative.minX,
            y: (newGradientOffset.y - gradientOffset.y) - clampedRawRelative.minY
        )
        shiftAnnotations(by: annotationShift)

        // Update the non-destructive crop rect and re-render.
        // rawImage is never modified — gradient + crop are applied in applyDisplayImage.
        screenshotCropRect = newScreenshotCropRect
        if let rawImg = rawImage {
            applyDisplayImage(from: rawImg)
        }

        isCropping = false
        // The crop is committed — the selection covers the whole new canvas again.
        cropRect = CGRect(origin: .zero, size: imagePixelSize)
        currentTool = .select
    }

    /// Bakes the fine straighten (`straightenDialAngle`) together with the crop
    /// rectangle. No-wallpaper path only, so the displayed image equals the
    /// screenshot and there is no gradient offset to account for.
    ///
    /// Coordinate model (all sizes in image pixels):
    /// - `D`        — current displayed (cropped) screenshot = `imagePixelSize`.
    /// - `D0`       — raw image after the 90° rotation (opaque base).
    /// - `O_old`    — full straightened image at the *old* angle = bbox(D0, old).
    /// - `O_new`    — full straightened image at the *new* angle = bbox(D0, new).
    /// - `C`        — old `screenshotCropRect` (region of `O_old` shown as `D`).
    /// The visible crop maps to `O_new` by a pure translation `c' − D.center`,
    /// where `c'` is the rotated image of `C`'s center.
    private func applyStraightenCrop(rawCG: CGImage, rawImg: NSImage) {
        let dial = straightenDialAngle
        // The mirror is applied AFTER the straighten, and mirror ∘ rotate(φ) ==
        // rotate(−φ) ∘ mirror. So under a single-axis flip the dial the user
        // scrubbed clockwise has to be *stored* counter-clockwise, or the baked
        // pixels tilt the opposite way from the live preview. Two flips are a
        // 180° rotation, which preserves handedness. Everything below stays in
        // display space and is unaffected — only the stored angle conjugates.
        let mirrored = flipHorizontal != flipVertical
        let newAngle = straightenAngle + (mirrored ? -dial : dial)

        let D = imagePixelSize
        let dCenter = CGPoint(x: D.width / 2, y: D.height / 2)

        let (d0w, d0h) = Self.rotatedDims(width: CGFloat(rawCG.width),
                                          height: CGFloat(rawCG.height),
                                          steps: rotationSteps)
        let d0 = CGSize(width: d0w, height: d0h)
        let oOld = Self.rotatedBoundingBoxSize(d0, degrees: straightenAngle)
        let oNew = Self.rotatedBoundingBoxSize(d0, degrees: newAngle)

        let cRect = screenshotCropRect.isEmpty
            ? CGRect(origin: .zero, size: oOld)
            : screenshotCropRect
        let cCenter = CGPoint(x: cRect.midX, y: cRect.midY)

        // c' = rotate(C.center − O_old.center, dial) + O_new.center
        let rotatedOffset = Self.rotatePointAboutCenter(
            CGPoint(x: cCenter.x - oOld.width / 2, y: cCenter.y - oOld.height / 2),
            degrees: dial, center: .zero)
        let cPrime = CGPoint(x: rotatedOffset.x + oNew.width / 2,
                             y: rotatedOffset.y + oNew.height / 2)

        // New crop in O_new space = the user's cropRect translated by (c' − D.center).
        let shift = CGPoint(x: cPrime.x - dCenter.x, y: cPrime.y - dCenter.y)
        var newCrop = cropRect.offsetBy(dx: shift.x, dy: shift.y)
        // Clamp into the new straightened image bounds.
        let oNewBounds = CGRect(origin: .zero, size: oNew)
        newCrop = newCrop.intersection(oNewBounds)
        guard !newCrop.isEmpty else { cancelCrop(); return }

        // Push pre-straighten state for undo (captured in enterCropMode).
        if let snapshot = preCropSnapshot {
            pushUndoSnapshot(snapshot)
            preCropSnapshot = nil
        } else {
            pushUndo()
        }

        // Rotate each annotation about the display center by the dial angle, then
        // translate into the new crop's origin: a' = rotate(a) − cropRect.origin.
        let cropOrigin = cropRect.origin
        annotations = annotations.map { ann in
            var a = ann
            let remap: (CGPoint) -> CGPoint = { p in
                let r = Self.rotatePointAboutCenter(p, degrees: dial, center: dCenter)
                return CGPoint(x: r.x - cropOrigin.x, y: r.y - cropOrigin.y)
            }
            a.startPoint = remap(ann.startPoint)
            a.endPoint = remap(ann.endPoint)
            if !ann.points.isEmpty { a.points = ann.points.map(remap) }
            // A text bubble turns with the picture (dial is clockwise on screen,
            // like Annotation.rotation).
            if ann.tool == .text { a.rotation = ann.rotation + CGFloat(dial * .pi / 180) }
            return a
        }
        selectedAnnotationID = nil

        straightenAngle = newAngle
        screenshotCropRect = newCrop
        applyDisplayImage(from: rawImg)
        saveActiveSessionState()

        straightenDialAngle = 0
        isAdjustingCrop = false
        isCropping = false
        cropRect = CGRect(origin: .zero, size: imagePixelSize)
        currentTool = .select
    }

    /// Expands the display to the full uncropped image and positions the crop rect
    /// over the previously-cropped region so the user can readjust from the original.
    private func enterCropMode() {
        flushPendingDisplayRender()

        // Each crop session starts unconstrained, in landscape orientation.
        cropAspectPreset = .free
        cropAspectPortrait = false
        // Fine straighten is adjusted fresh each crop session.
        straightenDialAngle = 0
        isAdjustingCrop = false
        guard let rawImg = rawImage,
              let cg = rawImg.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            cropRect = screenshotBoundsInDisplay
            return
        }


        // Capture the pre-crop state for correct undo (before any state changes).
        preCropSnapshot = EditorSnapshot(
            annotations: annotations,
            image: image,
            rawImage: rawImage,
            selectedWallpaper: selectedWallpaper,
            imagePixelSize: imagePixelSize,
            cropRect: cropRect,
            screenshotCropRect: screenshotCropRect,
            photoAdjustments: photoAdjustments,
            rotationSteps: rotationSteps,
            straightenAngle: straightenAngle,
            flipHorizontal: flipHorizontal,
            flipVertical: flipVertical
        )

        // Remember the current crop so cancel can restore it.
        preCropScreenshotCropRect = screenshotCropRect

        // screenshotCropRect is in rotated-raw dims, so swap if rotation is odd.
        let (rotW, rotH) = Self.rotatedDims(width: CGFloat(cg.width),
                                            height: CGFloat(cg.height),
                                            steps: rotationSteps)
        let fullBounds = CGRect(x: 0, y: 0, width: rotW, height: rotH)

        if selectedWallpaper == nil {
            cropRect = CGRect(origin: .zero, size: imagePixelSize)
            return
        }

        // Compute the old gradient offset (before expanding).
        let oldGradientOffset: CGPoint
        if selectedWallpaper != nil, !screenshotCropRect.isEmpty {
            oldGradientOffset = screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: screenshotCropRect.size,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        } else {
            oldGradientOffset = .zero
        }

        // Expand to full image.
        screenshotCropRect = fullBounds
        applyDisplayImage(from: rawImg)

        // Compute the new gradient offset (after expanding to full image).
        let newGradientOffset: CGPoint
        if selectedWallpaper != nil {
            newGradientOffset = screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: fullBounds.size,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        } else {
            newGradientOffset = .zero
        }

        // Shift annotations so they stay anchored to the screenshot content.
        let annotationShift = CGPoint(
            x: (newGradientOffset.x - oldGradientOffset.x) + preCropScreenshotCropRect.minX,
            y: (newGradientOffset.y - oldGradientOffset.y) + preCropScreenshotCropRect.minY
        )
        if annotationShift.x != 0 || annotationShift.y != 0 {
            shiftAnnotations(by: annotationShift)
        }

        // Position the crop rect over the old cropped region in the new display.
        cropRect = CGRect(
            x: newGradientOffset.x + preCropScreenshotCropRect.minX,
            y: newGradientOffset.y + preCropScreenshotCropRect.minY,
            width: preCropScreenshotCropRect.width,
            height: preCropScreenshotCropRect.height
        )
    }

    private func cancelCrop() {
        flushPendingDisplayRender()

        // Discard any in-progress straighten — nothing is committed on cancel.
        straightenDialAngle = 0
        isAdjustingCrop = false

        if selectedWallpaper == nil, screenshotCropRect == preCropScreenshotCropRect {
            cropRect = CGRect(origin: .zero, size: imagePixelSize)
            preCropSnapshot = nil
            isCropping = false
            currentTool = .select
            return
        }

        // Compute gradient offset for the full image (current crop-mode state).
        let fullGradientOffset: CGPoint
        if selectedWallpaper != nil, !screenshotCropRect.isEmpty {
            fullGradientOffset = screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: screenshotCropRect.size,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        } else {
            fullGradientOffset = .zero
        }

        // Restore the pre-crop-mode crop and re-render.
        screenshotCropRect = preCropScreenshotCropRect
        if let rawImg = rawImage {
            applyDisplayImage(from: rawImg)
        }

        // Compute gradient offset for the restored crop.
        let restoredGradientOffset: CGPoint
        if selectedWallpaper != nil, !screenshotCropRect.isEmpty {
            restoredGradientOffset = screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: screenshotCropRect.size,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        } else {
            restoredGradientOffset = .zero
        }

        // Shift annotations back to match the restored display.
        let annotationShift = CGPoint(
            x: (restoredGradientOffset.x - fullGradientOffset.x) - preCropScreenshotCropRect.minX,
            y: (restoredGradientOffset.y - fullGradientOffset.y) - preCropScreenshotCropRect.minY
        )
        if annotationShift.x != 0 || annotationShift.y != 0 {
            shiftAnnotations(by: annotationShift)
        }

        cropRect = CGRect(origin: .zero, size: imagePixelSize)
        preCropSnapshot = nil
        isCropping = false
        currentTool = .select
    }

    // MARK: - Resize

    private func resizeImage(toWidth targetWidth: Int, height targetHeight: Int) {
        flushPendingDisplayRender()
        guard let rawImg = rawImage,
              let srcCG = rawImg.cgImage(forProposedRect: nil, context: nil, hints: nil),
              imagePixelSize.width > 0, imagePixelSize.height > 0,
              targetWidth > 0, targetHeight > 0
        else { return }

        // scaleX/scaleY are in display (rotated) space. The raw bitmap is
        // unrotated, so for odd quarter-turns its axes are swapped relative to
        // the display: the displayed width corresponds to the source height.
        let scaleX = CGFloat(targetWidth) / imagePixelSize.width
        let scaleY = CGFloat(targetHeight) / imagePixelSize.height
        let (srcScaleX, srcScaleY) = rotationSteps % 2 == 0 ? (scaleX, scaleY) : (scaleY, scaleX)
        let newW = max(1, Int((CGFloat(srcCG.width) * srcScaleX).rounded()))
        let newH = max(1, Int((CGFloat(srcCG.height) * srcScaleY).rounded()))

        let colorSpace = srcCG.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let scaledCG = {
            ctx.interpolationQuality = .high
            ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: newW, height: newH))
            return ctx.makeImage()
        }() else { return }

        pushUndo()

        annotations = annotations.map { ann in
            var a = ann
            a.startPoint = CGPoint(x: ann.startPoint.x * scaleX, y: ann.startPoint.y * scaleY)
            a.endPoint   = CGPoint(x: ann.endPoint.x * scaleX,   y: ann.endPoint.y * scaleY)
            if !ann.points.isEmpty {
                a.points = ann.points.map { CGPoint(x: $0.x * scaleX, y: $0.y * scaleY) }
            }
            // fontSize and textWidth are stored in image-pixel space (unlike
            // strokeWidth, which is logical points), so they must scale with
            // the image or text bubbles change size relative to the content.
            a.style.fontSize = ann.style.fontSize * min(scaleX, scaleY)
            if let w = ann.textWidth {
                a.textWidth = w * scaleX
            }
            return a
        }

        screenshotCropRect = CGRect(
            x: screenshotCropRect.minX * scaleX,
            y: screenshotCropRect.minY * scaleY,
            width: screenshotCropRect.width * scaleX,
            height: screenshotCropRect.height * scaleY
        )

        let scaledNSImage = NSImage(size: NSSize(width: newW, height: newH))
        scaledNSImage.addRepresentation(NSBitmapImageRep(cgImage: scaledCG))
        rawImage = scaledNSImage
        applyDisplayImage(from: scaledNSImage)
    }

    // MARK: - Annotation Helpers

    /// Queues a template-driven annotation shift to be applied atomically with
    /// the next display commit (async render or synchronous flush), so the
    /// annotations never move ahead of the bitmap they are drawn over — the
    /// cause of the visible "shift, then settle" while dragging the padding
    /// slider.
    private func deferAnnotationShift(by delta: CGPoint) {
        renderCoordinator.cumulativeShift.x += delta.x
        renderCoordinator.cumulativeShift.y += delta.y
    }

    /// Shifts all annotation points by `delta` in both X and Y (image pixel space).
    /// Used to keep annotations anchored to screenshot content when the template
    /// padding is added or removed (which expands/shrinks the canvas uniformly).
    private func shiftAnnotations(by delta: CGPoint) {
        guard !annotations.isEmpty, delta != .zero else { return }
        annotations = annotations.map { ann in
            var shifted = ann
            shifted.startPoint = CGPoint(x: ann.startPoint.x + delta.x,
                                         y: ann.startPoint.y + delta.y)
            shifted.endPoint   = CGPoint(x: ann.endPoint.x + delta.x,
                                         y: ann.endPoint.y + delta.y)
            if !ann.points.isEmpty {
                shifted.points = ann.points.map {
                    CGPoint(x: $0.x + delta.x, y: $0.y + delta.y)
                }
            }
            return shifted
        }
    }

    /// Returns the screenshot's top-left origin inside the templated canvas (image-pixel space).
    /// `screenshotPixelSize` must be the actual CGImage pixel dimensions of the (possibly cropped) screenshot.
    private func screenshotOriginInTemplatedCanvas(
        screenshotPixelSize: CGSize,
        padding: Int,
        aspectRatio: Double?,
        alignment: CanvasAlignment = .middleCenter
    ) -> CGPoint {
        let screenshotW = screenshotPixelSize.width
        let screenshotH = screenshotPixelSize.height
        let paddingPixels = CGFloat(padding) * displayBackingScale

        // Per-side padding: an edge-aligned side sits flush (no padding) and
        // the canvas shrinks by that side's padding so the other sides stay
        // even. Mirror of TemplateRenderer.applyTemplate — keep in sync.
        let padLeft   = alignment.horizontalFraction == 0 ? 0 : paddingPixels
        let padRight  = alignment.horizontalFraction == 1 ? 0 : paddingPixels
        let padTop    = alignment.verticalFraction   == 0 ? 0 : paddingPixels
        let padBottom = alignment.verticalFraction   == 1 ? 0 : paddingPixels

        let baseW = screenshotW + padLeft + padRight
        let baseH = screenshotH + padTop + padBottom

        var canvasW = baseW
        var canvasH = baseH

        if let ratio = aspectRatio, ratio > 0 {
            let current = baseW / baseH
            if current < ratio {
                canvasW = baseH * ratio
            } else if current > ratio {
                canvasH = baseW / ratio
            }
        }

        let totalSpaceX = canvasW - screenshotW
        let totalSpaceY = canvasH - screenshotH
        return CGPoint(
            x: totalSpaceX * alignment.horizontalFraction,
            y: totalSpaceY * alignment.verticalFraction
        )
    }

    private func aspectRatioValue(for id: UUID?) -> Double? {
        guard let id else { return nil }
        return editorAspectRatios.first(where: { $0.id == id })?.ratio
    }

    private func normalizedAspectRatioID(_ id: UUID?) -> UUID? {
        guard let id else { return nil }
        return editorAspectRatios.contains(where: { $0.id == id }) ? id : nil
    }

    private func applyEditorTemplate(_ template: EditorTemplatePreset) {
        // One authoritative annotation shift for the whole template change,
        // computed old-state → template-state BEFORE any writes. The
        // per-property onChange handlers each compute their delta with the
        // OTHER properties already at their new values, so their sum does not
        // telescope to origin(new) − origin(old) when a template changes
        // several origin-affecting properties at once (padding, aspect ratio
        // and alignment couple inside screenshotOriginInTemplatedCanvas) —
        // annotations would land offset. The handlers skip their shifts while
        // isApplyingTemplatePreset is set.
        let newAspectID = normalizedAspectRatioID(template.aspectRatioID)
        // A PDF page renders without the template (displayRenderSpec forces its
        // wallpaper to nil), so its canvas doesn't move and neither may its
        // annotations.
        if let rawImage, !isPDFSession {
            let cropSize = screenshotCropRect.isEmpty ? rawImage.size : screenshotCropRect.size
            let oldOrigin: CGPoint = selectedWallpaper != nil
                ? screenshotOriginInTemplatedCanvas(
                    screenshotPixelSize: cropSize, padding: editorPadding,
                    aspectRatio: selectedEditorAspectRatio?.ratio, alignment: screenshotAlignment)
                : .zero
            let newOrigin: CGPoint = template.wallpaperSource != nil
                ? screenshotOriginInTemplatedCanvas(
                    screenshotPixelSize: cropSize, padding: template.padding,
                    aspectRatio: aspectRatioValue(for: newAspectID), alignment: template.alignment)
                : .zero
            deferAnnotationShift(by: CGPoint(x: newOrigin.x - oldOrigin.x, y: newOrigin.y - oldOrigin.y))
        }

        isApplyingTemplatePreset = true
        selectedWallpaper = template.wallpaperSource
        editorPadding = template.padding
        editorCornerRadius = template.cornerRadius
        shadowIntensity = template.shadowIntensity
        screenshotAlignment = template.alignment
        editorAspectRatioID = newAspectID
        watermarkSettings = template.watermarkSettings
        // Clear on the next runloop tick — after SwiftUI has fired the
        // onChange observers for the writes above (same pattern as
        // isRestoringSession in restoreSessionState).
        DispatchQueue.main.async {
            isApplyingTemplatePreset = false
        }
    }

    private func overwriteSelectedTemplate() {
        guard let selectedTemplate = windowTemplate
        else { return }

        let alert = NSAlert()
        alert.messageText = String(localized: "Save Template?")
        alert.informativeText = String(localized: "Save the current setup to \"\(selectedTemplate.name)\"?")
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        saveCurrentTemplateSetup()
    }

    private func saveCurrentTemplateSetup() {
        guard let appSettings,
              let id = windowTemplateID,
              let index = appSettings.editorTemplates.firstIndex(where: { $0.id == id })
        else { return }

        var templates = appSettings.editorTemplates
        templates[index].wallpaperSource = selectedWallpaper
        templates[index].padding = editorPadding
        templates[index].cornerRadius = editorCornerRadius
        templates[index].shadowIntensity = shadowIntensity
        templates[index].aspectRatioID = editorAspectRatioID
        templates[index].alignment = screenshotAlignment
        templates[index].watermarkSettings = watermarkSettings
        appSettings.editorTemplates = templates
    }

    private func saveAsNewTemplate() {
        guard let appSettings else { return }

        let alert = NSAlert()
        alert.messageText = String(localized: "Save Template")
        alert.informativeText = String(localized: "Enter a name for this template.")
        alert.alertStyle = .informational

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.stringValue = suggestedTemplateName(existing: appSettings.editorTemplates.map(\.name))
        alert.accessoryView = input

        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        let template = EditorTemplatePreset(
            name: name,
            wallpaperSource: selectedWallpaper,
            padding: editorPadding,
            cornerRadius: editorCornerRadius,
            shadowIntensity: shadowIntensity,
            aspectRatioID: editorAspectRatioID,
            alignment: screenshotAlignment,
            watermarkSettings: watermarkSettings
        )
        appSettings.editorTemplates.append(template)
        appSettings.selectedEditorTemplateID = template.id
        windowTemplateID = template.id
    }

    private func suggestedTemplateName(existing names: [String]) -> String {
        let base = String(localized: "My template")
        guard names.contains(base) else { return base }
        var index = 2
        while names.contains("\(base) \(index)") {
            index += 1
        }
        return "\(base) \(index)"
    }

    // MARK: - Delete

    private func deleteSelected() {
        guard let id = selectedAnnotationID,
              let idx = annotations.firstIndex(where: { $0.id == id })
        else { return }

        pushUndo()
        annotations.remove(at: idx)
        selectedAnnotationID = nil
    }

    private func nudgeSelectedAnnotation(by delta: CGSize) {
        guard let id = selectedAnnotationID,
              let idx = annotations.firstIndex(where: { $0.id == id })
        else { return }

        pushUndo()
        annotations[idx].startPoint.x += delta.width
        annotations[idx].startPoint.y += delta.height
        annotations[idx].endPoint.x += delta.width
        annotations[idx].endPoint.y += delta.height
        if !annotations[idx].points.isEmpty {   // freeDraw stroke / angle vertex
            annotations[idx].points = annotations[idx].points.map {
                CGPoint(x: $0.x + delta.width, y: $0.y + delta.height)
            }
        }
    }

    /// Whether a PDF page in this window currently has text selected. ⌘C then
    /// belongs to `_PDFPageNSView`'s text copy, so the image-copy shortcut steps
    /// aside. The page view isn't necessarily first responder (it handles ⌘C via
    /// `performKeyEquivalent`), hence the hierarchy walk — only reached on an
    /// actual shortcut match, so it costs nothing in the common case.
    private func pdfTextSelectionActive() -> Bool {
        guard isPDFSession, let root = hostingWindow?.contentView else { return false }
        func scan(_ view: NSView) -> Bool {
            if let page = view as? _PDFPageNSView, page.hasTextSelection { return true }
            return view.subviews.contains(where: scan)
        }
        return scan(root)
    }

    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // PDF find shortcuts — handled before the text-field passthrough so
            // Esc / ⌘G work even while the find field has focus.
            if isPDFSession, let win = hostingWindow, event.window === win {
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let key = event.charactersIgnoringModifiers?.lowercased()
                if mods == .command, key == "f" { showFindBar(); return nil }
                if mods == .command, key == "i" { showPDFInfo = true; return nil }
                if isFindBarVisible {
                    if event.keyCode == 53 { closeFindBar(); return nil }            // Esc
                    if mods == .command, key == "g" { findNext(); return nil }       // ⌘G
                    if mods == [.command, .shift], key == "g" { findPrevious(); return nil } // ⌘⇧G
                }
            }

            // Don't steal events from text editing fields.
            if let firstResponder = event.window?.firstResponder {
                if firstResponder is NSTextView || firstResponder is NSTextField {
                    return event
                }
            }

            // Save & Copy (⌘C by default, rebindable in Settings ▸ Shortcuts).
            // Same action as the toolbar button. Handled here rather than as a
            // KeyboardShortcuts handler on purpose: that would register a global
            // Carbon hotkey and swallow ⌘C system-wide. A local monitor runs
            // before main-menu key equivalents, so this also wins over the
            // standard Edit ▸ Copy item.
            if let win = hostingWindow, event.window === win,
               let recorded = KeyboardShortcuts.getShortcut(for: .copyToClipboard),
               KeyboardShortcuts.Shortcut(event: event) == recorded,
               !pdfTextSelectionActive() {
                performPrimaryAction()
                return nil
            }

            // Ignore when using command/option/control modified shortcuts.
            let blockedModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
            let hasBlockedModifier = !event.modifierFlags.intersection(blockedModifiers).isEmpty

            // Cmd+1/2/3 → switch editor mode by visible segment position.
            // For PDFs the Edit segment is hidden, so Cmd+2 = View and Cmd+3 unbound.
            let isCmdOnly = event.modifierFlags
                .intersection([.command, .option, .control, .shift]) == [.command]
            if isCmdOnly,
               let win = hostingWindow,
               event.window === win,
               event.keyCode == 18 || event.keyCode == 19 || event.keyCode == 20 {
                let modes: [EditorMode] = isPDFSession ? [.annotate, .view] : [.annotate, .edit, .view]
                let index: Int
                switch event.keyCode {
                case 18: index = 0
                case 19: index = 1
                case 20: index = 2
                default: index = -1
                }
                if index >= 0 && index < modes.count, !isCropping {
                    editorMode = modes[index]
                    return nil
                }
                // Out of range (e.g. Cmd+3 in PDF mode) — swallow rather than passing through
                // so it can't fall into some other shortcut.
                return nil
            }

            // Esc → put the armed tool away and drop the selection. Tools that
            // change the pointer (the sticker's emoji cursor) or keep placing on
            // every click need a way out that isn't "find the Select button".
            // Crop is left alone — it has its own Cancel, and swallowing Esc
            // here would take that key away from it.
            if event.keyCode == 53, !hasBlockedModifier, !isCropping,
               let win = hostingWindow, event.window === win,
               editorMode == .annotate {
                currentTool = .select
                selectedAnnotationID = nil
                return nil
            }

            // Backspace (51) or forward-delete (117) → delete selected annotation.
            // Scope to this editor's window: every editor installs its own local
            // monitor, so without this check a Delete in any window of the app
            // would delete the selection in every open editor.
            if event.keyCode == 51 || event.keyCode == 117 {
                if hasBlockedModifier { return event }
                guard let win = hostingWindow, event.window === win else { return event }
                deleteSelected()
                return nil
            }

            // Arrow keys → nudge selected annotation, or navigate sessions.
            let isArrow = event.keyCode == 123 || event.keyCode == 124
                || event.keyCode == 125 || event.keyCode == 126
            if isArrow,
               let win = hostingWindow,
               event.window === win {
                // Nudge selected annotation (shift = 10px, otherwise 1px)
                let shiftOnly = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
                if shiftOnly,
                   editorMode == .annotate,
                   selectedAnnotationID != nil {
                    let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
                    var nudge = CGSize.zero
                    switch event.keyCode {
                    case 123: nudge.width = -step  // left
                    case 124: nudge.width =  step  // right
                    case 126: nudge.height = -step // up
                    case 125: nudge.height =  step // down
                    default: break
                    }
                    nudgeSelectedAnnotation(by: nudge)
                    return nil
                }
                // Fall through to session navigation
                if !hasBlockedModifier, sessions.count > 1 {
                    switch event.keyCode {
                    case 123, 126:  // left, up → previous
                        goToAdjacentSession(-1)
                    case 124, 125:  // right, down → next
                        goToAdjacentSession(1)
                    default: break
                    }
                    return nil
                }
            }

            // PDF page-navigation keys: Home/End, Page Up/Down, and Space /
            // ⇧Space (Space only in View mode, where it's unambiguous).
            if isPDFSession, let win = hostingWindow, event.window === win {
                let onlyShift = event.modifierFlags
                    .intersection([.command, .option, .control]).isEmpty
                switch event.keyCode {
                case 115: goToPDFPageNumber(1); return nil                             // Home
                case 119: goToPDFPageNumber(pdfDocument?.pageCount ?? 1); return nil    // End
                case 116: goToAdjacentPDFPage(-1); return nil                          // Page Up
                case 121: goToAdjacentPDFPage(1); return nil                           // Page Down
                case 49 where onlyShift && editorMode == .view:                        // Space
                    goToAdjacentPDFPage(event.modifierFlags.contains(.shift) ? -1 : 1)
                    return nil
                default: break
                }
            }

            return event
        }

        guard magnifyMonitor == nil else { return }
        magnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { event in
            guard let win = hostingWindow, event.window === win else { return event }
            handleMagnifyEvent(event)
            return event
        }

        // A mouse wheel, or ⌘/⌃ + any scroll, zooms about the cursor through
        // the same anchored step as a trackpad pinch. Unmodified trackpad /
        // Magic Mouse scrolls (precise deltas) keep panning, ⇧-wheel keeps
        // scrolling sideways, and PDFs keep the plain wheel for scrolling and
        // page flips.
        guard scrollZoomMonitor == nil else { return }
        scrollZoomMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let modified = !event.modifierFlags.intersection([.command, .control]).isEmpty
            let plainWheel = !modified && !event.hasPreciseScrollingDeltas
                && !event.modifierFlags.contains(.shift) && !isPDFSession
            guard modified || plainWheel,
                  let win = hostingWindow, event.window === win,
                  let scrollView = canvasScrollView(at: event.locationInWindow),
                  scrollView.bounds.contains(scrollView.convert(event.locationInWindow, from: nil))
            else { return event }
            // The plain wheel must be on the canvas itself, not on something
            // drawn over it that wants the scroll.
            if plainWheel {
                guard let content = win.contentView, let frameView = content.superview,
                      let hit = content.hitTest(frameView.convert(event.locationInWindow, from: nil)),
                      hit.isDescendant(of: scrollView)
                else { return event }
            }
            var dy = event.scrollingDeltaY
            // A tilt or thumb wheel still scrolls sideways.
            if plainWheel, dy == 0 || abs(dy) < abs(event.scrollingDeltaX) { return event }
            guard dy != 0 else { return nil }
            // A slow wheel notch can report a fraction of a line; count it as
            // a whole one. A trackpad reports many small precise units.
            if !event.hasPreciseScrollingDeltas { dy = dy < 0 ? min(dy, -1) : max(dy, 1) }
            let perUnit: CGFloat = event.hasPreciseScrollingDeltas ? 0.01 : 0.08
            applyZoomInput(locationInWindow: event.locationInWindow,
                           magnification: min(max(dy * perUnit, -0.5), 0.5))
            return nil
        }

        // Middle-button drag pans whenever the canvas is bigger than its view.
        guard middleMouseMonitor == nil else { return }
        middleMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.otherMouseDown, .otherMouseDragged, .otherMouseUp]
        ) { event in
            guard event.buttonNumber == 2,
                  let win = hostingWindow, event.window === win
            else { return event }

            switch event.type {
            case .otherMouseDown:
                guard let scrollView = canvasScrollView(at: event.locationInWindow),
                      scrollView.bounds.contains(scrollView.convert(event.locationInWindow, from: nil)),
                      let document = scrollView.documentView,
                      document.frame.width > scrollView.contentView.bounds.width + 1
                        || document.frame.height > scrollView.contentView.bounds.height + 1
                else { return event }
                middleMouseDragOrigin = event.locationInWindow
                middleMouseScrollOrigin = scrollView.contentView.bounds.origin
                NSCursor.closedHand.push()
                return nil
            case .otherMouseDragged:
                guard let dragOrigin = middleMouseDragOrigin,
                      let scrollOrigin = middleMouseScrollOrigin,
                      let scrollView = nsScrollView else { return event }
                let clipView = scrollView.contentView
                var proposed = clipView.bounds
                proposed.origin = NSPoint(
                    x: scrollOrigin.x - (event.locationInWindow.x - dragOrigin.x),
                    y: scrollOrigin.y + (event.locationInWindow.y - dragOrigin.y)
                )
                clipView.scroll(to: clipView.constrainBoundsRect(proposed).origin)
                scrollView.reflectScrolledClipView(clipView)
                return nil
            case .otherMouseUp:
                guard middleMouseDragOrigin != nil else { return event }
                middleMouseDragOrigin = nil
                middleMouseScrollOrigin = nil
                NSCursor.pop()
                return nil
            default:
                return event
            }
        }

        guard flagsMonitor == nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            guard let win = hostingWindow, event.window === win else { return event }
            let optionDown = event.modifierFlags.contains(.option)
            if optionDown && editorMode == .annotate && !showingCopyCursor {
                NSCursor.dragCopy.push()
                showingCopyCursor = true
            } else if !optionDown && showingCopyCursor {
                NSCursor.pop()
                showingCopyCursor = false
            }
            return event
        }
    }

    private func handleMagnifyEvent(_ event: NSEvent) {
        // Anchor on where the pointer is right now rather than the event's own
        // location, which for a gesture event is not guaranteed to track it.
        let pointer = hostingWindow?.mouseLocationOutsideOfEventStream ?? event.locationInWindow
        applyZoomInput(locationInWindow: pointer, magnification: event.magnification)
    }

    /// The canvas' scroll view, found by hit-testing under the cursor instead of
    /// trusting `nsScrollView` alone: that one is captured once when the canvas
    /// appears, can be nil or belong to a view SwiftUI has since rebuilt, and
    /// either way the zoom then silently loses its anchor and grows the page
    /// from its top-left corner. Falls back to the captured one, and re-captures
    /// whatever the hit test finds so the frame-change observer follows it.
    private func canvasScrollView(at locationInWindow: NSPoint) -> NSScrollView? {
        if let content = hostingWindow?.contentView,
           let frameView = content.superview {
            var view = content.hitTest(frameView.convert(locationInWindow, from: nil))
            while let v = view {
                // Only a scroll view that is most of the window wide is the
                // canvas — the page strip is one too, and pinching over it
                // must not re-anchor against it. The sidebar can pass that
                // test in a narrow window, but never reaches past its width.
                if let scrollView = v as? NSScrollView,
                   scrollView.frame.width > content.bounds.width * 0.4,
                   scrollView.convert(scrollView.bounds, to: nil).maxX > sidebarWidth + 1 {
                    if nsScrollView !== scrollView { nsScrollView = scrollView }
                    return scrollView
                }
                view = v.superview
            }
        }
        guard let scrollView = nsScrollView, scrollView.window === hostingWindow else { return nil }
        return scrollView
    }

    private func applyZoomInput(locationInWindow: NSPoint, magnification: CGFloat) {
        magnifyState.lastLocationInWindow = locationInWindow
        magnifyState.pendingMagnification *= (1 + magnification)
        // Watchdog: a step waits for the canvas resize to land, and while it
        // waits no further zoom is applied. If that signal never comes the
        // gesture would be dead until relaunch, so abandon a step that has
        // been pending far longer than any layout takes.
        if magnifyState.pendingScrollOrigin != nil,
           Date().timeIntervalSince(magnifyState.stepStarted) > 0.4 {
            magnifyState.pendingScrollOrigin = nil
        }
        // One zoom step at a time: while a re-layout + anchor correction is in
        // flight, further pinch ticks accumulate into pendingMagnification and
        // are applied as the next step once the canvas resize lands. This keeps
        // a slow layout (large image, many annotations) from piling up state
        // writes it can't keep pace with.
        if magnifyState.pendingScrollOrigin == nil {
            applyPendingMagnification()
        }
    }

    /// Applies the accumulated pinch factor as a single zoom step and computes
    /// the scroll origin that keeps the content under the cursor anchored. The
    /// origin is applied when the canvas resize actually lands (frameDidChange
    /// observer in `bodyWithObservers`), not from a detached async tick that
    /// races SwiftUI's layout — that race is what made annotations visibly
    /// shift and then settle on every zoom step.
    private func applyPendingMagnification() {
        let factor = magnifyState.pendingMagnification
        magnifyState.pendingMagnification = 1.0
        guard factor != 1.0 else { return }

        let oldScale = effectiveScale
        let oldZoom = zoomLevel
        let newZoom = min(max(zoomLevel * factor, minZoomLevel), maxZoomLevel)
        guard newZoom != zoomLevel else { return }

        // The continuous PDF stack has its own scale model (zoom is relative
        // to fit-to-width), so it doesn't depend on fitScale.
        let continuous = isContinuousPDF
        guard let scrollView = canvasScrollView(at: magnifyState.lastLocationInWindow),
              continuous || oldScale > 0 else {
            zoomLevel = newZoom
            syncZoomToPDFGroup()
            return
        }

        // Keep the content point under the cursor pinned across the zoom step.
        // The document view is FLIPPED (top-left origin, y-down), so do all the
        // math in its own coordinate space — never mix in window coords, which
        // are y-up. `convert(_:from: nil)` maps the cursor straight into doc
        // space (handling both the flip and the current scroll), and
        // `documentVisibleRect` is already in that same space. The previous
        // version combined a y-up cursor offset with a y-down scroll origin,
        // inverting the vertical anchor so content drifted out of view on pinch.
        //
        // The placement itself is `ZoomAnchorGeometry`: the content is NOT a
        // plain scale about the document origin (padding, centring, page
        // spacing), so the cursor is resolved to a fraction of the canvas /
        // page and re-placed in the new layout.
        let windowPoint = magnifyState.lastLocationInWindow
        let visibleRect = scrollView.documentVisibleRect
        var newOrigin = visibleRect.origin
        var newInsets: (ZoomAnchorGeometry.AxisInset, ZoomAnchorGeometry.AxisInset)?

        if let docView = scrollView.documentView {
            // Content point currently under the cursor (current scale).
            let cursorInDoc = docView.convert(windowPoint, from: nil)
            // Cursor's offset from the visible top-left — a screen-stable
            // quantity that must remain the same after the zoom.
            let offset = CGPoint(x: cursorInDoc.x - visibleRect.origin.x,
                                 y: cursorInDoc.y - visibleRect.origin.y)
            if continuous, let doc = pdfDocument {
                // Sideways: every page is the same width and centred, so it is
                // the single-canvas problem with no padding. Vertically the
                // stack is top-aligned; zooming out can need a NEGATIVE origin
                // (the stack shrinks above the cursor), which a top inset gives.
                let pageX = ZoomAnchorGeometry.canvasAxisPlacement(
                    cursor: cursorInDoc.x, cursorOffset: offset.x,
                    viewport: visibleRect.width,
                    oldCanvas: ZoomAnchorGeometry.continuousPageWidth(viewportWidth: visibleRect.width, zoom: oldZoom),
                    oldInset: zoomInsetX,
                    newCanvas: ZoomAnchorGeometry.continuousPageWidth(viewportWidth: visibleRect.width, zoom: newZoom),
                    padding: 0)
                let origin = ZoomAnchorGeometry.continuousOrigin(
                    cursor: CGPoint(x: cursorInDoc.x, y: cursorInDoc.y - zoomInsetY.lead),
                    cursorOffset: offset,
                    viewportWidth: visibleRect.width,
                    pageCount: doc.pageCount,
                    aspect: { i in
                        guard let size = doc.page(at: i)?.rotatedMediaBoxSize,
                              size.height > 0 else { return 0.75 }
                        return size.width / size.height
                    },
                    oldZoom: oldZoom, newZoom: newZoom)
                let topInset = max(0, -origin.y)
                newOrigin = NSPoint(x: pageX.origin, y: max(0, origin.y))
                newInsets = (pageX.inset, ZoomAnchorGeometry.AxisInset(lead: topInset, trail: 0))
            } else {
                let newScale = fitScale * newZoom
                let px = ZoomAnchorGeometry.canvasAxisPlacement(
                    cursor: cursorInDoc.x, cursorOffset: offset.x,
                    viewport: visibleRect.width,
                    oldCanvas: imagePixelSize.width * oldScale, oldInset: zoomInsetX,
                    newCanvas: imagePixelSize.width * newScale)
                let py = ZoomAnchorGeometry.canvasAxisPlacement(
                    cursor: cursorInDoc.y, cursorOffset: offset.y,
                    viewport: visibleRect.height,
                    oldCanvas: imagePixelSize.height * oldScale, oldInset: zoomInsetY,
                    newCanvas: imagePixelSize.height * newScale)
                newOrigin = NSPoint(x: px.origin, y: py.origin)
                newInsets = (px.inset, py.inset)
            }
        }
        if !newOrigin.x.isFinite || !newOrigin.y.isFinite { newOrigin = visibleRect.origin }
        magnifyState.step += 1
        magnifyState.stepStarted = Date()
        magnifyState.pendingScrollOrigin = newOrigin
        magnifyState.expectedZoom = newZoom
        zoomInsetX = newInsets?.0 ?? ZoomAnchorGeometry.AxisInset()
        zoomInsetY = newInsets?.1 ?? ZoomAnchorGeometry.AxisInset()
        zoomLevel = newZoom
        syncZoomToPDFGroup()

        // Fallback: a microscopic zoom step can round to an identical canvas
        // frame, in which case frameDidChange never fires, so don't leave the
        // gesture waiting for a resize that won't come. This must NOT fire on
        // the next runloop turn: SwiftUI hasn't re-laid the canvas out by then,
        // and the clamp in `finishZoomAnchorCorrection` would pin the origin to
        // the OLD (smaller) document — the content then lands off screen, worst
        // on large zoom steps. No-op when the observer already ran.
        let step = magnifyState.step
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            // Token only — comparing the origin itself would never match if it
            // held a NaN, leaving the step pending forever.
            guard magnifyState.step == step,
                  magnifyState.pendingScrollOrigin != nil else { return }
            finishZoomAnchorCorrection(scrollView: scrollView, origin: newOrigin)
        }
    }

    /// Re-anchors the viewport after a zoom step's canvas resize, then applies
    /// any pinch movement that accumulated while the resize was in flight.
    private func finishZoomAnchorCorrection(scrollView: NSScrollView, origin: NSPoint) {
        magnifyState.pendingScrollOrigin = nil
        let step = magnifyState.step
        func place() {
            // Clamp to the resized document: an anchor near an edge can ask for
            // an origin past it (or negative), which would show empty space.
            var clamped = origin
            if let doc = scrollView.documentView {
                let visible = scrollView.documentVisibleRect.size
                clamped.x = min(max(clamped.x, 0), max(0, doc.frame.width - visible.width))
                clamped.y = min(max(clamped.y, 0), max(0, doc.frame.height - visible.height))
            }
            scrollView.contentView.scroll(to: clamped)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        place()
        // Settle pass: the first frame change can be an intermediate size, and
        // the continuous stack keeps adjusting as rows are realised. Re-place
        // the same (deterministic) origin unless a newer zoom step has begun.
        for delay in [0.0, 0.08] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard magnifyState.step == step,
                      magnifyState.pendingScrollOrigin == nil,
                      magnifyState.pendingMagnification == 1.0 else { return }
                place()
            }
        }
        if magnifyState.pendingMagnification != 1.0 {
            applyPendingMagnification()
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = magnifyMonitor {
            NSEvent.removeMonitor(monitor)
            magnifyMonitor = nil
        }
        if let monitor = scrollZoomMonitor {
            NSEvent.removeMonitor(monitor)
            scrollZoomMonitor = nil
        }
        if let monitor = middleMouseMonitor {
            NSEvent.removeMonitor(monitor)
            middleMouseMonitor = nil
        }
        if let monitor = flagsMonitor {
            if showingCopyCursor {
                NSCursor.pop()
                showingCopyCursor = false
            }
            NSEvent.removeMonitor(monitor)
            flagsMonitor = nil
        }
    }

    /// Arrow-key navigation between open images / PDF pages.
    ///
    /// Anchors on `thumbnailActiveID` rather than `activeSessionID`: in
    /// continuous PDF mode every page is on screen at once and the active
    /// session does not follow scrolling, so stepping from it would jump back
    /// to wherever the session pointer happened to be left.
    ///
    /// And it commits through `selectPageSession`, which SCROLLS the continuous
    /// view instead of switching sessions. Switching is invisible there — the
    /// page on screen never changed and the strip highlight follows
    /// `continuousVisiblePage`, so the arrow keys looked completely dead in a
    /// PDF while Page Up/Down and the ‹ › buttons (which go through
    /// `goToAdjacentPDFPage`) worked fine.
    private func goToAdjacentSession(_ delta: Int) {
        guard sessions.count > 1,
              let current = sessions.firstIndex(where: { $0.id == thumbnailActiveID })
        else { return }
        let target = (current + delta + sessions.count) % sessions.count
        selectPageSession(sessions[target].id)
    }


    // MARK: - PDF Navigation (shared by Find, Links, Outline)

    /// The shared `PDFDocument` backing the active PDF session (nil for images).
    private var pdfDocument: PDFDocument? {
        activeSession?.pdfPageSource?.document
    }

    /// Sessions belonging to the active PDF's page group, keyed for page lookups.
    private var activePDFGroupSessions: [ImageSession] {
        guard let gid = activeSession?.pdfGroupID else { return [] }
        return sessions.filter { $0.pdfGroupID == gid }
    }

    /// 1-based page number of the active PDF page, or nil for images.
    private var currentPDFPageNumber: Int? {
        activeSession?.pdfPageSource.map { $0.pageIndex + 1 }
    }

    /// Switches to the session showing `page` and, if a page-space `rect` is
    /// given, scrolls it into view once the new page has laid out. Used by Find,
    /// internal links, and the outline.
    private func jumpToPDFPage(_ page: PDFPage, scrollingTo rect: CGRect? = nil) {
        guard let doc = page.document else { return }
        let idx = doc.index(for: page)
        // In continuous mode, scroll the stacked view to the page instead of
        // switching the single-page session.
        if isContinuousPDF {
            continuousScrollTarget = idx
            return
        }
        guard let target = sessions.first(where: {
            $0.pdfPageSource?.document === doc && $0.pdfPageSource?.pageIndex == idx
        }) else { return }
        if target.id != activeSessionID {
            switchToSession(target.id)
        }
        guard let rect else { return }
        // Defer so the (possibly newly switched) page has laid out and fitScale
        // settled before we read effectiveScale / imagePixelSize for the scroll.
        DispatchQueue.main.async { scrollPDFRectIntoView(rect, on: page) }
    }

    /// Scrolls the canvas so a page-space `rect` (PDF points, bottom-left origin)
    /// is visible, with margin. No-op if the canvas scroll view isn't ready.
    private func scrollPDFRectIntoView(_ rect: CGRect, on page: PDFPage) {
        guard let docView = nsScrollView?.documentView else { return }
        let pointSize = page.rotatedMediaBoxSize
        guard pointSize.width > 0, pointSize.height > 0 else { return }
        // page-points → canvas points (canvasW = imagePixelSize.w * effectiveScale).
        let kx = imagePixelSize.width / pointSize.width * effectiveScale
        let ky = imagePixelSize.height / pointSize.height * effectiveScale
        let pad: CGFloat = 20 // matches the canvas `.padding(20)`
        let docRect = CGRect(
            x: rect.minX * kx + pad,
            y: (pointSize.height - rect.maxY) * ky + pad,
            width: rect.width * kx,
            height: rect.height * ky
        )
        docView.scrollToVisible(docRect.insetBy(dx: -60, dy: -60))
    }

    /// Jumps to a 1-based page number within the active PDF.
    private func goToPDFPageNumber(_ oneBased: Int) {
        guard let gid = activeSession?.pdfGroupID,
              let doc = activeSession?.pdfPageSource?.document else { return }
        let idx = oneBased - 1
        guard idx >= 0, idx < doc.pageCount else { return }
        if isContinuousPDF {
            continuousScrollTarget = idx
            return
        }
        guard let target = sessions.first(where: {
            $0.pdfGroupID == gid && $0.pdfPageSource?.pageIndex == idx
        }) else { return }
        switchToSession(target.id)
    }

    /// Moves `delta` pages from the current one (clamped: out-of-range no-ops).
    private func goToAdjacentPDFPage(_ delta: Int) {
        if isContinuousPDF {
            let count = pdfDocument?.pageCount ?? 1
            continuousScrollTarget = min(max(continuousVisiblePage + delta, 0), count - 1)
            return
        }
        guard let current = currentPDFPageNumber else { return }
        goToPDFPageNumber(current + delta)
    }

    /// Leading toolbar control: ‹ [page] / total › for the active PDF.
    @ViewBuilder
    private var pdfPageNavigator: some View {
        let total = pdfDocument?.pageCount ?? activePDFGroupSessions.count
        let current = isContinuousPDF ? continuousVisiblePage + 1 : (currentPDFPageNumber ?? 1)
        HStack(spacing: 4) {
            pdfNavIconButton("chevron.left", help: "Previous Page") { goToAdjacentPDFPage(-1) }
                .disabled(current <= 1)

            TextField("", value: Binding(
                get: { current },
                set: { goToPDFPageNumber($0) }
            ), format: .number)
            .textFieldStyle(.roundedBorder)
            .frame(width: 38)
            .multilineTextAlignment(.center)

            Text("/ \(total)")
                .foregroundStyle(.secondary)
                .monospacedDigit()

            pdfNavIconButton("chevron.right", help: "Next Page") { goToAdjacentPDFPage(1) }
                .disabled(current >= total)

            if editorMode == .view {
                Divider().frame(height: 14)
                pdfNavIconButton(
                    pdfContinuousScroll ? "rectangle.stack.fill" : "rectangle.stack",
                    help: pdfContinuousScroll ? "Single Page View" : "Continuous Scroll"
                ) { toggleContinuousScroll() }
            }

            Divider().frame(height: 14)

            pdfNavIconButton("rotate.left", help: "Rotate Left") { rotatePDFPage(deltaSteps: 3) }
            pdfNavIconButton("rotate.right", help: "Rotate Right") { rotatePDFPage(deltaSteps: 1) }
        }
        .frame(height: 34)
    }

    /// One icon button in the PDF page navigator. The hover highlight is sized to
    /// a fixed glyph-hugging frame (matching the bottom toolbar's button style)
    /// rather than the oversized default toolbar-button background.
    @ViewBuilder
    private func pdfNavIconButton(
        _ systemName: String,
        help: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .frame(width: 30, height: 30)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(ToolbarHoverButtonStyle())
        .help(help)
    }

    /// Toggles the continuous (all-pages) reading view. Entering, it starts
    /// scrolled to the single-page view's page; leaving, it switches the
    /// single-page session to whichever page the reader was last looking at, so
    /// the two views stay in sync either way.
    private func toggleContinuousScroll() {
        if pdfContinuousScroll {
            let gid = activeSession?.pdfGroupID
            if let target = sessions.first(where: {
                $0.pdfGroupID == gid && $0.pdfPageSource?.pageIndex == continuousVisiblePage
            }) {
                switchToSession(target.id)
            }
        } else {
            continuousVisiblePage = activeSession?.pdfPageSource?.pageIndex ?? 0
        }
        pdfContinuousScroll.toggle()
    }

    /// Thumbnail / strip selection. In continuous mode every page is already on
    /// screen, so switching the single-page session would be invisible — instead
    /// scroll the stacked view to the chosen page. Otherwise switch sessions.
    ///
    /// ⚠️ The continuous reader only shows the ACTIVE document, so scrolling is
    /// right only when the target page belongs to that same document. A window
    /// can hold several page groups (a PDF dropped onto a window of images, or
    /// two PDFs) and the strip steps across all of them: a page of another
    /// group has to be switched to, then scrolled to — scrolling to its page
    /// index in the current document left the arrow keys stuck at the end of
    /// the first PDF.
    private func selectPageSession(_ id: UUID) {
        guard let target = sessions.first(where: { $0.id == id }) else { return }
        let idx = target.pdfPageSource?.pageIndex
        if isContinuousPDF, let idx,
           target.pdfGroupID == activeSession?.pdfGroupID {
            continuousScrollTarget = idx
            return
        }
        switchToSession(id)
        // Landing in another document's continuous reader: its scroll position
        // and visible page are the previous document's, so point both at the
        // page we arrived on (after the reader has swapped documents).
        if let idx, isContinuousPDF {
            continuousVisiblePage = idx
            DispatchQueue.main.async { continuousScrollTarget = idx }
        }
    }

    /// Which thumbnail the strip highlights: in continuous mode it follows the
    /// page nearest the viewport centre (so it tracks scrolling and clicks);
    /// otherwise the active single-page session.
    private var thumbnailActiveID: UUID? {
        if isContinuousPDF {
            // Scoped to the active document: other page groups in the window
            // have a page at the same index too.
            let gid = activeSession?.pdfGroupID
            return sessions.first(where: {
                $0.pdfGroupID == gid && $0.pdfPageSource?.pageIndex == continuousVisiblePage
            })?.id
        }
        return activeSessionID
    }

    // MARK: - In-Document Find (PDF)

    /// Search matches that fall on the currently-displayed page (tinted).
    private var searchHighlightsForActivePage: [PDFSelection] {
        guard isFindBarVisible, let page = activePDFPage() else { return [] }
        return findMatches.filter { $0.pages.contains(page) }
    }

    /// The current match, if it is on the displayed page (emphasized).
    private var activeSearchHighlightForPage: PDFSelection? {
        guard isFindBarVisible, let page = activePDFPage(),
              findMatches.indices.contains(currentMatchIndex) else { return nil }
        let match = findMatches[currentMatchIndex]
        return match.pages.contains(page) ? match : nil
    }

    /// True when the continuous (scroll-all-pages) PDF reading view is showing.
    private var isContinuousPDF: Bool {
        isPDFSession && editorMode == .view && pdfContinuousScroll
    }

    /// Search matches on a given page — used by the continuous view to highlight
    /// any page, not just the single active one.
    private func searchHighlights(on page: PDFPage) -> [PDFSelection] {
        guard isFindBarVisible else { return [] }
        return findMatches.filter { $0.pages.contains(page) }
    }

    private func activeSearchHighlight(on page: PDFPage) -> PDFSelection? {
        guard isFindBarVisible, findMatches.indices.contains(currentMatchIndex) else { return nil }
        let match = findMatches[currentMatchIndex]
        return match.pages.contains(page) ? match : nil
    }

    /// Re-runs the document search for the current query and jumps to the first
    /// match. Called as the query changes.
    private func runSearch() {
        guard let doc = pdfDocument, !findQuery.isEmpty else {
            findMatches = []
            currentMatchIndex = 0
            return
        }
        findMatches = doc.findString(findQuery, withOptions: [.caseInsensitive])
        currentMatchIndex = 0
        if !findMatches.isEmpty { focusMatch(0) }
    }

    /// Selects match `index`, switching to its page and scrolling it into view.
    private func focusMatch(_ index: Int) {
        guard findMatches.indices.contains(index) else { return }
        currentMatchIndex = index
        let match = findMatches[index]
        if let page = match.pages.first {
            jumpToPDFPage(page, scrollingTo: match.bounds(for: page))
        }
    }

    private func findNext() {
        guard !findMatches.isEmpty else { return }
        focusMatch((currentMatchIndex + 1) % findMatches.count)
    }

    private func findPrevious() {
        guard !findMatches.isEmpty else { return }
        focusMatch((currentMatchIndex - 1 + findMatches.count) % findMatches.count)
    }

    private func showFindBar() {
        guard isPDFSession else { return }
        isFindBarVisible = true
        findFocusToken += 1 // (re)focus the field, even if already open
    }

    private func closeFindBar() {
        isFindBarVisible = false
        findQuery = ""
        findMatches = []
        currentMatchIndex = 0
    }

    // MARK: - PDF Links

    /// Opens an external link the user clicked in the PDF. This is a deliberate
    /// user action on their own document; the destination is shown on hover.
    private func openPDFLinkURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// Follows an internal go-to link: switches to the destination page and
    /// scrolls to the destination point (when the PDF specifies one).
    private func goToPDFDestination(_ dest: PDFDestination) {
        guard let page = dest.page else { return }
        let pt = dest.point
        let unspecified = pt.x == kPDFDestinationUnspecifiedValue
            || pt.y == kPDFDestinationUnspecifiedValue
        let rect: CGRect? = unspecified
            ? nil
            : CGRect(x: pt.x - 4, y: pt.y - 12, width: 8, height: 16)
        jumpToPDFPage(page, scrollingTo: rect)
    }

    // MARK: - PDF Outline (Table of Contents)

    /// Rebuilds the cached outline when the active PDF document changes. Parsing
    /// once (not per render) keeps `PDFOutlineNode` ids stable for `ForEach`.
    private func refreshPDFOutlineIfNeeded() {
        let gid = activeSession?.pdfGroupID
        guard gid != outlineGroupID else { return }
        outlineGroupID = gid
        pdfOutlineNodes = PDFOutlineNode.tree(from: pdfDocument?.outlineRoot)
    }

    /// Jumps to an outline entry's destination page (and point, when specified).
    private func selectOutlineNode(_ node: PDFOutlineNode) {
        guard let page = node.page else { return }
        let rect: CGRect? = node.point.map {
            CGRect(x: $0.x - 4, y: $0.y - 12, width: 8, height: 16)
        }
        jumpToPDFPage(page, scrollingTo: rect)
    }

    // MARK: - Menu Actions

    /// Dispatches a menu-bar command (posted by `EditorWindowController` to this
    /// window) to the matching editor action.
    private func handleMenuAction(_ action: String) {
        switch action {
        case "saveAs":       saveAs()
        case "print":        printImage()
        case "find":         showFindBar()
        case "findNext":     findNext()
        case "findPrevious": findPrevious()
        case "documentInfo": if isPDFSession { showPDFInfo = true }
        case "nextPage":     goToAdjacentPDFPage(1)
        case "previousPage": goToAdjacentPDFPage(-1)
        case "actualSize":   actualSize()
        case "fitWidth":     fitToWidth()
        case "fitPage":      zoomToFit()
        case "zoomIn":       zoomIn()
        case "zoomOut":      zoomOut()
        case "rotateLeft":   if isPDFSession { rotatePDFPage(deltaSteps: 3) } else { rotate(deltaSteps: 3) }
        case "rotateRight":  if isPDFSession { rotatePDFPage(deltaSteps: 1) } else { rotate(deltaSteps: 1) }
        default: break
        }
    }

    private func trashScreenshot() {
        try? FileManager.default.trashItem(at: imageURL, resultingItemURL: nil)

        // With multiple images open, only close the trashed one — dismissing the
        // whole editor would silently discard the other sessions' unsaved edits.
        // PDF pages share one file, so trashing it removes the entire group.
        guard sessions.count > 1, let active = activeSession else {
            onDismiss()
            return
        }
        if let groupID = active.pdfGroupID {
            let groupIDs = sessions.filter { $0.pdfGroupID == groupID }.map(\.id)
            guard groupIDs.count < sessions.count else {
                onDismiss()
                return
            }
            removeSessions(groupIDs)
        } else {
            removeSession(active.id)
        }
    }

    // MARK: - Tool Change

    private func handleToolChange(_ tool: AnnotationTool) {
        if tool == .spotlight, imagePixelSize.width > 0, imagePixelSize.height > 0 {
            let insetX = imagePixelSize.width * 0.15
            let insetY = imagePixelSize.height * 0.15
            let spotlightRect = CGRect(
                x: insetX,
                y: insetY,
                width: imagePixelSize.width - insetX * 2,
                height: imagePixelSize.height - insetY * 2
            )
            pushUndo()
            let annotation = Annotation(
                tool: .spotlight,
                startPoint: spotlightRect.origin,
                endPoint: CGPoint(x: spotlightRect.maxX, y: spotlightRect.maxY),
                style: currentStyle
            )
            annotations.append(annotation)
            selectedAnnotationID = annotation.id
        }
    }

    // MARK: - Rotation

    /// Rotate by `delta` × 90° clockwise (use +1 for right, +3 for left).
    /// Updates rotationSteps, remaps annotations and screenshotCropRect so they
    /// stay anchored to the same visual content, then re-renders.
    private func rotate(deltaSteps delta: Int) {
        guard rawImage != nil else { return }
        let d = ((delta % 4) + 4) % 4
        guard d != 0 else { return }

        flushPendingDisplayRender()
        pushUndo()
        selectedAnnotationID = nil

        // Compute pre-rotation screenshot size (rotated-raw dims minus any crop).
        let oldScreenshotSize: CGSize = {
            if !screenshotCropRect.isEmpty { return screenshotCropRect.size }
            if let cg = rawImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let (w, h) = Self.rotatedDims(width: CGFloat(cg.width),
                                              height: CGFloat(cg.height),
                                              steps: rotationSteps)
                return CGSize(width: w, height: h)
            }
            return imagePixelSize
        }()

        // Gradient offsets (template padding); .zero for PDFs/no-template sessions.
        let oldGradientOffset: CGPoint = {
            guard selectedWallpaper != nil, !isPDFSession else { return .zero }
            return screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: oldScreenshotSize,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        }()

        let newScreenshotSize: CGSize = (d % 2 == 0)
            ? oldScreenshotSize
            : CGSize(width: oldScreenshotSize.height, height: oldScreenshotSize.width)

        let newGradientOffset: CGPoint = {
            guard selectedWallpaper != nil, !isPDFSession else { return .zero }
            return screenshotOriginInTemplatedCanvas(
                screenshotPixelSize: newScreenshotSize,
                padding: editorPadding,
                aspectRatio: selectedEditorAspectRatio?.ratio,
                alignment: screenshotAlignment
            )
        }()

        // Remap each annotation point: display → screenshot-relative → rotate → new display.
        let remap: (CGPoint) -> CGPoint = { p in
            let sr = CGPoint(x: p.x - oldGradientOffset.x, y: p.y - oldGradientOffset.y)
            let rotated = Self.rotatePoint90(sr, steps: d, in: oldScreenshotSize)
            return CGPoint(x: rotated.x + newGradientOffset.x, y: rotated.y + newGradientOffset.y)
        }
        annotations = annotations.map { ann in
            var a = ann
            a.startPoint = remap(ann.startPoint)
            a.endPoint = remap(ann.endPoint)
            if !ann.points.isEmpty {
                a.points = ann.points.map(remap)
            }
            // d is clockwise quarter-turns on screen, like Annotation.rotation.
            if ann.tool == .text { a.rotation = ann.rotation + CGFloat(d) * .pi / 2 }
            return a
        }

        // Remap screenshotCropRect: it's in rotated-raw dims, so rotate it within
        // the OLD rotated-raw dims to get the new rotated-raw position.
        if !screenshotCropRect.isEmpty,
           let cg = rawImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let (oldRotW, oldRotH) = Self.rotatedDims(width: CGFloat(cg.width),
                                                      height: CGFloat(cg.height),
                                                      steps: rotationSteps)
            screenshotCropRect = Self.rotateRect90(
                screenshotCropRect, steps: d,
                in: CGSize(width: oldRotW, height: oldRotH)
            )
        }

        // Rotating *inside* crop mode: carry the pending selection through the turn
        // in display space, so the user's framing (and a locked aspect) survives.
        // It has to be re-applied AFTER the re-render — commitDisplayImage resets
        // cropRect to the full canvas.
        var rotatedSelection: CGRect? = nil
        let previousSelectionSize = cropRect.size
        if isCropping, !cropRect.isEmpty {
            let screenshotRelative = cropRect.offsetBy(dx: -oldGradientOffset.x, dy: -oldGradientOffset.y)
            let rotated = Self.rotateRect90(screenshotRelative, steps: d, in: oldScreenshotSize)
            rotatedSelection = rotated.offsetBy(dx: newGradientOffset.x, dy: newGradientOffset.y)
        }

        // The rect Cancel restores lives in the old orientation too, so it rotates
        // with the rest (same transform, same dims).
        if isCropping, !preCropScreenshotCropRect.isEmpty,
           let cg = rawImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let (oldRotW, oldRotH) = Self.rotatedDims(width: CGFloat(cg.width),
                                                      height: CGFloat(cg.height),
                                                      steps: rotationSteps)
            preCropScreenshotCropRect = Self.rotateRect90(
                preCropScreenshotCropRect, steps: d,
                in: CGSize(width: oldRotW, height: oldRotH)
            )
        }

        // Same mirror conjugation as the straighten bake: the 90° rotation runs
        // before the mirror, so under a single-axis flip a clockwise turn on
        // screen is stored counter-clockwise. The remaps above are all in
        // display space and stay as they are.
        let mirroredSteps = (flipHorizontal != flipVertical) ? -d : d
        rotationSteps = ((rotationSteps + mirroredSteps) % 4 + 4) % 4

        if let rawImg = rawImage {
            applyDisplayImage(from: rawImg)
        }
        if isCropping {
            // previousSelectionSize is captured pre-render: commitDisplayImage has
            // already reset cropRect to the full canvas by this point.
            cropRect = Self.rotatedCropSelection(
                rotatedSelection,
                previousSize: previousSelectionSize,
                ratio: cropAspectPreset.ratio(portrait: cropAspectPortrait),
                bounds: screenshotBoundsInDisplay
            )
        }
        saveActiveSessionState()
    }

    private func rotateLeft()  { rotate(deltaSteps: 3) }  // 90° CCW = +3 mod 4
    private func rotateRight() { rotate(deltaSteps: 1) }  // 90° CW

    /// Where the crop selection lands after a 90° turn.
    ///
    /// A quarter-turn transposes the selection, so under a locked aspect the
    /// rotated rect no longer matches the preset (2:3 would come out 3:2). Keep
    /// the locked *shape* — the preset is a deliberate choice and the panel still
    /// shows it — and only take the rotated rect's centre. Freeform selections
    /// rotate as-is, which is what following the content means with no lock.
    static func rotatedCropSelection(
        _ rotated: CGRect?,
        previousSize: CGSize,
        ratio: CGFloat?,
        bounds: CGRect
    ) -> CGRect {
        guard let rotated, !rotated.isEmpty else { return bounds }
        guard let ratio else {
            let clamped = rotated.intersection(bounds)
            return clamped.isEmpty ? bounds : clamped
        }
        let keptShape = CGRect(x: rotated.midX - previousSize.width / 2,
                               y: rotated.midY - previousSize.height / 2,
                               width: previousSize.width, height: previousSize.height)
        return CropGeometry.fitRect(keptShape, ratio: ratio, bounds: bounds)
    }

    /// Rotates the active PDF page by `delta` × 90° clockwise. Unlike the raster
    /// `rotate(deltaSteps:)`, this drives the live VECTOR view (and export) via
    /// `page.rotation`, re-renders the raster for the thumbnail, and rotates any
    /// annotations about the page so they stay anchored to the content.
    private func rotatePDFPage(deltaSteps delta: Int) {
        guard isPDFSession,
              let session = activeSession,
              let src = session.pdfPageSource else { return }
        let page = src.page
        let d = ((delta % 4) + 4) % 4
        guard d != 0 else { return }

        flushPendingDisplayRender()
        pushUndo()
        selectedAnnotationID = nil

        // Rotate annotations (image-pixel space) to follow the content. PDFs have
        // no template/crop, so no gradient-offset remap is needed.
        let oldSize = imagePixelSize
        if !annotations.isEmpty {
            annotations = annotations.map { ann in
                var a = ann
                a.startPoint = Self.rotatePoint90(ann.startPoint, steps: d, in: oldSize)
                a.endPoint = Self.rotatePoint90(ann.endPoint, steps: d, in: oldSize)
                if !ann.points.isEmpty {
                    a.points = ann.points.map { Self.rotatePoint90($0, steps: d, in: oldSize) }
                }
                if ann.tool == .text { a.rotation = ann.rotation + CGFloat(d) * .pi / 2 }
                return a
            }
        }

        // Rotate the page itself — drives the live vector view and PDF export.
        page.rotation = ((page.rotation + d * 90) % 360 + 360) % 360

        // Re-render the raster (thumbnail + raster export) at the new orientation.
        guard let cg = src.renderPage(backingScale: displayBackingScale) else { return }
        let newSize = CGSize(width: cg.width, height: cg.height)
        let nsImage = NSImage(size: NSSize(width: newSize.width, height: newSize.height))
        nsImage.addRepresentation(NSBitmapImageRep(cgImage: cg))

        // A PDF page is the whole "screenshot" (no crop). Reset the crop rect to
        // the rotated raster's bounds so composeDisplayImage doesn't clip the new
        // orientation to the pre-rotation rect (which squished the aspect).
        screenshotCropRect = CGRect(origin: .zero, size: newSize)
        session.screenshotCropRect = screenshotCropRect

        rawImage = nsImage
        session.rawImage = nsImage
        applyDisplayImage(from: nsImage)        // commits image, imagePixelSize, currentDisplayCGImage
        session.generateThumbnail(from: nsImage)
        updateFitScale(viewSize: lastViewSize)
        saveActiveSessionState()
    }

    // MARK: - Rotation helpers (pure, static)

    /// Returns (width, height) after applying `steps` × 90° rotation.
    /// Dimensions swap when steps is odd.
    static func rotatedDims(width: CGFloat, height: CGFloat, steps: Int) -> (CGFloat, CGFloat) {
        let s = ((steps % 4) + 4) % 4
        return (s % 2 == 0) ? (width, height) : (height, width)
    }

    /// Rotate a CGImage by `steps` × 90° clockwise (visual). Returns the input
    /// unchanged if steps is a multiple of 4.
    static func rotateCGImage90(_ image: CGImage, steps: Int, ciContext: CIContext) -> CGImage? {
        let s = ((steps % 4) + 4) % 4
        guard s != 0 else { return image }
        let orientation: CGImagePropertyOrientation
        switch s {
        case 1: orientation = .right   // 90° CW visual
        case 2: orientation = .down    // 180°
        case 3: orientation = .left    // 90° CCW visual
        default: orientation = .up
        }
        let ci = CIImage(cgImage: image).oriented(orientation)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    /// Rotate a point by `steps` × 90° clockwise within source dimensions
    /// `originalSize` (top-left origin, continuous coordinates). The result is
    /// in the rotated dimensions which are swapped if `steps` is odd.
    static func rotatePoint90(_ p: CGPoint, steps: Int, in originalSize: CGSize) -> CGPoint {
        let s = ((steps % 4) + 4) % 4
        let W = originalSize.width
        let H = originalSize.height
        switch s {
        case 1: return CGPoint(x: H - p.y, y: p.x)        // 90° CW
        case 2: return CGPoint(x: W - p.x, y: H - p.y)    // 180°
        case 3: return CGPoint(x: p.y, y: W - p.x)        // 90° CCW
        default: return p
        }
    }

    /// Rotate a rect by `steps` × 90° clockwise within source dimensions `originalSize`.
    static func rotateRect90(_ r: CGRect, steps: Int, in originalSize: CGSize) -> CGRect {
        let s = ((steps % 4) + 4) % 4
        let W = originalSize.width
        let H = originalSize.height
        switch s {
        case 1: return CGRect(x: H - r.minY - r.height, y: r.minX,
                              width: r.height, height: r.width)
        case 2: return CGRect(x: W - r.minX - r.width, y: H - r.minY - r.height,
                              width: r.width, height: r.height)
        case 3: return CGRect(x: r.minY, y: W - r.minX - r.width,
                              width: r.height, height: r.width)
        default: return r
        }
    }

    // MARK: - Flip (mirror)

    /// Mirrors the image about its horizontal or vertical centre line.
    ///
    /// Non-destructive, like the rotation and straighten: only the `flipHorizontal`
    /// / `flipVertical` flags change, and `composeDisplayImage` mirrors the source
    /// after the straighten and **before** the crop. Because the crop happens in
    /// the already-mirrored source, `screenshotCropRect` has to mirror with it —
    /// and once both mirror, the visible window stays exactly where it was with
    /// its content flipped, so display-space geometry (annotations, the live crop
    /// selection) mirrors within the screenshot's rect on the canvas.
    private func toggleFlip(horizontal: Bool) {
        guard let rawImg = rawImage,
              let cg = rawImg.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }

        flushPendingDisplayRender()
        pushUndo()
        selectedAnnotationID = nil

        let h = horizontal, v = !horizontal

        // Capture the display-space content rect BEFORE mutating screenshotCropRect
        // (the mirror preserves its size, so this is the same rect either way —
        // reading it first just keeps that independent of screenshotBoundsInDisplay).
        let contentRect = screenshotBoundsInDisplay

        // Source space: the raw image after the 90° rotation, expanded to the
        // straighten's bounding box — the extent composeDisplayImage crops from.
        let (rotW, rotH) = Self.rotatedDims(width: CGFloat(cg.width),
                                            height: CGFloat(cg.height),
                                            steps: rotationSteps)
        var srcSize = CGSize(width: rotW, height: rotH)
        if straightenAngle != 0 {
            srcSize = Self.rotatedBoundingBoxSize(srcSize, degrees: straightenAngle)
        }
        let srcBounds = CGRect(origin: .zero, size: srcSize)

        if !screenshotCropRect.isEmpty {
            screenshotCropRect = Self.mirrorRect(screenshotCropRect, in: srcBounds,
                                                 horizontal: h, vertical: v)
        }
        if isCropping, !preCropScreenshotCropRect.isEmpty {
            preCropScreenshotCropRect = Self.mirrorRect(preCropScreenshotCropRect, in: srcBounds,
                                                        horizontal: h, vertical: v)
        }

        annotations = annotations.map { ann in
            var a = ann
            a.startPoint = Self.mirrorPoint(ann.startPoint, in: contentRect, horizontal: h, vertical: v)
            a.endPoint = Self.mirrorPoint(ann.endPoint, in: contentRect, horizontal: h, vertical: v)
            if !ann.points.isEmpty {
                a.points = ann.points.map {
                    Self.mirrorPoint($0, in: contentRect, horizontal: h, vertical: v)
                }
            }
            // Curvature is stored in the start→end local frame, whose perpendicular
            // axis changes handedness under a single-axis mirror — negate the bow
            // so a curved/double arrow keeps hugging the same side of its shaft.
            if let c = ann.curvature {
                a.curvature = CGVector(dx: c.dx, dy: -c.dy)
            }
            // A mirrored picture mirrors a bubble's tilt — but not its text, which
            // stays readable, so only the angle changes sign.
            if ann.tool == .text { a.rotation = -ann.rotation }
            return a
        }
        // The pending selection mirrors too — but only after the re-render, since
        // commitDisplayImage resets cropRect to the full canvas. Mirroring keeps
        // its size, so a locked aspect ratio survives untouched.
        let mirroredSelection: CGRect? = isCropping
            ? Self.mirrorRect(cropRect, in: contentRect, horizontal: h, vertical: v)
            : nil

        if horizontal { flipHorizontal.toggle() } else { flipVertical.toggle() }

        applyDisplayImage(from: rawImg)
        if let mirroredSelection {
            cropRect = mirroredSelection
        }
        saveActiveSessionState()
    }

    private func flipImageHorizontally() { toggleFlip(horizontal: true) }
    private func flipImageVertically()   { toggleFlip(horizontal: false) }

    // MARK: - Flip helpers (pure, static)

    /// Mirrors a CGImage about its centre. Both flags = a 180° rotation.
    static func flipCGImage(_ image: CGImage, horizontal: Bool, vertical: Bool,
                            ciContext: CIContext) -> CGImage? {
        guard horizontal || vertical else { return image }
        let orientation: CGImagePropertyOrientation
        switch (horizontal, vertical) {
        case (true, false): orientation = .upMirrored     // mirror left↔right
        case (false, true): orientation = .downMirrored   // mirror top↔bottom
        default:            orientation = .down           // both = 180°
        }
        let ci = CIImage(cgImage: image).oriented(orientation)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    /// Mirrors `p` about the centre of `bounds` (top-left-origin space).
    static func mirrorPoint(_ p: CGPoint, in bounds: CGRect,
                            horizontal: Bool, vertical: Bool) -> CGPoint {
        CGPoint(x: horizontal ? bounds.minX + bounds.maxX - p.x : p.x,
                y: vertical   ? bounds.minY + bounds.maxY - p.y : p.y)
    }

    /// Mirrors `r` about the centre of `bounds`, keeping its size.
    static func mirrorRect(_ r: CGRect, in bounds: CGRect,
                           horizontal: Bool, vertical: Bool) -> CGRect {
        CGRect(x: horizontal ? bounds.minX + bounds.maxX - r.maxX : r.minX,
               y: vertical   ? bounds.minY + bounds.maxY - r.maxY : r.minY,
               width: r.width, height: r.height)
    }

    // MARK: - Fine straighten geometry

    /// Rotates a CGImage by an arbitrary angle (degrees), expanding the canvas to
    /// the rotated bounding box (transparent corners). Positive degrees rotate the
    /// content **clockwise** to match SwiftUI's `rotationEffect` (CoreImage is
    /// CCW-positive, hence the negated angle). Used for fine straighten after the
    /// 90° rotation and before crop.
    static func rotateCGImageArbitrary(_ image: CGImage, degrees: Double, ciContext: CIContext) -> CGImage? {
        guard degrees != 0 else { return image }
        let radians = CGFloat(-degrees * .pi / 180)
        let ci = CIImage(cgImage: image)
        let rotated = ci.transformed(by: CGAffineTransform(rotationAngle: radians))
        let shifted = rotated.transformed(
            by: CGAffineTransform(translationX: -rotated.extent.minX, y: -rotated.extent.minY))
        return ciContext.createCGImage(shifted, from: CGRect(origin: .zero, size: rotated.extent.size))
    }

    /// Rotates `p` about `center` by `degrees`. Positive = clockwise in the
    /// top-left-origin (y-down) image-pixel space, matching `rotationEffect` and
    /// `rotateCGImageArbitrary` so annotations stay glued to the image.
    static func rotatePointAboutCenter(_ p: CGPoint, degrees: Double, center c: CGPoint) -> CGPoint {
        let r = degrees * .pi / 180
        let cosT = cos(r), sinT = sin(r)
        let dx = p.x - c.x, dy = p.y - c.y
        return CGPoint(x: c.x + dx * cosT - dy * sinT,
                       y: c.y + dx * sinT + dy * cosT)
    }

    /// Axis-aligned bounding-box size of `size` rotated by `degrees`.
    static func rotatedBoundingBoxSize(_ size: CGSize, degrees: Double) -> CGSize {
        let r = abs(degrees) * .pi / 180
        let c = abs(cos(r)), s = abs(sin(r))
        return CGSize(width: size.width * c + size.height * s,
                      height: size.width * s + size.height * c)
    }

    /// Largest upright (axis-aligned) rectangle that fits inside `size` rotated by
    /// `degrees` — the classic "rotatedRectWithMaxArea". Used to auto-inscribe the
    /// crop so the tilted image never shows empty corners.
    static func largestInscribedSize(_ size: CGSize, degrees: Double) -> CGSize {
        let w = size.width, h = size.height
        guard w > 0, h > 0 else { return .zero }
        let ang = abs(degrees).truncatingRemainder(dividingBy: 180) * .pi / 180
        let sinA = abs(sin(ang)), cosA = abs(cos(ang))
        let widthIsLonger = w >= h
        let longSide = widthIsLonger ? w : h
        let shortSide = widthIsLonger ? h : w
        let wr: CGFloat, hr: CGFloat
        if shortSide <= 2 * sinA * cosA * longSide || abs(sinA - cosA) < 1e-10 {
            let x = 0.5 * shortSide
            if widthIsLonger {
                wr = sinA == 0 ? w : x / sinA
                hr = cosA == 0 ? h : x / cosA
            } else {
                wr = cosA == 0 ? w : x / cosA
                hr = sinA == 0 ? h : x / sinA
            }
        } else {
            let cos2a = cosA * cosA - sinA * sinA
            wr = (w * cosA - h * sinA) / cos2a
            hr = (h * cosA - w * sinA) / cos2a
        }
        return CGSize(width: max(0, wr), height: max(0, hr))
    }

    // MARK: - Undo

    /// Maximum undo depth. Snapshots retain full-resolution bitmaps (`image`,
    /// and after crop/rotate/resize a distinct `rawImage`), so an unbounded
    /// stack can pin hundreds of MB during a long session on a large screenshot.
    private static let maxUndoDepth = 50

    private func nextUndoSequence() -> Int {
        undoClock += 1
        return undoClock
    }

    /// Appends one snapshot, keeping `undoSequences` exactly parallel to
    /// `undoStack` — including when the depth cap trims the front.
    private func pushUndoSnapshot(_ snapshot: EditorSnapshot) {
        if undoStack.count >= Self.maxUndoDepth {
            let excess = undoStack.count - Self.maxUndoDepth + 1
            undoStack.removeFirst(excess)
            undoSequences.removeFirst(min(excess, undoSequences.count))
        }
        undoStack.append(snapshot)
        undoSequences.append(nextUndoSequence())
    }

    private func pushUndo() {
        pushUndoSnapshot(EditorSnapshot(
            annotations: annotations,
            image: image,
            rawImage: rawImage,
            selectedWallpaper: selectedWallpaper,
            imagePixelSize: imagePixelSize,
            cropRect: cropRect,
            screenshotCropRect: screenshotCropRect,
            photoAdjustments: photoAdjustments,
            rotationSteps: rotationSteps,
            straightenAngle: straightenAngle,
            flipHorizontal: flipHorizontal,
            flipVertical: flipVertical
        ))
    }

    /// Records the active PDF group's structure so the next page edit can be
    /// undone. Call BEFORE mutating the document or `sessions`.
    private func pushPDFStructureUndo() {
        guard let groupID = activeSession?.pdfGroupID,
              let document = activeSession?.pdfPageSource?.document else { return }
        if pdfStructureUndoStack.count >= Self.maxUndoDepth {
            pdfStructureUndoStack.removeFirst(
                pdfStructureUndoStack.count - Self.maxUndoDepth + 1)
        }
        pdfStructureUndoStack.append(PDFStructureUndoEntry(
            groupID: groupID,
            sequence: nextUndoSequence(),
            sessions: sessions,
            activeSessionID: activeSessionID,
            structure: PDFService.snapshotStructure(of: document)
        ))
    }

    /// The pending page-edit undo, but only when it belongs to the document the
    /// user is currently looking at — ⌘Z in another image must not reach back
    /// into a PDF's page history.
    private var pendingPDFStructureUndo: PDFStructureUndoEntry? {
        guard let entry = pdfStructureUndoStack.last,
              entry.groupID == activeSession?.pdfGroupID else { return nil }
        return entry
    }

    private var canUndo: Bool {
        !undoStack.isEmpty || pendingPDFStructureUndo != nil
    }

    private func undo() {
        // Page edits and annotation edits live on separate stacks; undo whichever
        // happened last so ⌘Z walks back in the order the user worked.
        if let structure = pendingPDFStructureUndo,
           structure.sequence > (undoSequences.last ?? Int.min) {
            undoPDFStructure(structure)
            return
        }
        guard let snapshot = undoStack.popLast() else { return }
        if !undoSequences.isEmpty { undoSequences.removeLast() }
        // Settle any pending shift/render first — a deferred shift belongs to
        // the pre-undo annotations and must not land on the restored ones.
        flushPendingDisplayRender()
        annotations = snapshot.annotations
        // Restore the non-destructive crop rect before re-rendering.
        if let scRect = snapshot.screenshotCropRect {
            screenshotCropRect = scRect
        }
        if let snapImage = snapshot.image {
            image = snapImage
            imagePixelSize = snapshot.imagePixelSize
            // Re-extract the CGImage from the snapshot's bitmap representation
            // so currentDisplayCGImage stays consistent with the restored image.
            currentDisplayCGImage = (snapImage.representations.first as? NSBitmapImageRep)?.cgImage
                ?? snapImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        rawImage = snapshot.rawImage
        selectedWallpaper = snapshot.selectedWallpaper
        cropRect = snapshot.cropRect ?? CGRect(origin: .zero, size: imagePixelSize)
        selectedAnnotationID = nil
        // Restore rotation BEFORE photoAdjustments so the re-render uses the right orientation.
        rotationSteps = snapshot.rotationSteps
        straightenAngle = snapshot.straightenAngle
        flipHorizontal = snapshot.flipHorizontal
        flipVertical = snapshot.flipVertical
        // Restore photo adjustments — triggers onChange which re-renders the display image.
        photoAdjustments = snapshot.photoAdjustments
    }

    /// Reverses one page edit: restores the document's pages and outline, the
    /// strip order, and which page was showing.
    private func undoPDFStructure(_ entry: PDFStructureUndoEntry) {
        flushPendingDisplayRender()
        saveActiveSessionState()
        pdfStructureUndoStack.removeLast()

        PDFService.restore(entry.structure)
        sessions = entry.sessions
        syncPDFOutlineAfterStructureChange()

        // Sessions are reference types, so every page's annotations and settings
        // are already current — only which one is showing has to be re-applied.
        let targetID = entry.activeSessionID ?? sessions.first?.id
        if let target = sessions.first(where: { $0.id == targetID }) {
            if target.id != activeSessionID {
                activeSessionID = target.id
                restoreSessionState(from: target)
            }
            if target.image == nil {
                loadImage()
            } else {
                updateFitScale(viewSize: lastViewSize)
            }
        }
        // A group that is back to the structure it was opened with has nothing
        // structural left to save.
        if pdfStructureUndoStack.allSatisfy({ $0.groupID != entry.groupID }) {
            pdfStructureEditedGroups.remove(entry.groupID)
        }
        preloadThumbnails()
    }

    // MARK: - Custom Background Images

    private func pickWatermarkImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .svg, .image]
        panel.title = String(localized: "Choose Watermark Image")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        watermarkSettings.imagePath = url.path
        watermarkSettings.isEnabled = true
    }

    private func addCustomBackgroundImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let path = appSettings?.addCustomBackgroundImage(from: url) {
            selectedWallpaper = .customImage(path: path)
        }
    }

    private func removeCustomBackgroundImage(_ path: String) {
        if case .customImage(let current) = selectedWallpaper, current == path {
            selectedWallpaper = nil
        }
        appSettings?.removeCustomBackgroundImage(at: path)
    }

    // MARK: - Session Management

    /// Snapshots the current @State values back into the active ImageSession.
    private func saveActiveSessionState() {
        guard let session = activeSession else { return }
        session.image = image
        // A new raw image (e.g. destructive resize) invalidates the compressed
        // copy Capture History may have cached — it encodes the OLD pixels.
        if session.rawImage !== rawImage {
            session.rawImageData = nil
            session.rawImagePointSize = .zero
        }
        session.rawImage = rawImage
        session.currentDisplayCGImage = currentDisplayCGImage
        session.metadata = imageMetadata
        session.dpiScaleFactor = dpiScaleFactor
        session.imagePixelSize = imagePixelSize
        session.screenshotCropRect = screenshotCropRect
        session.annotations = annotations
        session.selectedAnnotationID = selectedAnnotationID
        session.isCropping = isCropping
        session.cropRect = cropRect
        session.preCropScreenshotCropRect = preCropScreenshotCropRect
        session.preCropSnapshot = preCropSnapshot
        session.zoomLevel = zoomLevel
        session.fitScale = fitScale
        session.selectedWallpaper = selectedWallpaper
        session.editorAspectRatioID = editorAspectRatioID
        session.editorPadding = editorPadding
        session.editorCornerRadius = editorCornerRadius
        session.shadowIntensity = shadowIntensity
        session.screenshotAlignment = screenshotAlignment
        session.watermarkSettings = watermarkSettings
        session.photoAdjustments = photoAdjustments
        session.rotationSteps = rotationSteps
        session.straightenAngle = straightenAngle
        session.flipHorizontal = flipHorizontal
        session.flipVertical = flipVertical
        session.undoStack = undoStack
        session.undoSequences = undoSequences
        session.templateRenderer = templateRenderer
        session.generateThumbnail()
    }

    /// Populates @State from the given ImageSession. Sets `isRestoringSession` for
    /// the duration of the surrounding render pass so the onChange observers don't
    /// treat these assignments as user edits.
    private func restoreSessionState(from session: ImageSession) {
        isRestoringSession = true

        // Supersede any in-flight display render — it belongs to the previous
        // session and must not commit into this one's @State.
        renderCoordinator.invalidate()

        // Rebuild the cached outline if we've switched to a different document.
        refreshPDFOutlineIfNeeded()

        image = session.image
        // A session that was never activated has no decoded image yet; the
        // caller kicks off `loadImage()` right after, which keeps us in
        // `.loading` until it resolves.
        imageLoadState = session.image != nil ? .ready : .loading
        rawImage = session.rawImage
        currentDisplayCGImage = session.currentDisplayCGImage
        imageMetadata = session.metadata
        imagePixelSize = session.imagePixelSize
        screenshotCropRect = session.screenshotCropRect
        dpiScaleFactor = session.dpiScaleFactor
        annotations = session.annotations
        selectedAnnotationID = session.selectedAnnotationID
        isCropping = session.isCropping
        cropRect = session.cropRect
        preCropScreenshotCropRect = session.preCropScreenshotCropRect
        preCropSnapshot = session.preCropSnapshot
        zoomLevel = session.zoomLevel
        zoomInsetX = ZoomAnchorGeometry.AxisInset()
        zoomInsetY = ZoomAnchorGeometry.AxisInset()
        fitScale = session.fitScale
        selectedWallpaper = session.selectedWallpaper
        editorAspectRatioID = session.editorAspectRatioID
        editorPadding = session.editorPadding
        editorCornerRadius = session.editorCornerRadius
        shadowIntensity = session.shadowIntensity
        screenshotAlignment = session.screenshotAlignment
        watermarkSettings = session.watermarkSettings
        photoAdjustments = session.photoAdjustments
        rotationSteps = session.rotationSteps
        straightenAngle = session.straightenAngle
        flipHorizontal = session.flipHorizontal
        flipVertical = session.flipVertical
        // Note: editorMode is intentionally NOT restored per-session — the active mode
        // is global to the editor window, not tied to the image being viewed.
        undoStack = session.undoStack
        undoSequences = session.undoSequences
        templateRenderer = session.templateRenderer

        // Clear on the next runloop tick — after SwiftUI has fired the onChange
        // observers for the assignments above.
        DispatchQueue.main.async {
            isRestoringSession = false
        }
    }

    /// Activate the session with the given id, restoring its persisted state and
    /// loading the image from disk if it hasn't been activated yet.
    private func switchToSession(_ id: UUID) {
        guard id != activeSessionID,
              let target = sessions.first(where: { $0.id == id })
        else { return }
        // Settle any in-flight render/shift so the stored session state is a
        // consistent image + annotations pair.
        flushPendingDisplayRender()
        flushSiblingTemplateSync()
        saveActiveSessionState()
        activeSessionID = id
        restoreSessionState(from: target)
        // Edit mode (photo adjustments) doesn't apply to PDFs — snap to Annotate.
        if target.isPDF && editorMode == .edit {
            editorMode = .annotate
        }
        // The Text Selection tool is PDF-only — fall back to Select on images.
        if !target.isPDF && currentTool == .textSelect {
            currentTool = .select
        }
        if target.image == nil {
            loadImage()
        } else {
            updateFitScale(viewSize: lastViewSize)
        }
    }

    /// Removes one or more pages from the strip — the × button, and the source
    /// half of a cross-window move.
    ///
    /// For a PDF page this also deletes the page from the in-memory
    /// `PDFDocument`. Dropping only the session would leave the page in the
    /// document that drives the continuous-scroll view, the page count, Find and
    /// the outline — the page would visibly survive its own delete button.
    /// The file on disk is untouched until the user saves.
    ///
    /// Never empties the window: an editor with nothing open has nothing to
    /// show, and there is no such thing as a zero-page PDF. Only an ⌥-drag of
    /// every open page can ask for that, and there the pages survive in the
    /// window they were dropped into — the source just keeps its copy.
    private func removeSessions(_ ids: [UUID]) {
        let idSet = Set(ids)
        let doomed = sessions.filter { idSet.contains($0.id) }
        guard !doomed.isEmpty, doomed.count < sessions.count else { return }

        flushPendingDisplayRender()
        saveActiveSessionState()

        // Deleting pages out of a multi-page document edits the document.
        // Deleting *every* open page of one just closes that document in the
        // editor — there is nothing left to save.
        var structureUndoPushed = false
        for session in doomed {
            guard let groupID = session.pdfGroupID,
                  let src = session.pdfPageSource,
                  sessions.filter({ $0.pdfGroupID == groupID }).count
                      > doomed.filter({ $0.pdfGroupID == groupID }).count
            else { continue }
            if !structureUndoPushed {
                pushPDFStructureUndo()
                structureUndoPushed = true
            }
            guard PDFService.removePage(src.page, from: src.document) else { continue }
            pdfStructureEditedGroups.insert(groupID)
        }

        let losingActive = activeSessionID.map(idSet.contains) ?? false
        let firstIdx = sessions.firstIndex { idSet.contains($0.id) } ?? 0
        sessions.removeAll { idSet.contains($0.id) }
        stripSelection.subtract(idSet)

        if losingActive, !sessions.isEmpty {
            // Land on the page just above the block that went, or the new first.
            let nextID = sessions[min(max(firstIdx - 1, 0), sessions.count - 1)].id
            activeSessionID = nextID
            if let target = sessions.first(where: { $0.id == nextID }) {
                restoreSessionState(from: target)
                if target.isPDF && editorMode == .edit {
                    editorMode = .annotate
                }
                if !target.isPDF && currentTool == .textSelect {
                    currentTool = .select
                }
                if target.image == nil {
                    loadImage()
                } else {
                    updateFitScale(viewSize: lastViewSize)
                }
            }
        }
        syncPDFOutlineAfterStructureChange()
    }

    private func removeSession(_ id: UUID) {
        removeSessions([id])
    }

    // MARK: - PDF Page Management

    /// Moves a page within the strip. Reorders `sessions` and — for a PDF group —
    /// mirrors the new order onto the `PDFDocument`, so the page indices that
    /// drive navigation, Find, continuous scroll and export all follow.
    private func movePage(from: Int, to: Int) {
        guard sessions.indices.contains(from) else { return }
        let groupID = sessions[from].pdfGroupID
        // One undo entry per drag, not per `dropEntered` — the strip re-runs this
        // on every hover step. Recorded on the first actual move rather than at
        // drag start, so picking a thumbnail up and putting it back costs no ⌘Z.
        if groupID != nil, !pageDragPushedUndo {
            pushPDFStructureUndo()
            pageDragPushedUndo = true
        }
        sessions.move(fromOffsets: IndexSet(integer: from),
                      toOffset: to > from ? to + 1 : to)
        guard let groupID else { return }
        let group = sessions.filter { $0.pdfGroupID == groupID }
        guard let document = group.first?.pdfPageSource?.document else { return }
        PDFService.reorder(document, toMatch: group.compactMap { $0.pdfPageSource?.page })
        pdfStructureEditedGroups.insert(groupID)
        // Deliberately no outline re-parse: this runs on every `dropEntered`
        // while a thumbnail is dragged, and reordering invalidates nothing in
        // the outline — its destinations still resolve, by page identity.
    }

    /// Moves a whole selection to one strip position, in a single commit.
    ///
    /// `movePage` swaps one neighbour per hover step, which can't express a set
    /// — so a multi-page drag (and a drop on the trailing append zone, which has
    /// no neighbour to swap with) shows an insertion caret and lands here.
    private func movePages(_ ids: [UUID], to index: Int) {
        let idSet = Set(ids)
        let moving = sessions.filter { idSet.contains($0.id) }
        guard !moving.isEmpty else { return }

        // Count only the pages that STAY above the drop point: the dragged ones
        // are about to be pulled out of the array, so the raw strip index would
        // land short by however many of them sit above it.
        let landing = sessions.prefix(index).filter { !idSet.contains($0.id) }.count
        var reordered = sessions.filter { !idSet.contains($0.id) }
        guard landing <= reordered.count else { return }
        reordered.insert(contentsOf: moving, at: landing)
        guard reordered.map(\.id) != sessions.map(\.id) else { return }

        let groupID = moving.first?.pdfGroupID
        // One undo entry per drag, like `movePage` — a drag that ends where it
        // started costs no ⌘Z.
        if groupID != nil, !pageDragPushedUndo {
            pushPDFStructureUndo()
            pageDragPushedUndo = true
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            sessions = reordered
        }

        guard let groupID else { return }
        let group = sessions.filter { $0.pdfGroupID == groupID }
        guard let document = group.first?.pdfPageSource?.document else { return }
        PDFService.reorder(document, toMatch: group.compactMap { $0.pdfPageSource?.page })
        pdfStructureEditedGroups.insert(groupID)
    }

    // MARK: - Cross-Window Page Transfer

    /// The PDF document a dropped page should join: the active page's, else the
    /// first PDF open in this window. `nil` in a window holding only images.
    private var pdfInsertTarget: (document: PDFDocument, groupID: UUID, sourceURL: URL)? {
        let anchor = activeSession?.isPDF == true
            ? activeSession
            : sessions.first(where: { $0.isPDF })
        guard let anchor,
              let src = anchor.pdfPageSource,
              let groupID = anchor.pdfGroupID else { return nil }
        return (src.document, groupID, anchor.imageURL)
    }

    /// Takes pages dragged in from another editor window's thumbnail strip.
    ///
    /// Both windows live in the same process, so what arrives are the source
    /// `ImageSession` objects themselves — annotations, crop, rotation and all.
    /// They are never adopted as they stand: a page has to be re-expressed in
    /// this window's terms (a copy of the `PDFPage` inside *this* document, or a
    /// plain raster session) or the two windows would share mutable state, and
    /// the donor deallocating would take the page's content with it.
    private func acceptDraggedSessions(_ incoming: [ImageSession], at index: Int) {
        guard !incoming.isEmpty else { return }
        flushPendingDisplayRender()
        saveActiveSessionState()

        let landing = min(max(index, 0), sessions.count)
        let added = pdfInsertTarget.map { adoptAsPDFPages(incoming, at: landing, target: $0) }
            ?? adoptAsImageSessions(incoming)
        guard !added.isEmpty else { return }

        withAnimation(.easeInOut(duration: 0.2)) {
            sessions.insert(contentsOf: added, at: landing)
        }
        syncPDFOutlineAfterStructureChange()
        preloadThumbnails()
    }

    /// Re-expresses dragged pages as pages of THIS window's document.
    ///
    /// A PDF page is copied out of its own document (see
    /// `PDFService.importablePages` on why a shared page object is a trap),
    /// keeping the donor's crop and transforms, which are display-pipeline
    /// state expressed against the page raster. A raster session is wrapped as
    /// one page from its *composed* image, exactly like a dropped image file —
    /// so a screenshot arrives with its crop, template and adjustments already
    /// in the page, and its own copies of those must be reset.
    private func adoptAsPDFPages(
        _ incoming: [ImageSession],
        at stripIndex: Int,
        target: (document: PDFDocument, groupID: UUID, sourceURL: URL)
    ) -> [ImageSession] {
        var adopted: [(page: PDFPage, origin: ImageSession, wasPDF: Bool)] = []
        for origin in incoming {
            if let src = origin.pdfPageSource, let copy = src.page.copy() as? PDFPage {
                adopted.append((copy, origin, true))
            } else if let image = origin.image ?? origin.rawImage,
                      let page = PDFService.page(from: image) {
                adopted.append((page, origin, false))
            }
        }
        guard !adopted.isEmpty else { return [] }

        pushPDFStructureUndo()

        // Translate the strip index into a document index the way `insertPages`
        // does — the strip can also hold plain images, which have no position
        // in the document.
        let anchorIndex = stripIndex < sessions.count
            ? sessions[stripIndex].pdfPageSource
                .flatMap { $0.document === target.document && $0.pageIndex >= 0 ? $0.pageIndex : nil }
            : nil
        PDFService.insert(adopted.map(\.page), into: target.document,
                          at: anchorIndex ?? target.document.pageCount)
        pdfStructureEditedGroups.insert(target.groupID)

        let backingScale = displayBackingScale
        return adopted.map { page, origin, wasPDF in
            let source = PDFPageSource(document: target.document, page: page,
                                       sourceURL: target.sourceURL)
            let session = origin.duplicate(pdfPageSource: source, pdfGroupID: target.groupID)

            // Document-wide settings belong to this document, not the donor's.
            session.watermarkSettings = watermarkSettings
            session.zoomLevel = zoomLevel

            // The page re-rasterises here at this window's backing scale, and a
            // raster donor was re-wrapped at its own pixel size, so the pixel
            // space the annotations live in has changed by this much.
            let pointSize = page.rotatedMediaBoxSize
            let donorWidth = wasPDF
                ? (origin.rawImage?.size.width ?? 0)
                : origin.imagePixelSize.width
            let scale = donorWidth > 0
                ? (pointSize.width * backingScale).rounded() / donorWidth
                : 1
            session.annotations = Self.rescaleAnnotations(origin.annotations, by: scale)

            if wasPDF {
                session.screenshotCropRect = session.screenshotCropRect.applying(
                    CGAffineTransform(scaleX: scale, y: scale))
            } else {
                // Everything the donor's pipeline would have applied is already
                // drawn into the page; re-applying it would double up.
                session.screenshotCropRect = .zero
                session.rotationSteps = 0
                session.straightenAngle = 0
                session.flipHorizontal = false
                session.flipVertical = false
                session.photoAdjustments = .default
            }

            // Drop the donor's bitmaps so `preloadThumbnails` renders the page
            // through this window's pipeline. The thumbnail is kept as-is: it
            // already shows the right pixels, so the strip has something to draw
            // until the real render lands.
            session.image = nil
            session.rawImage = nil
            session.currentDisplayCGImage = nil
            session.imagePixelSize = .zero
            return session
        }
    }

    /// Takes dragged pages into a window that holds plain images: each becomes
    /// a standalone raster session.
    ///
    /// A PDF page needs no conversion — its session's `rawImage` already *is*
    /// the rendered page, and its crop, rotation and annotations are all
    /// expressed against that raster, so dropping the PDF backing is the whole
    /// job. (`duplicate()` with no page source does exactly that.)
    private func adoptAsImageSessions(_ incoming: [ImageSession]) -> [ImageSession] {
        var added: [ImageSession] = []
        for origin in incoming {
            let copy = origin.duplicate()
            if copy.rawImage == nil,
               let src = origin.pdfPageSource,
               let cg = src.renderPage(backingScale: displayBackingScale) {
                let nsImage = NSImage(size: NSSize(width: cg.width, height: cg.height))
                nsImage.addRepresentation(NSBitmapImageRep(cgImage: cg))
                copy.rawImage = nsImage
                copy.screenshotCropRect = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
            }
            guard copy.rawImage != nil else { continue }
            // `preloadThumbnails` skips a session that already has a raw image,
            // so render the display bitmap and thumbnail here.
            renderSessionDisplay(copy)
            added.append(copy)
        }
        return added
    }

    /// Re-expresses annotations from one image-pixel space into another.
    ///
    /// Points, `fontSize` and `textWidth` are all stored in image pixels (see
    /// the resize path), so a page that rasterises at a different pixel size in
    /// the destination window — another display's backing scale, or an image
    /// re-wrapped as a page — has to take them with it. `curvature` is stored
    /// relative to its own segment and needs no scaling.
    private static func rescaleAnnotations(_ annotations: [Annotation], by scale: CGFloat) -> [Annotation] {
        guard scale > 0, scale != 1, !annotations.isEmpty else { return annotations }
        return annotations.map { ann in
            var a = ann
            a.startPoint = CGPoint(x: ann.startPoint.x * scale, y: ann.startPoint.y * scale)
            a.endPoint = CGPoint(x: ann.endPoint.x * scale, y: ann.endPoint.y * scale)
            if !ann.points.isEmpty {
                a.points = ann.points.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
            }
            a.style.fontSize = ann.style.fontSize * scale
            if let w = ann.textWidth {
                a.textWidth = w * scale
            }
            return a
        }
    }

    /// Inserts the pages of dropped/picked files into the open PDF at strip
    /// position `index`. PDFs contribute every page; images become one page each.
    ///
    /// Pages go into the shared `PDFDocument` (as detached copies) rather than
    /// into standalone sessions, so the whole document stays one group: page
    /// numbering, continuous scroll, Find and the single-file PDF export all
    /// keep working across the added pages.
    private func insertPages(from urls: [URL], at index: Int) {
        guard let anchor = activeSession ?? sessions.first,
              let groupID = anchor.pdfGroupID,
              let document = anchor.pdfPageSource?.document else { return }

        let pages = urls.flatMap { PDFService.importablePages(from: $0) }
        guard !pages.isEmpty else { return }

        flushPendingDisplayRender()
        saveActiveSessionState()
        pushPDFStructureUndo()

        // The strip index is a session index; translate it to a document index
        // via the page currently sitting there (the strip can also hold plain
        // images, which have no document position of their own).
        let clamped = min(max(index, 0), sessions.count)
        let anchorIndex = clamped < sessions.count
            ? sessions[clamped].pdfPageSource
                .flatMap { $0.document === document && $0.pageIndex >= 0 ? $0.pageIndex : nil }
            : nil
        let documentIndex = anchorIndex ?? document.pageCount

        PDFService.insert(pages, into: document, at: documentIndex)
        var newSessions: [ImageSession] = []
        for page in pages {
            let source = PDFPageSource(document: document, page: page, sourceURL: anchor.imageURL)
            let session = ImageSession(pdfPageSource: source, pdfGroupID: groupID)
            // Document-wide settings are mirrored across the group (see
            // `watermarkSettingsBinding` / `syncZoomToPDFGroup`), so a page added
            // later has to join at the same settings rather than at the defaults.
            session.watermarkSettings = watermarkSettings
            session.zoomLevel = zoomLevel
            newSessions.append(session)
        }
        sessions.insert(contentsOf: newSessions, at: clamped)
        pdfStructureEditedGroups.insert(groupID)
        syncPDFOutlineAfterStructureChange()
        preloadThumbnails()
    }

    /// Files dropped on the strip or the canvas.
    ///
    /// What that means depends on the window: a PDF takes them in as **pages**
    /// of the document it already holds, while a window of plain images opens
    /// them **alongside** what's there. Dropping a PDF on a screenshot can't
    /// splice pages into a raster image, and rasterising it would throw away a
    /// document — so it joins as its own page group, the way opening the two
    /// files together would.
    private func insertDroppedFiles(_ urls: [URL], at index: Int) {
        if pdfInsertTarget != nil {
            insertPages(from: urls, at: index)
        } else {
            openDroppedFiles(urls, at: index)
        }
    }

    /// Adds dropped files to a window that isn't a PDF, at strip position
    /// `index`. Images become one session each; a PDF contributes all of its
    /// pages as a group, so it stays exportable as a document.
    private func openDroppedFiles(_ urls: [URL], at index: Int) {
        var added: [ImageSession] = []
        for url in urls {
            if url.pathExtension.lowercased() == "pdf" {
                added.append(contentsOf: PDFService.loadPages(from: url))
            } else if DroppedFiles.insertableExtensions.contains(url.pathExtension.lowercased()) {
                added.append(ImageSession(imageURL: url))
            }
        }
        guard !added.isEmpty else { return }

        flushPendingDisplayRender()
        saveActiveSessionState()

        // A freshly opened session starts at bare defaults; give it the
        // window's current look, the way `propagateInitialTemplateToOtherSessions`
        // does for the images the editor opened with.
        for session in added {
            session.editorPadding = editorPadding
            session.editorCornerRadius = editorCornerRadius
            // Never carry a template background onto a PDF page.
            session.selectedWallpaper = session.isPDF ? nil : selectedWallpaper
            session.shadowIntensity = shadowIntensity
            session.editorAspectRatioID = editorAspectRatioID
            session.screenshotAlignment = screenshotAlignment
            session.watermarkSettings = watermarkSettings
        }

        withAnimation(.easeInOut(duration: 0.2)) {
            sessions.insert(contentsOf: added, at: min(max(index, 0), sessions.count))
        }
        syncPDFOutlineAfterStructureChange()
        preloadThumbnails()
    }

    /// Opens a picker for pages to add, inserting them after the current page.
    private func promptToAddPages() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Add Pages")
        panel.prompt = String(localized: "Add")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.pdf, .image]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let after = sessions.firstIndex(where: { $0.id == activeSessionID }).map { $0 + 1 }
        insertPages(from: panel.urls, at: after ?? sessions.count)
    }

    /// Re-parses the outline after pages were added, removed or reordered —
    /// entries can now point at pages that are gone or have moved. Forces the
    /// cache miss `refreshPDFOutlineIfNeeded` would otherwise skip (the group id
    /// hasn't changed).
    private func syncPDFOutlineAfterStructureChange() {
        outlineGroupID = nil
        refreshPDFOutlineIfNeeded()
    }

    // MARK: - Save

    /// Returns the current CGImage for rendering/export, using the stored reference
    /// to avoid re-scaling via NSImage.cgImage(forProposedRect:).
    private func currentCGImage() -> CGImage? {
        if let cg = currentDisplayCGImage { return cg }
        return image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Produce the final composited image (page/screenshot + annotations +
    /// watermark) for a raster export path (clipboard, PNG, print).
    ///
    /// For an *uncropped* PDF page this re-rasterizes from the source page at the
    /// scan's native resolution so a high-DPI document isn't downsampled to the
    /// editor's on-screen resolution (point size × backing scale). Cropped PDF
    /// pages and non-PDF sessions composite onto the existing display raster.
    /// "Uncropped" is detected by comparing the display raster's pixel size to
    /// the full page size — a crop produces a smaller display image.
    private func composedRasterOutput(
        pdfPage: PDFPage?,
        displayCG: CGImage?,
        annotations: [Annotation],
        watermark: WatermarkSettings,
        renderer: AnnotationRenderer
    ) -> CGImage? {
        if let page = pdfPage {
            let full = page.rotatedMediaBoxSize
            let fullW = Int((full.width * displayBackingScale).rounded())
            let fullH = Int((full.height * displayBackingScale).rounded())
            let isCropped = displayCG.map { $0.width != fullW || $0.height != fullH } ?? false
            if !isCropped,
               let native = renderer.renderPDFPageNative(
                   page: page,
                   annotations: annotations,
                   displayBackingScale: displayBackingScale,
                   watermark: watermark
               ) {
                return native
            }
        }
        guard let cg = displayCG else { return nil }
        return try? renderer.render(
            image: cg,
            annotations: annotations,
            cropRect: nil,
            watermark: watermark
        )
    }

    /// The active session's PDF page, if it is a PDF session.
    private func activePDFPage() -> PDFPage? {
        activeSession?.pdfPageSource?.page
    }

    private func copyToClipboard() {
        copyToClipboardSilent()
        onDismiss()
    }

    /// Copies the current image to the clipboard without dismissing the editor.
    /// Returns false when there was nothing to copy.
    @discardableResult
    private func copyToClipboardSilent() -> Bool {
        commitPendingCrop()
        flushPendingDisplayRender()
        let renderer = AnnotationRenderer()
        renderer.styleScale = dpiScaleFactor
        guard let outputImage = composedRasterOutput(
            pdfPage: activePDFPage(),
            displayCG: currentCGImage(),
            annotations: annotations,
            watermark: watermarkSettings,
            renderer: renderer
        ) else { return false }

        let bitmapRep = NSBitmapImageRep(cgImage: outputImage)
        let size = NSSize(width: outputImage.width, height: outputImage.height)
        let finalImage = NSImage(size: size)
        finalImage.addRepresentation(bitmapRep)

        NSPasteboard.general.clearContents()

        // Write a single pasteboard item that carries both a file URL (so apps
        // like Slack derive a filename) and the TIFF image data. Using separate
        // writeObjects entries caused recipient apps to see two images.
        if let pngData = bitmapRep.representation(using: .png, properties: [:]) {
            let item = NSPasteboardItem()
            // Unique name per copy: a fixed name lets a later copy (e.g. from a
            // second editor window) overwrite the file a recipient app hasn't
            // read yet. Only attach the URL if the write actually succeeded.
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("SimplShot_pasted_\(UUID().uuidString.prefix(8)).png")
            if (try? pngData.write(to: tempURL)) != nil {
                item.setString(tempURL.absoluteString, forType: .fileURL)
            }
            if let tiffData = finalImage.tiffRepresentation {
                item.setData(tiffData, forType: .tiff)
            }
            item.setData(pngData, forType: .png)
            return NSPasteboard.general.writeObjects([item])
        } else {
            return NSPasteboard.general.writeObjects([finalImage])
        }
    }

    /// Discard all in-memory edits across every session and close the editor without
    /// writing to disk. The on-disk files remain untouched.
    private func cancelEdits() {
        // If there are any pending edits (annotations, adjustments, crop, etc.),
        // confirm before throwing them away.
        let hasEdits = sessions.contains { session in
            !session.annotations.isEmpty ||
            !session.photoAdjustments.isDefault ||
            !session.undoStack.isEmpty ||
            (session.id == activeSessionID &&
             (!annotations.isEmpty || !photoAdjustments.isDefault || !undoStack.isEmpty))
        }
        if hasEdits {
            let alert = NSAlert()
            alert.messageText = String(localized: "Discard Edits?")
            alert.informativeText = String(localized: "All unsaved annotations and adjustments will be lost.")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "Discard"))
            alert.addButton(withTitle: String(localized: "Keep Editing"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        onDismiss()
    }

    private func sessionHasEdits(_ session: ImageSession) -> Bool {
        !session.annotations.isEmpty ||
        !session.photoAdjustments.isDefault ||
        session.watermarkSettings.isEnabled ||
        session.selectedWallpaper != nil ||
        !session.undoStack.isEmpty
    }

    private func saveOverwrite() {
        commitPendingCrop()
        do {
            flushPendingDisplayRender()
            saveActiveSessionState()

            // Group PDF sessions by their shared pdfGroupID and export each group
            // as a single multi-page PDF. Non-PDF sessions export individually.
            var handledPDFGroups: Set<UUID> = []
            for session in sessions {
                if let groupID = session.pdfGroupID {
                    guard !handledPDFGroups.contains(groupID) else { continue }
                    handledPDFGroups.insert(groupID)
                    let groupSessions = sessions.filter { $0.pdfGroupID == groupID }
                    let groupHasEdits = pdfStructureEditedGroups.contains(groupID)
                        || groupSessions.contains { sessionHasEdits($0) }
                    if groupHasEdits {
                        try PDFExportService.exportPDF(
                            sessions: groupSessions,
                            backingScale: displayBackingScale,
                            to: session.imageURL
                        )
                    }
                } else if sessionHasEdits(session) {
                    try writeSession(session, to: session.imageURL)
                }
            }

            if sessions.count == 1 {
                copyToClipboardSilent()
            }
            requestReviewIfEligible()
            onDismiss()
        } catch AnnotationRenderer.RenderError.unsupportedEncodeFormat {
            // Source is a decode-only format (e.g. JPEG XL) with no encodable
            // equivalent — can't overwrite in place, so offer "Save As" instead.
            saveAs()
        } catch {
            showSaveError(error)
        }
    }

    /// Render and write one session to `url`. Returns silently when the session
    /// has no image data (e.g. user never activated this image — no edits to save).
    private func writeSession(_ session: ImageSession, to url: URL) throws {
        let cg = session.currentDisplayCGImage
            ?? session.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        guard let cgImage = cg else { return }

        let renderer = AnnotationRenderer()
        renderer.styleScale = session.dpiScaleFactor
        let outputImage = try renderer.render(
            image: cgImage,
            annotations: session.annotations,
            cropRect: nil,
            watermark: session.watermarkSettings
        )
        try Self.writeImage(outputImage, to: url)
    }

    /// Write a CGImage to disk, picking the encoder from the URL's extension.
    /// Covers every format the app can open (Finder/drag-drop/Open File), so a
    /// save-overwrite never writes mismatched bytes (e.g. JPEG data into a .gif).
    static func writeImage(_ cgImage: CGImage, to url: URL) throws {
        let ext = url.pathExtension.lowercased()

        #if !APPSTORE
        if ext == "webp" {
            let data = try ScreenshotService.webPData(from: cgImage)
            try data.write(to: url)
            return
        }
        #endif

        let utType: CFString
        var isLossy = false
        switch ext {
        case "png":         utType = UTType.png.identifier as CFString
        case "heic":        utType = UTType.heic.identifier as CFString; isLossy = true
        case "tiff", "tif": utType = UTType.tiff.identifier as CFString
        case "gif":         utType = UTType.gif.identifier as CFString
        case "bmp":         utType = UTType.bmp.identifier as CFString
        case "avif":        utType = "public.avif" as CFString; isLossy = true
        // HEIF is decode-only in ImageIO; HEIC is the equivalent encodable
        // container (HEIF + HEVC), so a .heif overwrite stays a valid HEIF file.
        case "heif":        utType = "public.heic" as CFString; isLossy = true
        case "jp2":         utType = "public.jpeg-2000" as CFString; isLossy = true
        case "psd":         utType = "com.adobe.photoshop-image" as CFString
        // JPEG XL: ImageIO can decode but not encode, and there is no equivalent
        // container — overwrite is impossible. Caller falls back to "Save As".
        case "jxl":         throw AnnotationRenderer.RenderError.unsupportedEncodeFormat
        default:            utType = UTType.jpeg.identifier as CFString; isLossy = true
        }

        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: 72.0,
            kCGImagePropertyDPIHeight: 72.0,
        ]
        if isLossy {
            properties[kCGImageDestinationLossyCompressionQuality] = 0.9
        }

        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, utType, 1, nil) else {
            throw AnnotationRenderer.RenderError.cannotCreateOutputImage
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw AnnotationRenderer.RenderError.cannotCreateOutputImage
        }
    }

    private func saveAs() {
        commitPendingCrop()
        flushPendingDisplayRender()

        let panel = NSSavePanel()

        // Held for the lifetime of the (modal) panel so its popup target stays alive.
        var formatPicker: SaveFormatPicker?

        if isPDFSession {
            // A PDF can be saved as a document (every page, vector, structure
            // preserved) or as a picture of the page being edited. Both are
            // reasonable things to want from "Save As", so the same accessory
            // popup the raster path uses offers PDF first and then the image
            // formats — the caption spells out which pages each one writes, so
            // "PNG" can't be mistaken for "the whole document".
            let formats: [SaveFormatPicker.Format] =
                [.init(label: "PDF", type: .pdf, ext: "pdf")] + Self.rasterSaveFormats()

            panel.nameFieldStringValue = imageURL.deletingPathExtension().lastPathComponent + ".pdf"
            panel.allowedContentTypes = [formats[0].type]

            let pageCount = activeSession?.pdfGroupID
                .map { id in sessions.filter { $0.pdfGroupID == id }.count } ?? 1
            let pageNumber = currentPDFPageNumber ?? 1
            let picker = SaveFormatPicker(formats: formats, panel: panel) { format in
                guard pageCount > 1 else { return nil }
                // "All pages" carries no count on purpose: a count here would
                // need a plural variation in every language (Russian has four
                // categories) to say nothing the popup doesn't already imply.
                // The page line has two numbers, so its placeholders are
                // positional or the substitution silently misorders.
                return format.type == .pdf
                    ? String(localized: "All pages")
                    : String(localized: "Page \(pageNumber) of \(pageCount)")
            }
            panel.accessoryView = picker.makeAccessoryView()
            formatPicker = picker
        } else {
            let ext = imageURL.pathExtension.lowercased()
            let jp2Type = UTType("public.jpeg-2000")
            let psdType = UTType("com.adobe.photoshop-image")
            let sourceType: UTType
            switch ext {
            case "png":          sourceType = .png
            // HEIF re-encodes as its equivalent HEIC container.
            case "heic", "heif": sourceType = .heic
            case "jp2":          sourceType = jp2Type ?? .png
            case "psd":          sourceType = psdType ?? .png
            // JPEG XL is decode-only — default to lossless PNG, not lossy JPEG.
            case "jxl":          sourceType = .png
            #if !APPSTORE
            case "webp":         sourceType = .webP
            #endif
            default:             sourceType = .jpeg
            }
            // Offer every supported raster format via an accessory popup,
            // defaulting to the source image's format (first entry). PDF goes
            // last: it's the odd one out — the only format here that writes
            // every open image rather than the one being edited.
            var formats = Self.rasterSaveFormats()
            if let idx = formats.firstIndex(where: { $0.type == sourceType }) {
                formats.insert(formats.remove(at: idx), at: 0)
            }
            formats.append(.init(label: "PDF", type: .pdf, ext: "pdf"))

            let baseName = imageURL.deletingPathExtension().lastPathComponent
            panel.nameFieldStringValue = baseName
            panel.allowedContentTypes = [formats[0].type]

            // With one image open every format writes the same single picture,
            // so the caption would only state the obvious.
            let imageCount = sessions.count
            let picker = SaveFormatPicker(formats: formats, panel: panel) { format in
                guard imageCount > 1 else { return nil }
                return format.type == .pdf
                    ? String(localized: "All images, one per page")
                    : String(localized: "Current image only")
            }
            panel.accessoryView = picker.makeAccessoryView()
            formatPicker = picker
        }
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = formatPicker  // keep alive until the panel closes
        // Again: background renders of the other images may have been queued
        // (or still be running) while the panel was up, and the PDF branch
        // below reads every session.
        flushPendingDisplayRender()

        // Branch on the URL, not on the popup: the user can type ".png" into
        // the name field directly, and the panel is free to append an extension
        // of its own. The file on disk is what has to match its contents.
        let savingAsPDF = url.pathExtension.lowercased() == "pdf"

        do {
            if isPDFSession, savingAsPDF, let groupID = activeSession?.pdfGroupID {
                saveActiveSessionState()
                let groupSessions = sessions.filter { $0.pdfGroupID == groupID }
                try PDFExportService.exportPDF(
                    sessions: groupSessions,
                    backingScale: displayBackingScale,
                    to: url
                )
            } else if isPDFSession {
                try exportPDFPageAsRaster(to: url)
                // Deliberately does NOT close the editor, unlike every other
                // Save As. Writing a picture of one page is exporting a copy,
                // not finishing with the document: the PDF itself is still
                // unsaved, and the window closes without prompting, so
                // dismissing here would silently discard the annotations on
                // every other page.
                requestReviewIfEligible()
                return
            } else if savingAsPDF {
                // A window of images saved as one document: every open image
                // becomes a page, in strip order.
                saveActiveSessionState()
                try PDFExportService.exportImagesAsPDF(
                    sessions: sessions,
                    backingScale: displayBackingScale,
                    to: url
                )
            } else {
                try exportAndSave(to: url)
            }
            requestReviewIfEligible()
            onDismiss()
        } catch {
            showSaveError(error)
        }
    }

    /// Every raster format "Save As" can write, in a fixed order. Shared so the
    /// image and PDF paths can never drift apart on which formats they offer.
    /// Format names are product names — deliberately not localized.
    private static func rasterSaveFormats() -> [SaveFormatPicker.Format] {
        var formats: [SaveFormatPicker.Format] = [
            .init(label: "PNG", type: .png, ext: "png"),
            .init(label: "JPEG", type: .jpeg, ext: "jpg"),
            .init(label: "HEIC", type: .heic, ext: "heic"),
        ]
        #if !APPSTORE
        formats.append(.init(label: "WebP", type: .webP, ext: "webp"))
        #endif
        if let jp2 = UTType("public.jpeg-2000") {
            formats.append(.init(label: "JPEG 2000", type: jp2, ext: "jp2"))
        }
        if let psd = UTType("com.adobe.photoshop-image") {
            formats.append(.init(label: "Photoshop", type: psd, ext: "psd"))
        }
        return formats
    }

    /// Writes the page being edited as a flat image.
    ///
    /// Goes through `composedRasterOutput`, the same helper clipboard and print
    /// use, so a scanned page exports at the resolution of the bitmap actually
    /// embedded in it rather than at its (much smaller) point size — and so a
    /// cropped page falls back to the cropped display raster instead of being
    /// re-drawn whole. See the PDF rendering notes in ARCHITECTURE/CLAUDE.md.
    private func exportPDFPageAsRaster(to url: URL) throws {
        let renderer = AnnotationRenderer()
        renderer.styleScale = dpiScaleFactor
        guard let outputImage = composedRasterOutput(
            pdfPage: activePDFPage(),
            displayCG: currentCGImage(),
            annotations: annotations,
            watermark: watermarkSettings,
            renderer: renderer
        ) else {
            throw PDFExportError.cannotRenderPage
        }
        try Self.writeImage(outputImage, to: url)
    }

    private func exportAndSave(to url: URL) throws {
        guard let cgImage = currentCGImage() else { return }

        let renderer = AnnotationRenderer()
        renderer.styleScale = dpiScaleFactor
        // Crop is applied destructively in applyCrop(), so at export time
        // the image is already the cropped region — no crop rect needed.
        let outputImage = try renderer.render(
            image: cgImage,
            annotations: annotations,
            cropRect: nil,
            watermark: watermarkSettings
        )
        try Self.writeImage(outputImage, to: url)
    }

    /// Request an App Store review after the user saves their 3rd screenshot with annotations.
    private func requestReviewIfEligible() {
        #if APPSTORE
        guard !annotations.isEmpty else { return }
        let key = Constants.UserDefaultsKeys.annotationSaveCount
        let count = UserDefaults.standard.integer(forKey: key) + 1
        UserDefaults.standard.set(count, forKey: key)
        if count == 3 {
            let alert = NSAlert()
            alert.messageText = String(localized: "Enjoying SimplShot?")
            alert.informativeText = String(localized: "We'd love your feedback — it helps us grow and make SimplShot even better!")
            alert.addButton(withTitle: String(localized: "Rate SimplShot"))
            alert.addButton(withTitle: String(localized: "Not Now"))
            alert.alertStyle = .informational
            if alert.runModal() == .alertFirstButtonReturn {
                requestReview()
            }
        }
        #endif
    }

    // MARK: - Print

    private func printImage() {
        commitPendingCrop()
        flushPendingDisplayRender()
        saveActiveSessionState()

        var images: [NSImage] = []
        let renderer = AnnotationRenderer()

        for session in sessions {
            let cg = session.currentDisplayCGImage
                ?? session.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            // Each session may have its own DPI (mixed 1×/2× images in one print job).
            renderer.styleScale = session.dpiScaleFactor
            let page = session.pdfPageSource?.page
            guard let outputCG = composedRasterOutput(
                pdfPage: page,
                displayCG: cg,
                annotations: session.annotations,
                watermark: session.watermarkSettings,
                renderer: renderer
            ) else { continue }
            let size = NSSize(width: outputCG.width, height: outputCG.height)
            let nsImage = NSImage(size: size)
            nsImage.addRepresentation(NSBitmapImageRep(cgImage: outputCG))
            images.append(nsImage)
        }

        guard !images.isEmpty else { return }

        let printView = MultiPagePrintView(images: images)
        let printOperation = NSPrintOperation(view: printView)
        printOperation.printInfo.horizontalPagination = .fit
        printOperation.printInfo.verticalPagination = .clip
        printOperation.printInfo.isHorizontallyCentered = true
        printOperation.printInfo.isVerticallyCentered = true

        // Add a rotation control to the system print panel so a wide (landscape)
        // screenshot can be rotated 90° to fill a portrait page, and vice versa.
        printOperation.printPanel.addAccessoryController(
            PrintRotationAccessoryController(printInfo: printOperation.printInfo)
        )

        printOperation.runModal(for: hostingWindow ?? NSApp.keyWindow ?? NSWindow(),
                                delegate: nil, didRun: nil, contextInfo: nil)
    }

    private func showSaveError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Save Failed")
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }
}

/// How each image is rotated relative to the page before being placed.
/// Stored as an `Int` in `NSPrintInfo.dictionary()` under `printRotationKey`
/// so the print-panel accessory and the print view share one source of truth.
private enum PrintRotation: Int, CaseIterable {
    case none = 0
    case auto = 1              // rotate 90° only when it fills the page better
    case clockwise = 2         // 90° clockwise
    case counterClockwise = 3  // 90° counterclockwise

    var localizedName: String {
        switch self {
        case .none:             return String(localized: "None")
        case .auto:             return String(localized: "Auto (fit page)")
        case .clockwise:        return String(localized: "90° Clockwise")
        case .counterClockwise: return String(localized: "90° Counterclockwise")
        }
    }

    /// Rotation to apply (in degrees, counterclockwise-positive) for a given
    /// image on a page of `pageSize`. `.auto` rotates only when the image's
    /// orientation differs from the page's.
    func angle(for imageSize: NSSize, pageSize: NSSize) -> CGFloat {
        switch self {
        case .none:             return 0
        case .clockwise:        return -90
        case .counterClockwise: return 90
        case .auto:
            let imageIsLandscape = imageSize.width >= imageSize.height
            let pageIsLandscape = pageSize.width >= pageSize.height
            return imageIsLandscape == pageIsLandscape ? 0 : 90
        }
    }
}

/// Key under which the chosen `PrintRotation` (raw value) is stored in the
/// shared `NSPrintInfo.dictionary()`.
private let printRotationKey = "SimplShotPrintRotation"

/// Reads the selected rotation out of a print info dictionary, defaulting to
/// `.auto` so landscape screenshots fill portrait pages without extra steps.
private func printRotation(from printInfo: NSPrintInfo) -> PrintRotation {
    let raw = (printInfo.dictionary()[printRotationKey] as? Int) ?? PrintRotation.auto.rawValue
    return PrintRotation(rawValue: raw) ?? .auto
}

/// Key under which the chosen scale (an integer percentage) is stored in the
/// shared `NSPrintInfo.dictionary()`.
private let printScaleKey = "SimplShotPrintScale"

/// Percentage presets offered by the Scale popup. 100 % = fit to page (the
/// default), smaller values shrink the content, larger values enlarge it (and
/// may spill past the page, which is then clipped).
private let printScalePresets = [25, 50, 75, 100, 125, 150, 200]

/// Reads the selected scale percentage, defaulting to 100 % (fit to page).
private func printScalePercent(from printInfo: NSPrintInfo) -> Int {
    (printInfo.dictionary()[printScaleKey] as? Int) ?? 100
}

/// A control added to the system print panel that lets the user rotate the
/// printed content 90° (e.g. print a landscape screenshot as portrait).
private final class PrintRotationAccessoryController: NSViewController, NSPrintPanelAccessorizing {
    private let printInfo: NSPrintInfo

    /// Selected rotation, as a `PrintRotation` raw value. `@objc dynamic` so the
    /// print panel can observe it (see `keyPathsForValuesAffectingPreview`) and
    /// refresh the preview when it changes.
    @objc dynamic var rotationMode: Int {
        didSet { printInfo.dictionary()[printRotationKey] = rotationMode }
    }

    /// Selected scale, as an integer percentage. `@objc dynamic` for the same
    /// preview-observation reason as `rotationMode`.
    @objc dynamic var scalePercent: Int {
        didSet { printInfo.dictionary()[printScaleKey] = scalePercent }
    }

    init(printInfo: NSPrintInfo) {
        self.printInfo = printInfo
        self.rotationMode = printRotation(from: printInfo).rawValue
        self.scalePercent = printScalePercent(from: printInfo)
        super.init(nibName: nil, bundle: nil)
        // Seed the dictionary so the print view sees the defaults immediately.
        printInfo.dictionary()[printRotationKey] = rotationMode
        printInfo.dictionary()[printScaleKey] = scalePercent
        title = "Layout"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private let rowHeight: CGFloat = 44
    private let leftInset: CGFloat = 20
    private let rightInset: CGFloat = 16

    override func loadView() {
        // Print-panel accessories are laid out by frame, not Auto Layout, so
        // build a frame-based view. Origin is bottom-left (view is not flipped).
        // The container is flexible-width so the panel can stretch it to fill
        // the accessory column (matching the width of the system sections); each
        // row's label is pinned left and its popup pinned right — native
        // label-left / value-right rows, like the "Media & Quality" card.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: rowHeight * 2))
        container.autoresizingMask = [.width]

        // Top row: Rotate. Bottom row: Scale. (Bottom-left origin → the top row
        // sits at the higher y.)
        let rotatePopup = makeRow(
            in: container, title: String(localized: "Rotate:"), centerY: rowHeight + rowHeight / 2,
            action: #selector(rotationChanged(_:)))
        for rotation in PrintRotation.allCases {
            let item = NSMenuItem(title: rotation.localizedName, action: nil, keyEquivalent: "")
            item.tag = rotation.rawValue
            rotatePopup.menu?.addItem(item)
        }
        rotatePopup.selectItem(withTag: rotationMode)

        let scalePopup = makeRow(
            in: container, title: String(localized: "Scale:"), centerY: rowHeight / 2,
            action: #selector(scaleChanged(_:)))
        for percent in printScalePresets {
            let item = NSMenuItem(title: "\(percent)%", action: nil, keyEquivalent: "")
            item.tag = percent
            scalePopup.menu?.addItem(item)
        }
        scalePopup.selectItem(withTag: scalePercent)

        // Hairline separator between the two rows, matching the system card.
        let separator = NSBox(frame: NSRect(x: leftInset, y: rowHeight,
                                            width: container.frame.width - leftInset, height: 1))
        separator.boxType = .separator
        separator.autoresizingMask = [.width]
        container.addSubview(separator)

        self.view = container
    }

    /// Builds one label-left / popup-right row and adds it to `container`,
    /// returning the popup so the caller can populate its menu.
    private func makeRow(in container: NSView, title: String,
                         centerY: CGFloat, action: Selector) -> NSPopUpButton {
        let label = NSTextField(labelWithString: title)
        label.alignment = .left
        label.sizeToFit()
        label.frame.origin = NSPoint(x: leftInset, y: centerY - label.frame.height / 2)
        label.autoresizingMask = [.maxXMargin]
        container.addSubview(label)

        let popupWidth: CGFloat = 210
        let popupHeight: CGFloat = 25
        let popup = NSPopUpButton(
            frame: NSRect(x: container.frame.width - rightInset - popupWidth,
                          y: centerY - popupHeight / 2,
                          width: popupWidth, height: popupHeight),
            pullsDown: false)
        popup.target = self
        popup.action = action
        popup.autoresizingMask = [.minXMargin]  // stay pinned to the right edge
        container.addSubview(popup)
        return popup
    }

    @objc private func rotationChanged(_ sender: NSPopUpButton) {
        rotationMode = sender.selectedTag()
    }

    @objc private func scaleChanged(_ sender: NSPopUpButton) {
        scalePercent = sender.selectedTag()
    }

    // MARK: NSPrintPanelAccessorizing

    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        let rotationName = (PrintRotation(rawValue: rotationMode) ?? .auto).localizedName
        return [
            [.itemName: "Rotation", .itemDescription: rotationName],
            [.itemName: "Scale", .itemDescription: "\(scalePercent)%"],
        ]
    }

    func keyPathsForValuesAffectingPreview() -> Set<String> {
        ["rotationMode", "scalePercent"]
    }
}

/// An NSView that paginates a list of images, one per printed page.
/// Each image is scaled to fit within the page's printable area while
/// preserving its aspect ratio, optionally rotated 90° (see `PrintRotation`).
private class MultiPagePrintView: NSView {
    private let images: [NSImage]

    init(images: [NSImage]) {
        self.images = images
        super.init(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Printable area of a single page (paper size minus margins) for the
    /// active print operation. All pagination math derives from this so the
    /// frame, page rects, and drawing stay consistent.
    private func printablePageSize() -> NSSize {
        let printInfo = NSPrintOperation.current?.printInfo ?? NSPrintInfo.shared
        let paperSize = printInfo.paperSize
        return NSSize(
            width: paperSize.width - printInfo.leftMargin - printInfo.rightMargin,
            height: paperSize.height - printInfo.topMargin - printInfo.bottomMargin
        )
    }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        // AppKit validates pagination immediately after this call, so the frame
        // must already span every page here — not just in `rectForPage`.
        // Leaving it at the init size trips an AppKit pagination assertion
        // (a debugger breakpoint) that halts the app under Xcode.
        let page = printablePageSize()
        frame = NSRect(x: 0, y: 0, width: page.width,
                       height: page.height * CGFloat(images.count))
        range.pointee = NSRange(location: 1, length: images.count)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        let pageSize = printablePageSize()
        frame = NSRect(x: 0, y: 0, width: pageSize.width,
                       height: pageSize.height * CGFloat(images.count))
        return NSRect(x: 0, y: pageSize.height * CGFloat(page - 1),
                      width: pageSize.width, height: pageSize.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current else { return }
        let printInfo = NSPrintOperation.current?.printInfo ?? NSPrintInfo.shared
        let pageSize = printablePageSize()
        let printableWidth = pageSize.width
        let printableHeight = pageSize.height
        let rotation = printRotation(from: printInfo)
        // User scale multiplies the fit-to-page size: 100 % = fit, <100 % shrinks,
        // >100 % enlarges (and may spill past the page, which is clipped).
        let userScale = CGFloat(printScalePercent(from: printInfo)) / 100.0

        for (index, image) in images.enumerated() {
            let pageOriginY = printableHeight * CGFloat(index)
            let pageRect = NSRect(x: 0, y: pageOriginY,
                                  width: printableWidth, height: printableHeight)
            guard dirtyRect.intersects(pageRect) else { continue }

            let imageSize = image.size
            guard imageSize.width > 0, imageSize.height > 0 else { continue }

            let angle = rotation.angle(for: imageSize, pageSize: pageSize)
            let rotated = abs(angle) == 90

            // When rotated 90°, the page's width/height axes swap relative to
            // the image, so fit against the swapped extents.
            let availW = rotated ? printableHeight : printableWidth
            let availH = rotated ? printableWidth : printableHeight
            let fitScale = min(availW / imageSize.width,
                               availH / imageSize.height,
                               1.0)
            let scale = fitScale * userScale
            let drawW = imageSize.width * scale
            let drawH = imageSize.height * scale

            context.saveGraphicsState()
            // Rotate about the page center, then draw the image centered there.
            let transform = NSAffineTransform()
            transform.translateX(by: printableWidth / 2,
                                 yBy: pageOriginY + printableHeight / 2)
            transform.rotate(byDegrees: angle)
            transform.concat()
            image.draw(in: NSRect(x: -drawW / 2, y: -drawH / 2, width: drawW, height: drawH),
                       from: .zero, operation: .sourceOver, fraction: 1.0)
            context.restoreGraphicsState()
        }
    }
}

/// Holder for in-flight pinch-zoom state. Magnify events multiply into
/// `pendingMagnification`; one zoom step (state write + canvas re-layout +
/// scroll-anchor correction) is in flight at a time, marked by a non-nil
/// `pendingScrollOrigin`. Ticks that arrive mid-flight accumulate and are
/// applied as the next step once the resize lands.
private final class MagnifyGestureState {
    var pendingMagnification: CGFloat = 1.0
    var pendingScrollOrigin: NSPoint?
    /// Bumped per zoom step so delayed fallbacks/settle passes can tell they're stale.
    var step = 0
    /// The zoom level the last anchored step set; a different value arriving
    /// means the zoom changed some other way (buttons, Fit) and insets reset.
    var expectedZoom: CGFloat = -1
    /// When the in-flight step began; a step that outlives `staleAfter` is abandoned.
    var stepStarted = Date.distantPast
    var lastLocationInWindow: NSPoint = .zero
}

/// Pure geometry for keeping the content point under the cursor fixed across a
/// zoom step. Both layouts are *not* a plain scale about the document origin,
/// which is what a naive `cursor * factor - offset` assumes:
///
/// - the single-page canvas has constant 20pt padding and is **centred** in a
///   document that is at least viewport-sized, so while the page is smaller
///   than the window its position in the document shifts with every step;
/// - the continuous PDF stack has constant top padding and inter-page spacing
///   (summed over every page above the cursor) and centres pages horizontally.
///
/// Each function therefore resolves the cursor to a position *within the
/// content* (a fraction of the canvas, or of a page) and re-places that
/// fraction in the new layout. Mirrors `EditorView`'s canvas padding and
/// `ContinuousPDFView`'s metrics — keep them in step.
enum ZoomAnchorGeometry {
    /// Canvas padding applied around `EditorCanvasView` in the editor.
    static let canvasPadding: CGFloat = 20
    static let continuousVerticalPadding: CGFloat = 16
    static let continuousPageSpacing: CGFloat = 14
    static let continuousHorizontalMargin: CGFloat = 32
    static let continuousMinPageWidth: CGFloat = 50

    /// Extra space added on one axis around the padded canvas so a zoom anchor
    /// stays reachable. A canvas smaller than the viewport is centred in a
    /// document that cannot scroll, so keeping a point near its edge under the
    /// cursor would need a NEGATIVE scroll origin; without this the origin
    /// clamps to 0 and the point drifts away from the cursor — off screen after
    /// a deep zoom. `lead`/`trail` are applied as padding before the centring
    /// frame, so they shift or extend the document instead.
    struct AxisInset: Equatable {
        var lead: CGFloat = 0
        var trail: CGFloat = 0
    }

    /// Where the canvas' leading edge sits in the document, and the document's
    /// length, for a canvas of `canvas` points with `inset` around its padding.
    static func axisLayout(viewport: CGFloat, canvas: CGFloat, inset: AxisInset,
                           padding: CGFloat = canvasPadding) -> (start: CGFloat, document: CGFloat) {
        let content = canvas + 2 * padding + inset.lead + inset.trail
        return ((max(viewport, content) - content) / 2 + inset.lead + padding,
                max(viewport, content))
    }

    /// Scroll origin AND inset along one axis that keep `cursor` (document
    /// space, in the old layout) under the same screen position at the new
    /// canvas size. The cursor is resolved to a fraction of the canvas, so the
    /// padding and centring don't skew it.
    static func canvasAxisPlacement(
        cursor: CGFloat, cursorOffset: CGFloat, viewport: CGFloat,
        oldCanvas: CGFloat, oldInset: AxisInset, newCanvas: CGFloat,
        padding: CGFloat = canvasPadding
    ) -> (origin: CGFloat, inset: AxisInset) {
        guard oldCanvas > 0 else { return (cursor - cursorOffset, AxisInset()) }
        let oldStart = axisLayout(viewport: viewport, canvas: oldCanvas, inset: oldInset, padding: padding).start
        // A cursor far out in the empty margin would otherwise demand a
        // blank gutter as wide as the distance to the page; bound it.
        let fraction = min(max((cursor - oldStart) / oldCanvas, -0.25), 1.25)
        // Where the canvas' leading edge must sit on SCREEN to keep the anchor.
        let wanted = cursorOffset - fraction * newCanvas

        let natural = axisLayout(viewport: viewport, canvas: newCanvas, inset: AxisInset(), padding: padding)
        let maxNatural = max(0, natural.document - viewport)
        let origin = natural.start - wanted
        if origin >= 0 && origin <= maxNatural { return (origin, AxisInset()) }

        let content = newCanvas + 2 * padding
        if origin < 0 {
            // Page has to sit further toward the leading edge's far side than
            // centring allows: push it with leading space.
            var lead = -2 * origin
            if content + lead > viewport { lead = wanted - padding }
            return (0, AxisInset(lead: max(0, lead), trail: 0))
        }
        if maxNatural == 0 {
            if wanted >= padding {
                return (0, AxisInset(lead: 0, trail: 2 * origin))
            }
            let scroll = padding - wanted
            return (scroll, AxisInset(lead: 0, trail: max(0, scroll + viewport - content)))
        }
        return (origin, AxisInset(lead: 0, trail: max(0, origin + viewport - content)))
    }

    /// Width of every page in the continuous stack — `ContinuousPDFView`'s own
    /// formula, zoom being relative to fit-to-width.
    static func continuousPageWidth(viewportWidth: CGFloat, zoom: CGFloat) -> CGFloat {
        max(max(viewportWidth - continuousHorizontalMargin, continuousMinPageWidth) * zoom,
            continuousMinPageWidth)
    }

    /// Scroll origin for the continuous PDF stack. `aspect(i)` is page `i`'s
    /// width/height; zoom is relative to fit-to-width, like `ContinuousPDFView`.
    static func continuousOrigin(
        cursor: CGPoint, cursorOffset: CGPoint, viewportWidth: CGFloat,
        pageCount: Int, aspect: (Int) -> CGFloat,
        oldZoom: CGFloat, newZoom: CGFloat
    ) -> CGPoint {
        guard pageCount > 0, oldZoom > 0 else {
            return CGPoint(x: cursor.x - cursorOffset.x, y: cursor.y - cursorOffset.y)
        }
        func pageWidth(_ zoom: CGFloat) -> CGFloat {
            continuousPageWidth(viewportWidth: viewportWidth, zoom: zoom)
        }
        func pageHeight(_ i: Int, width: CGFloat) -> CGFloat {
            let a = aspect(i)
            return a > 0 ? width / a : width
        }
        func left(_ width: CGFloat) -> CGFloat { (max(viewportWidth, width) - width) / 2 }

        let oldW = pageWidth(oldZoom), newW = pageWidth(newZoom)

        // Walk down to the page the cursor is over (or the nearest one: above
        // the first page / below the last extrapolates linearly).
        var oldTop = continuousVerticalPadding
        var newTop = continuousVerticalPadding
        var index = 0
        while index < pageCount - 1 {
            let oldH = pageHeight(index, width: oldW)
            if cursor.y < oldTop + oldH + continuousPageSpacing / 2 { break }
            oldTop += oldH + continuousPageSpacing
            newTop += pageHeight(index, width: newW) + continuousPageSpacing
            index += 1
        }

        let oldH = pageHeight(index, width: oldW)
        let newH = pageHeight(index, width: newW)
        let fx = (cursor.x - left(oldW)) / oldW
        let fy = oldH > 0 ? (cursor.y - oldTop) / oldH : 0
        return CGPoint(
            x: left(newW) + fx * newW - cursorOffset.x,
            y: newTop + fy * newH - cursorOffset.y
        )
    }
}

/// Coordinates the asynchronous display-render pipeline. Generations implement
/// latest-wins: stale queued renders are skipped before doing any work, and a
/// completed render commits only if it is newer than the last commit.
///
/// The template-driven annotation shift (padding/wallpaper/aspect/alignment
/// changes) is tracked as a running total (`cumulativeShift`) plus the portion
/// already applied (`appliedShift`). Each render snapshots the total at its
/// start and, at commit, applies exactly the difference to the applied amount —
/// so the shift lands once and only once no matter which renders get skipped
/// or commit progressively. (Tracking per-render deltas instead double-applies
/// when two overlapping renders both commit.)
///
/// Reference type so per-tick bookkeeping doesn't invalidate the SwiftUI view
/// tree; only `generation` crosses threads (guarded by the lock).
private final class DisplayRenderCoordinator {
    private let lock = NSLock()
    private var generation = 0

    // Main-thread-only bookkeeping.
    /// Total shift requested since the last invalidation. Running sum — never
    /// reduced by commits.
    var cumulativeShift: CGPoint = .zero
    /// The portion of `cumulativeShift` already applied to the annotations.
    private var appliedShift: CGPoint = .zero
    var lastCommittedGeneration = 0
    var hasUncommittedRender = false

    var isDirty: Bool { hasUncommittedRender || cumulativeShift != appliedShift }

    /// Returns the shift still owed up to `target` (a snapshot of
    /// `cumulativeShift`) and marks it applied. Commits happen in generation
    /// order, so targets are monotone and each delta is applied exactly once.
    func takeShift(upTo target: CGPoint) -> CGPoint {
        let delta = CGPoint(x: target.x - appliedShift.x, y: target.y - appliedShift.y)
        appliedShift = target
        return delta
    }

    func advanceGeneration() -> Int {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        return generation
    }

    func isCurrent(_ g: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return g == generation
    }

    // MARK: Sibling (non-active session) renders — main-thread only.

    /// Sessions owed a background render, with the token of the latest request.
    /// Presence means "owed"; tokens come from one global counter, so a job
    /// cancelled and re-requested can never be mistaken for the new request.
    private var siblingTokens: [UUID: Int] = [:]
    /// Not-yet-started requests, oldest first.
    private var siblingQueue: [UUID] = []
    private var siblingTokenCounter = 0
    /// One sibling job on the render queue at a time (see `pumpSiblingRenders`).
    var siblingRenderInFlight = false

    /// Asks for (another) render of `id`. A request made while its job is in
    /// flight supersedes that job's result and queues a fresh one.
    func requestSiblingRender(_ id: UUID) {
        siblingTokenCounter += 1
        siblingTokens[id] = siblingTokenCounter
        if !siblingQueue.contains(id) { siblingQueue.append(id) }
    }

    /// The next request to start, skipping any cancelled since it was queued.
    func nextSiblingRender() -> (id: UUID, token: Int)? {
        while !siblingQueue.isEmpty {
            let id = siblingQueue.removeFirst()
            if let token = siblingTokens[id] { return (id, token) }
        }
        return nil
    }

    /// True (and the render is no longer owed) if `token` is still the latest
    /// request for `id` — the job's result may be committed.
    func completeSiblingRender(_ id: UUID, token: Int) -> Bool {
        guard siblingTokens[id] == token else { return false }
        siblingTokens[id] = nil
        return true
    }

    func cancelSiblingRender(_ id: UUID) {
        siblingTokens[id] = nil
        siblingQueue.removeAll { $0 == id }
    }

    /// Every session still owed a render; clears them all (the caller renders
    /// them synchronously, so an in-flight job's late result is dropped).
    func drainSiblingRenders() -> [UUID] {
        let ids = Array(siblingTokens.keys)
        siblingTokens.removeAll()
        siblingQueue.removeAll()
        return ids
    }

    /// Supersedes all pending work and clears bookkeeping (session switches).
    /// Leaves sibling renders alone — they belong to other sessions.
    func invalidate() {
        lastCommittedGeneration = advanceGeneration()
        cumulativeShift = .zero
        appliedShift = .zero
        hasUncommittedRender = false
    }
}

/// Captures the NSWindow hosting a SwiftUI view, so AppKit-level code
/// (e.g. NSEvent local monitors) can scope its handling to this window.
private struct WindowAccessor: NSViewRepresentable {
    let callback: (NSWindow?) -> Void

    /// Reports the window the moment the view is attached to one. The old
    /// single `DispatchQueue.main.async` lookup raced the attachment: when it
    /// ran first it delivered nil, `hostingWindow` stayed nil for the life of
    /// the editor, and every local event monitor — pinch zoom included — saw
    /// `event.window === nil` and ignored its events.
    private final class Probe: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = Probe()
        view.onWindow = { callback($0) }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct ScrollViewAccessor: NSViewRepresentable {
    let callback: (NSScrollView?) -> Void
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // The view is not yet attached to its scroll view on the first main-queue
        // turn (measured: no window, a two-view superview chain), so a single
        // lookup reported nil and left the editor with no scroll view to anchor
        // zoom against. Retry until it is found.
        for delay in [0.0, 0.05, 0.2, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak view] in
                var current: NSView? = view
                while let v = current {
                    if let scrollView = v as? NSScrollView {
                        callback(scrollView)
                        return
                    }
                    current = v.superview
                }
            }
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Drives an `NSSavePanel` accessory popup that lets the user pick the export
/// format. Bare (non-document) save panels don't provide a built-in format
/// selector, so we supply our own.
private final class SaveFormatPicker: NSObject {
    struct Format {
        let label: String
        let type: UTType
        let ext: String
    }

    private let formats: [Format]
    private weak var panel: NSSavePanel?
    /// Secondary line under the popup, recomputed per format. Used by the PDF
    /// path to say how much of the document each format writes; nil hides it.
    private let caption: ((Format) -> String?)?
    private var captionLabel: NSTextField?

    init(formats: [Format], panel: NSSavePanel, caption: ((Format) -> String?)? = nil) {
        self.formats = formats
        self.panel = panel
        self.caption = caption
    }

    func makeAccessoryView() -> NSView {
        let container = NSView()
        let label = NSTextField(labelWithString: String(localized: "Format:"))
        label.translatesAutoresizingMaskIntoConstraints = false

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.addItems(withTitles: formats.map(\.label))
        popup.target = self
        popup.action = #selector(formatChanged(_:))

        container.addSubview(label)
        container.addSubview(popup)

        let popupCenterY: NSLayoutConstraint
        if caption == nil {
            popupCenterY = popup.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            NSLayoutConstraint.activate([
                container.heightAnchor.constraint(equalToConstant: 44),
                label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            ])
        } else {
            let detail = NSTextField(labelWithString: "")
            detail.translatesAutoresizingMaskIntoConstraints = false
            detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            detail.textColor = .secondaryLabelColor
            container.addSubview(detail)
            captionLabel = detail

            popupCenterY = popup.topAnchor.constraint(equalTo: container.topAnchor, constant: 12)
            NSLayoutConstraint.activate([
                container.heightAnchor.constraint(equalToConstant: 66),
                label.firstBaselineAnchor.constraint(equalTo: popup.firstBaselineAnchor),
                detail.topAnchor.constraint(equalTo: popup.bottomAnchor, constant: 6),
                detail.leadingAnchor.constraint(equalTo: popup.leadingAnchor),
                detail.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
            ])
        }

        NSLayoutConstraint.activate([
            popupCenterY,
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            popup.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            popup.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        updateCaption(for: 0)
        return container
    }

    @objc private func formatChanged(_ sender: NSPopUpButton) {
        guard let panel, formats.indices.contains(sender.indexOfSelectedItem) else { return }
        let format = formats[sender.indexOfSelectedItem]
        // Preserve whatever base name the user has typed, swap the extension.
        let base = (panel.nameFieldStringValue as NSString).deletingPathExtension
        panel.allowedContentTypes = [format.type]
        panel.nameFieldStringValue = base.isEmpty ? base : "\(base).\(format.ext)"
        updateCaption(for: sender.indexOfSelectedItem)
    }

    private func updateCaption(for index: Int) {
        guard let captionLabel, let caption, formats.indices.contains(index) else { return }
        captionLabel.stringValue = caption(formats[index]) ?? ""
    }
}
