import AppKit
import Accelerate
import CoreGraphics

enum TemplateRenderError: LocalizedError {
    case cannotCreateContext
    case cannotLoadCustomImage(path: String)
    case cannotCreateOutputImage

    var errorDescription: String? {
        switch self {
        case .cannotCreateContext:
            return String(localized: "Failed to create graphics context for template rendering")
        case .cannotLoadCustomImage(let path):
            return String(localized: "Failed to load custom wallpaper image at: \(path)")
        case .cannotCreateOutputImage:
            return String(localized: "Failed to create output image from template rendering")
        }
    }
}

class TemplateRenderer {
    /// The drop shadow under the screenshot: a STACK of two layers, as CSS
    ///
    ///     box-shadow: 0 4px 8px rgba(53, 76, 107, 0.15),
    ///                 0 28px 50px rgba(53, 76, 107, 0.18);
    ///
    /// — a small, sharp contact shadow hugging the window and a wide, soft one
    /// below it, in a cool slate rather than black. Values are in points at
    /// 100% Shadow; up to there the slider scales every layer's offset, blur
    /// and opacity together. Blur is the CSS blur radius, which is what
    /// `setShadow`'s `blur` corresponds to (WebKit hands it to CG unchanged).
    ///
    /// The slider goes on to `maxIntensity` (200%) for dark backgrounds, and
    /// past 100% it changes CHARACTER rather than just size: opacity ramps up
    /// steeply, geometry only a little, and the colour slides from slate to
    /// black (all the way by 150%). The colour is the part that matters —
    /// slate is LIGHTER than a dark background, so a slate shadow composited
    /// over one brightens it into a faint blue glow, and no amount of extra
    /// opacity or blur makes that read as a shadow. More blur would only
    /// spread the same alpha thinner.
    ///
    /// It also ADAPTS to the background (`backgroundLightness`): below an L*
    /// of `adaptFromLightness` the colour is pulled toward black and the opacity up,
    /// so at the same slider value the shadow reads about as strong on a dark
    /// wallpaper as the CSS stack does on a light one (tuned on ΔL* just below
    /// the window at 100%: ~7 on light grey; 6–9 on graphite, vermilion,
    /// cobalt, rose, the dark gradients; ~5 on near-black). Light
    /// backgrounds — L* ≥ `adaptFromLightness` — get the CSS untouched.
    ///
    /// Shared by the renderer and the Settings › Template preview
    /// (`TemplatePreviewView`) so the two can't drift.
    enum ShadowStyle {
        struct Layer {
            let offsetY: CGFloat
            let blur: CGFloat
            let opacity: CGFloat
        }
        static let layers: [Layer] = [
            Layer(offsetY: 4, blur: 8, opacity: 0.15),
            Layer(offsetY: 28, blur: 50, opacity: 0.18),
        ]
        static let red: CGFloat = 53 / 255
        static let green: CGFloat = 76 / 255
        static let blue: CGFloat = 107 / 255

        /// Top of the Shadow slider. 0…1 is the CSS stack scaled down; above
        /// 1 is the "go further" range described on `ShadowStyle`.
        static let maxIntensity: Double = 2

        static func clamped(_ intensity: Double) -> CGFloat {
            CGFloat(max(0, min(maxIntensity, intensity)))
        }
        /// Multiplier on each layer's offset and blur.
        static func geometryScale(_ i: CGFloat) -> CGFloat {
            i <= 1 ? i : 1 + 0.25 * (i - 1)
        }
        /// One layer's opacity. Up to 100% it is the CSS opacity, raised by
        /// the background's `boost`, scaled by the slider. Past 100% it runs
        /// on linearly to 4× that (capped at 1) at 200%. Interpolating to a
        /// capped target, rather than multiplying, keeps the upper range
        /// alive on a dark background, where the boost alone already gets
        /// close to opaque — multiplied, 150% and 200% came out identical.
        static func opacity(_ base: CGFloat, intensity i: CGFloat, boost: CGFloat) -> CGFloat {
            let atFull = min(1, base * boost)
            guard i > 1 else { return atFull * i }
            let atMax = min(1, base * boost * 4)
            return atFull + (atMax - atFull) * min(1, i - 1)
        }
        /// Multiplier on the slate colour from the slider alone: 1 up to
        /// 100%, 0 (black) from 150%.
        static func shade(_ i: CGFloat) -> CGFloat {
            1 - min(1, max(0, 2 * (i - 1)))
        }

        /// Backgrounds at least this light (L*/100) get the CSS unchanged.
        static let adaptFromLightness: CGFloat = 0.65
        /// Opacity multiplier on a black background (linear in darkness).
        static let darkBoost: CGFloat = 5

        /// How the shadow adapts to a background of this lightness (L*/100;
        /// nil = unknown, no adaptation): `shade` multiplies the colour,
        /// `boost` the opacity.
        static func adaptation(backgroundLightness l: CGFloat?) -> (shade: CGFloat, boost: CGFloat) {
            guard let l else { return (1, 1) }
            let darkness = max(0, min(1, (adaptFromLightness - l) / adaptFromLightness))
            return (1 - darkness, 1 + (darkBoost - 1) * darkness)
        }
    }

    /// Average perceptual lightness (CIE L*, scaled to 0…1) of a wallpaper —
    /// what the shadow adapts to. L*, not gamma-encoded luma: luma rates
    /// saturated colours far darker than they look (vermilion, cobalt), and
    /// adapting on it made the shadow heavier on those than on grey.
    ///
    /// Taken from the wallpaper's definition, not the rendered canvas, so it
    /// is independent of canvas size — a padding drag never changes it and
    /// never misses the shadow sprite cache — and the Settings preview gets
    /// the identical number. Colours are averaged as linear luminance, then
    /// converted. Translucency counts as light (the exported PNG's shadow
    /// then sits over whatever is behind it, most likely not dark), erring
    /// toward the unadapted CSS look. nil when it can't be determined.
    ///
    /// Gradients average along their axis; a radial one weights its outer
    /// colour by area in reality, which this ignores — it only has to tell a
    /// dark wallpaper from a light one.
    static func backgroundLightness(_ source: WallpaperSource) -> CGFloat? {
        let luminance: CGFloat?
        switch source {
        case .customColor(let c):
            luminance = Self.luminance(c)
        case .builtInGradient(let gradient):
            luminance = gradientLuminance(gradient.gradientDefinition)
        case .customGradient(let definition):
            luminance = gradientLuminance(definition)
        case .customImage(let path):
            luminance = imageLuminance(path: path)
        }
        return luminance.map(lightness(fromLuminance:))
    }

    /// sRGB-encoded component → linear.
    private static func linear(_ c: CGFloat) -> CGFloat {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// Relative luminance Y, with the transparent share counted as white.
    private static func luminance(_ c: CodableColor) -> CGFloat {
        let y = 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
        return y * c.alpha + (1 - c.alpha)
    }

    /// CIE L* / 100 for a relative luminance.
    private static func lightness(fromLuminance y: CGFloat) -> CGFloat {
        let l = y > 0.008856 ? 116 * pow(y, 1.0 / 3) - 16 : 903.3 * y
        return max(0, min(1, l / 100))
    }

    private static func gradientLuminance(_ definition: GradientDefinition) -> CGFloat? {
        let locations = definition.resolvedLocations
        guard !definition.colors.isEmpty, locations.count == definition.colors.count else { return nil }
        let ys = definition.colors.map(luminance)
        // Flat ends beyond the first/last stop, then the mean of each
        // segment between stops (linear in the stored components, which is
        // close enough in Y for this purpose).
        var total = ys[0] * locations[0] + ys[ys.count - 1] * (1 - locations[locations.count - 1])
        for i in 0..<(ys.count - 1) {
            total += (ys[i] + ys[i + 1]) / 2 * (locations[i + 1] - locations[i])
        }
        return total
    }

    private static let imageLuminanceCache = NSCache<NSString, NSNumber>()

    /// Mean luminance of a custom wallpaper, cached per path (~10 ms once).
    /// Measured: a single 1×1 draw is NOT a mean (a half-black/half-white
    /// image came back as Y 0.22, not 0.5), while a 64×64 grid at `.high`
    /// gets it right, so the grid is drawn and its cells averaged here in
    /// linear light. CG still averages *within* a cell in encoded space, so
    /// detail finer than a cell reads a little dark — fine for telling a
    /// dark wallpaper from a light one.
    private static func imageLuminance(path: String) -> CGFloat? {
        if let cached = imageLuminanceCache.object(forKey: path as NSString) {
            return CGFloat(cached.doubleValue)
        }
        let side = 64
        guard let image = decodedCustomImage(path: path),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var total: CGFloat = 0
        for i in 0..<(side * side) {
            let o = i * 4
            let a = CGFloat(data[o + 3]) / 255
            // Premultiplied: un-premultiply to get the colour, then count
            // the transparent share as white, as `luminance(_:)` does.
            let color = a > 0
                ? CodableColor(red: CGFloat(data[o]) / 255 / a, green: CGFloat(data[o + 1]) / 255 / a,
                               blue: CGFloat(data[o + 2]) / 255 / a, alpha: a)
                : CodableColor(red: 1, green: 1, blue: 1, alpha: 0)
            total += luminance(color)
        }
        let value = total / CGFloat(side * side)
        imageLuminanceCache.setObject(NSNumber(value: Double(value)), forKey: path as NSString)
        return value
    }

    /// One layer resolved to device pixels for a render.
    private struct ResolvedShadowLayer {
        let blur: CGFloat
        let offsetY: CGFloat   // CG space: negative = down
        let alpha: CGFloat
        let shade: CGFloat     // multiplier on the slate colour (0 = black)
    }

    /// The shadow stack at this intensity and backing scale, dropping layers
    /// that would draw nothing.
    private static func shadowLayers(
        intensity: CGFloat,
        backingScale: CGFloat,
        backgroundLightness: CGFloat?
    ) -> [ResolvedShadowLayer] {
        let geometry = ShadowStyle.geometryScale(intensity)
        let adapt = ShadowStyle.adaptation(backgroundLightness: backgroundLightness)
        let shade = ShadowStyle.shade(intensity) * adapt.shade
        return ShadowStyle.layers.compactMap { layer in
            let alpha = ShadowStyle.opacity(layer.opacity, intensity: intensity, boost: adapt.boost)
            guard alpha > 0 else { return nil }
            return ResolvedShadowLayer(
                blur: layer.blur * backingScale * geometry,
                offsetY: -layer.offsetY * backingScale * geometry,
                alpha: alpha,
                shade: shade
            )
        }
    }

    // Cache for flattenNativeCorners — keyed by source image identity.
    // The result depends only on the source image pixels, not on corner radius,
    // so we can reuse it across rapid slider changes. Holding a strong reference
    // to the source (rather than a raw pointer string) means the identity check
    // can never alias a new image allocated at a freed image's address.
    private var cachedFlattenedImage: CGImage?
    private var cachedFlattenSource: CGImage?
    private var cachedFlattenScale: CGFloat = 0

    // Cache for the cropped screenshot handed to applyTemplate. The flatten
    // cache above is keyed by image IDENTITY, and `CGImage.cropping(to:)`
    // returns a new object every call — so with any crop applied, every render
    // (each slider tick, each template switch) missed it and re-flattened the
    // whole screenshot. Returning the same cropped instance for the same
    // source + rect lets it hit. Touched only on displayRenderQueue, like the
    // rest of this renderer's caches.
    private var cachedCropSource: CGImage?
    private var cachedCropRect: CGRect = .null
    private var cachedCrop: CGImage?

    func croppedSource(_ image: CGImage, to rect: CGRect) -> CGImage? {
        if image === cachedCropSource, rect == cachedCropRect, let cached = cachedCrop {
            return cached
        }
        guard let cropped = image.cropping(to: rect) else { return nil }
        cachedCropSource = image
        cachedCropRect = rect
        cachedCrop = cropped
        return cropped
    }

    private func cachedFlattenNativeCorners(_ image: CGImage, backingScale: CGFloat) -> CGImage {
        if image === cachedFlattenSource, backingScale == cachedFlattenScale,
           let cached = cachedFlattenedImage {
            return cached
        }
        let result = flattenNativeCorners(image, backingScale: backingScale)
        cachedFlattenedImage = result
        cachedFlattenSource = image
        cachedFlattenScale = backingScale
        return result
    }

    // Cache for the rendered background (gradient or custom image).
    // The background only changes when the wallpaper source or canvas dimensions change —
    // NOT when corner radius or shadow intensity changes. Caching it avoids the expensive
    // full-canvas gradient fill on every slider tick.
    private var cachedBackgroundImage: CGImage?
    private var cachedBackgroundKey: String = ""

    // Cache for the pre-blurred drop-shadow sprite. Keyed by shape size, corner
    // radii, and shadow parameters (or, for the square-cornered branch, the
    // screenshot whose alpha casts it); canvas size and position don't matter,
    // so padding/alignment/aspect drags hit this cache on every frame.
    private var cachedShadowSprite: CGImage?
    private var cachedShadowSpriteKey: String = ""
    private var cachedShadowSpriteMargin: CGFloat = 0
    /// Retained so the identity in an image-shadow key can never alias a new
    /// image allocated at a freed one's address (same reason as the flatten cache).
    private var cachedShadowSource: CGImage?

    /// A drop shadow ready to blit 1:1, its origin at the screenshot's origin
    /// minus `margin` on both axes.
    struct ShadowSprite {
        let sprite: CGImage
        let margin: CGFloat
    }

    /// How much smaller than full resolution the shadow is rendered.
    ///
    /// The CG shadow blur is the single most expensive thing in a template
    /// render — its cost grows with pixel count × blur radius, so rendering at
    /// 1/d is ~d³ cheaper. Measured on a 2880×1800 shape at full intensity
    /// (120px blur): 104 ms at full resolution; 2 ms at d = 4 plus 6 ms to
    /// scale it back up (below), and the result differs from the
    /// full-resolution one by at most 2/255 in alpha anywhere outside the
    /// screenshot (the shadow's own alpha peaks at 128/255). Half and 0.2
    /// intensity: 42 → ~5 ms and 22 → ~5 ms, same error bound. A blur is a
    /// low-pass filter, so it has no detail for the
    /// lower resolution to lose — as long as the blur stays several pixels wide
    /// AT the reduced resolution, hence `blur / 8` (≥ 8px after scaling) and no
    /// reduction at all for a faint, tight shadow.
    ///
    /// ⚠️ The small sprite is scaled back up ONCE, with vImage, into a
    /// full-size cached sprite. Leaving it
    /// small and letting `context.draw` stretch it looks the same but costs
    /// ~35 ms per blit — on EVERY render, padding-drag frames included —
    /// against ~4 ms for a 1:1 blit.
    static func shadowDownscale(forBlur blur: CGFloat) -> CGFloat {
        min(4, max(1, (blur / 8).rounded(.down)))
    }

    /// Renders (or returns cached) a blurred drop shadow as a standalone
    /// sprite. `drawShape` draws the casting shape (opaque) into `rect`, in a
    /// context whose CTM maps full-resolution coordinates onto the reduced
    /// sprite; the shape is placed far outside the sprite with a compensating
    /// shadow offset, so only the shadow lands inside it.
    private func shadowSprite(
        key shapeKey: String,
        shapeSize: CGSize,
        layers: [ResolvedShadowLayer],
        drawShape: (CGContext, CGRect) -> Void
    ) -> ShadowSprite? {
        guard shapeSize.width > 0, shapeSize.height > 0, !layers.isEmpty else { return nil }
        // Room for the widest-reaching layer.
        let margin = layers.map { ceil($0.blur * 2 + abs($0.offsetY)) }.max() ?? 0
        let layerKey = layers.map { "\($0.blur)_\($0.offsetY)_\($0.alpha)_\($0.shade)" }.joined(separator: "|")
        let key = "\(shapeKey)_\(shapeSize.width)x\(shapeSize.height)_\(layerKey)"
        if key == cachedShadowSpriteKey, let cached = cachedShadowSprite {
            return ShadowSprite(sprite: cached, margin: cachedShadowSpriteMargin)
        }

        let fullW = shapeSize.width + margin * 2
        let fullH = shapeSize.height + margin * 2
        // All layers share one sprite (one cache entry, one blit per frame),
        // so the TIGHTEST blur sets the resolution — it is the one with
        // detail to lose.
        let d = Self.shadowDownscale(forBlur: layers.map(\.blur).min() ?? 0)
        let spriteW = Int(ceil(fullW / d))
        let spriteH = Int(ceil(fullH / d))
        guard let ctx = CGContext(
            data: nil,
            width: spriteW,
            height: spriteH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Geometry stays in full-resolution units through the CTM. Shadow
        // offset and blur do NOT follow the CTM — CG takes them in device
        // pixels — so they are divided by d by hand.
        ctx.scaleBy(x: 1 / d, y: 1 / d)
        // One off-view draw of the shape per layer, each casting its own
        // shadow into the sprite. Same-coloured layers composited source-over
        // are order-independent, so this stacks exactly as CSS does.
        let maxBlur = layers.map(\.blur).max() ?? 0
        let outOfView = fullW + maxBlur * 4
        let shapeRect = CGRect(x: margin - outOfView, y: margin,
                               width: shapeSize.width, height: shapeSize.height)
        for layer in layers {
            ctx.setShadow(
                offset: CGSize(width: outOfView / d, height: layer.offsetY / d),
                blur: layer.blur / d,
                color: CGColor(srgbRed: ShadowStyle.red * layer.shade,
                               green: ShadowStyle.green * layer.shade,
                               blue: ShadowStyle.blue * layer.shade, alpha: layer.alpha)
            )
            drawShape(ctx, shapeRect)
        }

        guard let sprite = d > 1
                ? Self.upscaled(ctx, width: spriteW, height: spriteH, by: Int(d))
                : ctx.makeImage()
        else { return nil }
        cachedShadowSprite = sprite
        cachedShadowSpriteKey = key
        cachedShadowSpriteMargin = margin
        return ShadowSprite(sprite: sprite, margin: margin)
    }

    /// Scales a bitmap context's contents up by an integer factor with vImage
    /// (see `shadowDownscale` for why not `context.draw`). The result is
    /// `width·factor × height·factor`: the reduced grid is anchored at the
    /// bottom-left, so it overshoots the full extent by up to factor−1 px on
    /// the top/right, where the shadow has long faded to nothing — and the
    /// blit is anchored bottom-left too, so nothing shifts.
    private static func upscaled(_ ctx: CGContext, width: Int, height: Int, by factor: Int) -> CGImage? {
        guard let srcData = ctx.data else { return nil }
        let outW = width * factor
        let outH = height * factor
        guard let out = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let dstData = out.data else { return nil }
        var src = vImage_Buffer(data: srcData, height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: ctx.bytesPerRow)
        var dst = vImage_Buffer(data: dstData, height: vImagePixelCount(outH),
                                width: vImagePixelCount(outW), rowBytes: out.bytesPerRow)
        // Channel-order agnostic (each channel is resampled the same way), so
        // RGBA in the "ARGB" call is fine.
        guard vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        else { return nil }
        return out.makeImage()
    }

    /// Blits a shadow sprite 1:1 under a screenshot placed at `screenshotRect`.
    private func drawShadow(_ shadow: ShadowSprite, under screenshotRect: CGRect, in context: CGContext) {
        context.draw(shadow.sprite, in: CGRect(
            x: screenshotRect.minX - shadow.margin,
            y: screenshotRect.minY - shadow.margin,
            width: CGFloat(shadow.sprite.width),
            height: CGFloat(shadow.sprite.height)
        ))
    }

    // MARK: Missing wallpaper

    private let failureLock = NSLock()
    private var _missingWallpaperPath: String?

    /// Path of a custom wallpaper the LAST `applyTemplate` could not load (nil
    /// when it loaded, or the wallpaper isn't an image). Written on the render
    /// queue, read on main after the render lands, hence the lock.
    ///
    /// A missing file used to throw out of `applyTemplate`; the display
    /// pipeline's `try?` then showed the bare image while the editor's state
    /// (wallpaper, padding, annotation shift) claimed the template was applied.
    /// Now the canvas keeps its geometry and gets `fallbackBackground`, and the
    /// editor reads this to tell the user.
    var missingWallpaperPath: String? {
        failureLock.lock(); defer { failureLock.unlock() }
        return _missingWallpaperPath
    }

    private func setMissingWallpaperPath(_ path: String?) {
        failureLock.lock(); defer { failureLock.unlock() }
        _missingWallpaperPath = path
    }

    /// Neutral stand-in for a wallpaper image that cannot be loaded.
    private static let fallbackBackground = CGColor(gray: 0.82, alpha: 1)

    func applyTemplate(
        _ template: ScreenshotTemplate,
        to screenshot: CGImage,
        backingScale: CGFloat = 2.0,
        targetAspectRatio: Double? = nil,
        shadowIntensity: Double = 1.0,
        alignment: CanvasAlignment = .middleCenter
    ) throws -> CGImage {
        let screenshotWidth = screenshot.width
        let screenshotHeight = screenshot.height

        // Captured images are at native backing scale,
        // so scale the logical-point values to match.
        let padding = Int(CGFloat(template.padding) * backingScale)

        // Per-side padding: an edge-aligned side sits flush (no padding) and
        // the canvas shrinks by that side's padding, so the remaining sides
        // keep an even gap. Center keeps padding on both sides.
        // (Must stay in sync with EditorView.screenshotOriginInTemplatedCanvas.)
        let padLeft   = alignment.horizontalFraction == 0 ? 0 : padding
        let padRight  = alignment.horizontalFraction == 1 ? 0 : padding
        let padTop    = alignment.verticalFraction   == 0 ? 0 : padding
        let padBottom = alignment.verticalFraction   == 1 ? 0 : padding

        let baseCanvasWidth = screenshotWidth + padLeft + padRight
        let baseCanvasHeight = screenshotHeight + padTop + padBottom
        let (canvasWidth, canvasHeight) = canvasSize(
            baseWidth: baseCanvasWidth,
            baseHeight: baseCanvasHeight,
            targetAspectRatio: targetAspectRatio
        )

        setMissingWallpaperPath(nil)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw TemplateRenderError.cannotCreateContext
        }

        let canvasRect = CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight)

        // 1. Draw background — use cached version when available.
        //    The background key covers wallpaper source + canvas dimensions.
        //    Corner radius and shadow changes reuse the cached background.
        let bgKey: String
        switch template.wallpaperSource {
        case .builtInGradient(let gradient):
            bgKey = "grad_\(gradient.id)_\(canvasWidth)x\(canvasHeight)"
        case .customImage(let path):
            bgKey = "img_\(path)_\(canvasWidth)x\(canvasHeight)"
        case .customColor(let color):
            bgKey = "color_\(color.red)_\(color.green)_\(color.blue)_\(canvasWidth)x\(canvasHeight)"
        case .customGradient(let definition):
            bgKey = "cgrad_\(definition.cacheKey)_\(canvasWidth)x\(canvasHeight)"
        }

        if bgKey == cachedBackgroundKey, let cachedBG = cachedBackgroundImage {
            // Fast path: draw the cached background image (single blit, no gradient math)
            context.draw(cachedBG, in: canvasRect)
        } else {
            // Slow path: render the background and cache it
            switch template.wallpaperSource {
            case .builtInGradient(let gradient):
                drawGradient(gradient.gradientDefinition, in: context,
                             rect: canvasRect, backingScale: backingScale)
            case .customImage(let path):
                do {
                    try drawCustomImage(path: path, in: context, rect: canvasRect)
                } catch {
                    // Keep the template's geometry (padding, corners, shadow)
                    // so annotations stay aligned; flag it for the editor.
                    setMissingWallpaperPath(path)
                    context.setFillColor(Self.fallbackBackground)
                    context.fill(canvasRect)
                }
            case .customColor(let color):
                context.setFillColor(color.cgColor)
                context.fill(canvasRect)
            case .customGradient(let definition):
                drawGradient(definition, in: context,
                             rect: canvasRect, backingScale: backingScale)
            }
            // Never cache the stand-in: the file may come back, and a cache hit
            // would also skip the flag above on the next render.
            if missingWallpaperPath == nil {
                cachedBackgroundImage = context.makeImage()
                cachedBackgroundKey = bgKey
            } else {
                cachedBackgroundImage = nil
                cachedBackgroundKey = ""
            }
        }

        // 2. Screenshot placement rect — the free space is distributed by the
        //    alignment fraction: an edge alignment sits flush on that side
        //    (its padding was already removed from the canvas above, so the
        //    other sides stay even), and any extra space a forced aspect
        //    ratio added goes to the opposite side.
        let totalSpaceX = CGFloat(canvasWidth) - CGFloat(screenshotWidth)
        let totalSpaceY = CGFloat(canvasHeight) - CGFloat(screenshotHeight)
        let screenshotRect = CGRect(
            x: totalSpaceX * alignment.horizontalFraction,
            y: totalSpaceY * (1 - alignment.verticalFraction), // CG y=0 is bottom
            width: CGFloat(screenshotWidth),
            height: CGFloat(screenshotHeight)
        )

        // Corner radius scaled to match the screenshot's pixel density
        let cornerRadius = CGFloat(template.cornerRadius) * backingScale

        // Corners that sit flush against a canvas edge get zero radius.
        let isFlushLeft   = alignment.horizontalFraction == 0
        let isFlushRight  = alignment.horizontalFraction == 1
        let isFlushTop    = alignment.verticalFraction == 0
        let isFlushBottom = alignment.verticalFraction == 1
        let rTL = (isFlushLeft || isFlushTop)    ? 0 : cornerRadius
        let rTR = (isFlushRight || isFlushTop)   ? 0 : cornerRadius
        let rBL = (isFlushLeft || isFlushBottom)  ? 0 : cornerRadius
        let rBR = (isFlushRight || isFlushBottom) ? 0 : cornerRadius
        let anyRounded = rTL > 0 || rTR > 0 || rBL > 0 || rBR > 0

        // 3 & 4. Shadow + clipped screenshot.
        //
        // Problem with the naive approach (fill black squircle → draw screenshot on top):
        // the squircle clip's anti-aliased edge pixels partially expose the solid black fill,
        // producing a thin dark pixelated border at the corners.
        //
        // Fix: build an intermediate canvas-sized image that contains the screenshot already
        // clipped to the squircle (transparent outside it, anti-aliased at the edge).
        // Drawing that intermediate image with setShadow active casts the shadow from the
        // squircle's alpha edge — no black fill underneath, no border artifact.
        let clampedShadowIntensity = ShadowStyle.clamped(shadowIntensity)
        let wallpaperLightness = clampedShadowIntensity > 0 ? Self.backgroundLightness(template.wallpaperSource) : nil

        if anyRounded {
            // Pre-process: eliminate native macOS rounded-corner transparency.
            let opaqueScreenshot = cachedFlattenNativeCorners(screenshot, backingScale: backingScale)

            let clipPath = squirclePath(in: screenshotRect, topLeft: rTL, topRight: rTR, bottomLeft: rBL, bottomRight: rBR)

            // Shadow first, as a pre-blurred sprite blitted at the screenshot's
            // position. The blurred shape depends only on the screenshot size,
            // corner radii, and shadow parameters — NOT on canvas size or
            // position — so dragging the padding/alignment sliders reuses the
            // cached sprite instead of re-running the (very expensive) CG
            // shadow blur over the whole canvas on every frame.
            if clampedShadowIntensity > 0,
               let shadow = shadowSprite(
                   key: "squircle_\(rTL)_\(rTR)_\(rBL)_\(rBR)",
                   shapeSize: screenshotRect.size,
                   layers: Self.shadowLayers(intensity: clampedShadowIntensity, backingScale: backingScale,
                                             backgroundLightness: wallpaperLightness),
                   drawShape: { ctx, rect in
                       ctx.addPath(self.squirclePath(in: rect, topLeft: rTL, topRight: rTR,
                                                     bottomLeft: rBL, bottomRight: rBR))
                       ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                       ctx.fillPath()
                   }
               ) {
                cachedShadowSource = nil   // the cached key no longer names an image
                drawShadow(shadow, under: screenshotRect, in: context)
            }

            // Then the screenshot clipped to the squircle. The clip's
            // anti-aliased edge composites against background + blurred shadow
            // — the same layering the previous draw-with-setShadow pass
            // produced — never against an opaque fill, so no dark fringe.
            context.saveGState()
            context.addPath(clipPath)
            context.clip()
            context.draw(opaqueScreenshot, in: screenshotRect)
            context.restoreGState()
        } else {
            // No corner radius — the shadow is cast by the screenshot's own
            // alpha (its native rounded window corners included), as a cached
            // sprite like the rounded branch. This used to be a `setShadow`
            // draw over the full canvas on EVERY render — uncached, at full
            // resolution, the most expensive line in the renderer. CG paints
            // a shadowed draw as shadow-then-image, so sprite-then-image is
            // the same layering.
            if clampedShadowIntensity > 0,
               let shadow = shadowSprite(
                   key: "alpha_\(UInt(bitPattern: ObjectIdentifier(screenshot)))",
                   shapeSize: screenshotRect.size,
                   layers: Self.shadowLayers(intensity: clampedShadowIntensity, backingScale: backingScale,
                                             backgroundLightness: wallpaperLightness),
                   drawShape: { ctx, rect in ctx.draw(screenshot, in: rect) }
               ) {
                cachedShadowSource = screenshot
                drawShadow(shadow, under: screenshotRect, in: context)
            }
            context.draw(screenshot, in: screenshotRect)
        }

        // 5. Extract final image
        drawWatermark(template.watermarkSettings, in: context, canvasSize: canvasRect.size, backingScale: backingScale)

        // 6. Extract final image
        guard let outputImage = context.makeImage() else {
            throw TemplateRenderError.cannotCreateOutputImage
        }
        return outputImage
    }

    private func canvasSize(baseWidth: Int, baseHeight: Int, targetAspectRatio: Double?) -> (Int, Int) {
        guard let ratio = targetAspectRatio, ratio > 0 else {
            return (baseWidth, baseHeight)
        }

        let w = CGFloat(baseWidth)
        let h = CGFloat(baseHeight)
        let current = w / h

        if current < CGFloat(ratio) {
            // Too tall for target ratio -> widen canvas
            return (Int(ceil(h * CGFloat(ratio))), baseHeight)
        } else if current > CGFloat(ratio) {
            // Too wide for target ratio -> increase height
            return (baseWidth, Int(ceil(w / CGFloat(ratio))))
        }
        return (baseWidth, baseHeight)
    }

    // MARK: - Private

    /// Builds a squircle (continuous-corner / superellipse) path with per-corner radii.
    ///
    /// Uses Apple's smooth-corner Bézier approximation. Corner names are in screen space
    /// (y=0 at top); CG coordinates are handled internally.
    /// Pass 0 for a corner to make it a sharp right angle (flush edge).
    private func squirclePath(
        in rect: CGRect,
        topLeft rTL: CGFloat,
        topRight rTR: CGFloat,
        bottomLeft rBL: CGFloat,
        bottomRight rBR: CGFloat
    ) -> CGPath {
        let maxR = min(rect.width, rect.height) / 2
        let rTL = min(rTL, maxR), rTR = min(rTR, maxR)
        let rBL = min(rBL, maxR), rBR = min(rBR, maxR)

        let c: CGFloat = 0.4477  // continuous-corner Bézier handle ratio

        let minX = rect.minX, minY = rect.minY
        let maxX = rect.maxX, maxY = rect.maxY

        let path = CGMutablePath()

        // The path traverses clockwise starting from the bottom edge (minY in CG = screen bottom).
        // CG y=0 is at screen bottom, so maxY = screen top.

        // Start: bottom edge near bottom-left
        path.move(to: CGPoint(x: minX + rBL, y: minY))

        // Bottom edge → bottom-right corner (screen)
        path.addLine(to: CGPoint(x: maxX - rBR, y: minY))
        if rBR > 0 {
            path.addCurve(
                to: CGPoint(x: maxX, y: minY + rBR),
                control1: CGPoint(x: maxX - rBR * c, y: minY),
                control2: CGPoint(x: maxX, y: minY + rBR * c)
            )
        }

        // Right edge → top-right corner (screen)
        path.addLine(to: CGPoint(x: maxX, y: maxY - rTR))
        if rTR > 0 {
            path.addCurve(
                to: CGPoint(x: maxX - rTR, y: maxY),
                control1: CGPoint(x: maxX, y: maxY - rTR * c),
                control2: CGPoint(x: maxX - rTR * c, y: maxY)
            )
        }

        // Top edge → top-left corner (screen)
        path.addLine(to: CGPoint(x: minX + rTL, y: maxY))
        if rTL > 0 {
            path.addCurve(
                to: CGPoint(x: minX, y: maxY - rTL),
                control1: CGPoint(x: minX + rTL * c, y: maxY),
                control2: CGPoint(x: minX, y: maxY - rTL * c)
            )
        }

        // Left edge → bottom-left corner (screen)
        path.addLine(to: CGPoint(x: minX, y: minY + rBL))
        if rBL > 0 {
            path.addCurve(
                to: CGPoint(x: minX + rBL, y: minY),
                control1: CGPoint(x: minX, y: minY + rBL * c),
                control2: CGPoint(x: minX + rBL * c, y: minY)
            )
        }

        path.closeSubpath()
        return path
    }

    /// Convenience: uniform radius on all four corners.
    private func squirclePath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
        squirclePath(in: rect, topLeft: r, topRight: r, bottomLeft: r, bottomRight: r)
    }

    /// Makes the screenshot fully opaque by sampling edge colors near each corner
    /// and filling the native macOS rounded-corner transparent area with those colors.
    /// The screenshot is then composited on top, so the semi-transparent corner pixels
    /// blend against a matching color instead of showing black/transparent artifacts.
    private func flattenNativeCorners(_ image: CGImage, backingScale: CGFloat) -> CGImage {
        let width = image.width
        let height = image.height
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()

        // 1. Sample four edge pixels through a 1×1 premultiplied context.
        //    This used to draw the WHOLE screenshot into a full-size context
        //    just to read four pixels — a second full-image allocation + draw
        //    on every cache miss. A 1:1 draw of a 1×1 crop goes through the
        //    same colour conversion with no resampling, so the bytes read are
        //    the ones the full draw produced at that pixel. (Same space and
        //    bitmapInfo as before, so an image the old context rejected —
        //    returning it unflattened — is rejected here too.)
        guard let sampleCtx = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let data = sampleCtx.data else {
            return image
        }
        sampleCtx.setBlendMode(.copy)

        let imageRect = CGRect(x: 0, y: 0, width: width, height: height)

        let nativeRadius = Int(ceil(20.0 * backingScale))
        let edgeInset = nativeRadius + 2

        // x, y: top-left origin (buffer row 0 = image top) — the same space
        // CGImage.cropping(to:) uses.
        func sampleColor(x: Int, y: Int) -> (CGFloat, CGFloat, CGFloat) {
            let cx = max(0, min(x, width - 1))
            let cy = max(0, min(y, height - 1))
            guard let pixel = image.cropping(to: CGRect(x: cx, y: cy, width: 1, height: 1)) else {
                return (0, 0, 0)
            }
            sampleCtx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
            sampleCtx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let ptr = data.assumingMemoryBound(to: UInt8.self)
            let a = CGFloat(ptr[3]) / 255.0
            guard a > 0 else { return (0, 0, 0) }
            return (CGFloat(ptr[0]) / 255.0 / a,
                    CGFloat(ptr[1]) / 255.0 / a,
                    CGFloat(ptr[2]) / 255.0 / a)
        }

        // Sample 1px from each edge, past the transparent corner arc.
        let topLeft     = sampleColor(x: 1, y: edgeInset)
        let topRight    = sampleColor(x: width - 2, y: edgeInset)
        let bottomLeft  = sampleColor(x: 1, y: height - 1 - edgeInset)
        let bottomRight = sampleColor(x: width - 2, y: height - 1 - edgeInset)

        // 2. Create an OPAQUE context (noneSkipLast = no alpha channel).
        //    Drawing the semi-transparent image into this context automatically
        //    composites against the background fills — no per-pixel loop needed.
        guard let opaqueCtx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return image
        }

        // Fill full-width edge strips so the entire perimeter has the
        // correct color behind any native-corner transparency.
        let nr = CGFloat(nativeRadius)
        let w = CGFloat(width)
        let h = CGFloat(height)
        let halfW = w / 2

        // Top strip — left half uses topLeft color, right half uses topRight
        // (CG coordinates: high y = screen top)
        opaqueCtx.setFillColor(red: topLeft.0, green: topLeft.1, blue: topLeft.2, alpha: 1.0)
        opaqueCtx.fill(CGRect(x: 0, y: h - nr, width: halfW, height: nr))
        opaqueCtx.setFillColor(red: topRight.0, green: topRight.1, blue: topRight.2, alpha: 1.0)
        opaqueCtx.fill(CGRect(x: halfW, y: h - nr, width: halfW, height: nr))

        // Bottom strip
        opaqueCtx.setFillColor(red: bottomLeft.0, green: bottomLeft.1, blue: bottomLeft.2, alpha: 1.0)
        opaqueCtx.fill(CGRect(x: 0, y: 0, width: halfW, height: nr))
        opaqueCtx.setFillColor(red: bottomRight.0, green: bottomRight.1, blue: bottomRight.2, alpha: 1.0)
        opaqueCtx.fill(CGRect(x: halfW, y: 0, width: halfW, height: nr))

        // Left strip (between top and bottom strips)
        opaqueCtx.setFillColor(red: topLeft.0, green: topLeft.1, blue: topLeft.2, alpha: 1.0)
        opaqueCtx.fill(CGRect(x: 0, y: nr, width: nr, height: h - nr * 2))

        // Right strip
        opaqueCtx.setFillColor(red: topRight.0, green: topRight.1, blue: topRight.2, alpha: 1.0)
        opaqueCtx.fill(CGRect(x: w - nr, y: nr, width: nr, height: h - nr * 2))

        // Draw the screenshot — CG composites semi-transparent corner pixels
        // against our fills, producing a fully opaque result with no pixel loop.
        opaqueCtx.draw(image, in: imageRect)

        return opaqueCtx.makeImage() ?? image
    }

    // Cache for a small gradient tile. The gradient endpoints scale affinely
    // with the rect (see gradientPoints), so a gradient rendered once into a
    // square tile and stretch-blitted reproduces the full-size render exactly.
    // Padding drags change the canvas size every frame — missing the full-size
    // background cache above — and this keeps them from re-shading millions of
    // pixels each time.
    private var cachedGradientTile: CGImage?
    private var cachedGradientTileKey: String = ""

    private func drawGradient(
        _ definition: GradientDefinition,
        in context: CGContext,
        rect: CGRect,
        backingScale: CGFloat
    ) {
        let cgColors = definition.colors.map { $0.cgColor }

        // Single-color definition → solid fill (CGGradient requires ≥2 colors)
        if cgColors.count == 1, let color = cgColors.first {
            context.setFillColor(color)
            context.fill(rect)
            drawGrain(definition, in: context, rect: rect, backingScale: backingScale)
            return
        }

        let key = definition.cacheKey
        if key != cachedGradientTileKey || cachedGradientTile == nil {
            cachedGradientTile = renderGradientTile(definition, colors: cgColors)
            cachedGradientTileKey = key
        }

        if let tile = cachedGradientTile {
            context.saveGState()
            context.interpolationQuality = .high
            context.draw(tile, in: rect)
            context.restoreGState()
            drawGrain(definition, in: context, rect: rect, backingScale: backingScale)
            return
        }

        // Fallback: direct render if the tile couldn't be created.
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: cgColors as CFArray,
            locations: definition.resolvedLocations
        ) else { return }

        draw(gradient, kind: definition.kind, angle: definition.angle, in: context, rect: rect)
        drawGrain(definition, in: context, rect: rect, backingScale: backingScale)
    }

    /// Blends the gradient's grain over the canvas.
    ///
    /// ⚠️ Deliberately **after** the tile blit, not baked into the tile: the
    /// 1024px tile is stretched to the canvas, which would stretch each grain
    /// texel into a large rectangle (and a non-square one on a non-square
    /// canvas). Grain is the one part of a gradient that must be rendered at
    /// canvas resolution. It still lands inside the full-canvas background
    /// cache above — `GradientDefinition.cacheKey` covers `noise` — so a
    /// padding drag is unaffected.
    private func drawGrain(
        _ definition: GradientDefinition,
        in context: CGContext,
        rect: CGRect,
        backingScale: CGFloat
    ) {
        guard definition.noise > 0 else { return }

        var mask: CGImage?
        if !definition.isOpaque {
            // No mask, no grain — speckle left behind in a clear area is worse
            // than a missing texture.
            guard let alphaMask = gradientAlphaMask(definition) else { return }
            mask = alphaMask
        }

        GrainTexture.draw(
            amount: definition.noise,
            backingScale: backingScale,
            mask: mask,
            in: context,
            rect: rect
        )
    }

    // Cache for the grain's alpha mask — the gradient's own alpha as a
    // greyscale tile, stretched over the canvas by `clip(to:mask:)` exactly as
    // the colour tile is. Only built for a gradient that is not fully opaque.
    private var cachedGradientAlphaMask: CGImage?
    private var cachedGradientAlphaMaskKey: String = ""

    private func gradientAlphaMask(_ definition: GradientDefinition) -> CGImage? {
        let key = definition.cacheKey
        if key != cachedGradientAlphaMaskKey || cachedGradientAlphaMask == nil {
            cachedGradientAlphaMask = renderGradientAlphaMask(definition)
            cachedGradientAlphaMaskKey = key
        }
        return cachedGradientAlphaMask
    }

    private func renderGradientAlphaMask(_ definition: GradientDefinition) -> CGImage? {
        let tileSize = 1024
        let gray = CGColorSpaceCreateDeviceGray()
        // Each stop's alpha as a grey level. `clip(to:mask:)` wants DeviceGray
        // with no alpha channel of its own, so the alpha ramp is carried as
        // luminance — and goes through the same `draw` as the colours, so the
        // mask cannot describe a different shape than the gradient it masks.
        let maskColors = definition.colors.map { CGColor(gray: $0.alpha, alpha: 1) }
        guard let gradient = CGGradient(
            colorsSpace: gray,
            colors: maskColors as CFArray,
            locations: definition.resolvedLocations
        ), let ctx = CGContext(
            data: nil,
            width: tileSize,
            height: tileSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: gray,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        let tileRect = CGRect(x: 0, y: 0, width: tileSize, height: tileSize)
        draw(gradient, kind: definition.kind, angle: definition.angle, in: ctx, rect: tileRect)
        return ctx.makeImage()
    }

    /// Paints a prepared `CGGradient` across `rect`, linear along `angle` or
    /// radial from its centre. The radial end radius is half the **width**, so
    /// that a square tile stretched to the canvas becomes an ellipse touching
    /// all four edges — the same look CSS `radial-gradient` gives, and the
    /// reason the 1024px tile cache is still exact for radial gradients.
    private func draw(
        _ gradient: CGGradient,
        kind: GradientKind,
        angle: Double,
        in context: CGContext,
        rect: CGRect
    ) {
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch kind {
        case .linear:
            let (start, end) = gradientPoints(for: angle, in: rect)
            context.drawLinearGradient(gradient, start: start, end: end, options: options)
        case .radial:
            let center = CGPoint(x: rect.midX, y: rect.midY)
            context.drawRadialGradient(
                gradient,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: rect.width / 2,
                options: options
            )
        }
    }

    private func renderGradientTile(_ definition: GradientDefinition, colors: [CGColor]) -> CGImage? {
        let tileSize = 1024
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors as CFArray,
            locations: definition.resolvedLocations
        ), let ctx = CGContext(
            data: nil,
            width: tileSize,
            height: tileSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let tileRect = CGRect(x: 0, y: 0, width: tileSize, height: tileSize)
        draw(gradient, kind: definition.kind, angle: definition.angle, in: ctx, rect: tileRect)
        return ctx.makeImage()
    }

    // Cache for the decoded custom wallpaper bitmap, keyed by path. The
    // background cache above misses whenever the canvas size changes (every
    // padding-slider tick) — without this, each of those misses re-read and
    // re-decoded the wallpaper file from disk.
    //
    // SHARED by every renderer (each open image owns one): a per-renderer
    // cache made applying a template to N open images decode the same
    // wallpaper file N times, and flipping between two templates with image
    // backgrounds re-decoded on every switch. CGImage is immutable and NSCache
    // is thread-safe, so sharing across renderers and threads is safe.
    private static let customImageCache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 4
        return cache
    }()

    /// The decoded wallpaper image, shared by the background draw and
    /// `imageLuminance` (so the average costs no second decode).
    private static func decodedCustomImage(path: String) -> CGImage? {
        if let cached = customImageCache.object(forKey: path as NSString) {
            return cached
        }
        guard let nsImage = NSImage(contentsOfFile: path),
              let decoded = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        customImageCache.setObject(decoded, forKey: path as NSString)
        return decoded
    }

    private func drawCustomImage(
        path: String,
        in context: CGContext,
        rect: CGRect
    ) throws {
        guard let cgImage = Self.decodedCustomImage(path: path) else {
            throw TemplateRenderError.cannotLoadCustomImage(path: path)
        }

        // Aspect-fill: scale the image so it covers the entire rect,
        // then center-crop to the rect.
        let imageWidth = CGFloat(cgImage.width)
        let imageHeight = CGFloat(cgImage.height)
        let imageAspect = imageWidth / imageHeight
        let rectAspect = rect.width / rect.height

        let drawRect: CGRect
        if imageAspect > rectAspect {
            // Image is wider — match height, crop sides
            let scaledWidth = rect.height * imageAspect
            let xOffset = (rect.width - scaledWidth) / 2
            drawRect = CGRect(x: rect.origin.x + xOffset, y: rect.origin.y, width: scaledWidth, height: rect.height)
        } else {
            // Image is taller — match width, crop top/bottom
            let scaledHeight = rect.width / imageAspect
            let yOffset = (rect.height - scaledHeight) / 2
            drawRect = CGRect(x: rect.origin.x, y: rect.origin.y + yOffset, width: rect.width, height: scaledHeight)
        }

        context.saveGState()
        context.clip(to: rect)
        context.draw(cgImage, in: drawRect)
        context.restoreGState()
    }

    private func gradientPoints(
        for angleDegrees: Double,
        in rect: CGRect
    ) -> (CGPoint, CGPoint) {
        let angleRadians = angleDegrees * .pi / 180.0
        let centerX = rect.midX
        let centerY = rect.midY
        let halfWidth = rect.width / 2
        let halfHeight = rect.height / 2

        let dx = cos(angleRadians) * halfWidth
        let dy = sin(angleRadians) * halfHeight

        let start = CGPoint(x: centerX - dx, y: centerY - dy)
        let end   = CGPoint(x: centerX + dx, y: centerY + dy)
        return (start, end)
    }

    private func drawWatermark(
        _ watermark: WatermarkSettings,
        in context: CGContext,
        canvasSize: CGSize,
        backingScale: CGFloat
    ) {
        guard watermark.isEnabled,
              let path = watermark.imagePath,
              let aspect = WatermarkImageCache.aspect(atPath: path)
        else { return }

        // Watermark dimensions are image-pixel units, consistent with the editor
        // preview (EditorCanvasView `* scale`) and AnnotationRenderer export, so
        // a given widthPx renders at the same relative size in every path.
        let marginH = CGFloat(watermark.edgeOffset)
        let marginV = CGFloat(watermark.bottomOffset)
        let targetW = max(1, CGFloat(watermark.widthPx))
        let targetH = max(1, targetW / aspect)

        // Cached raster — the CGImage is immutable, so it's safe to reuse across
        // renders and threads (capture-time compositing runs off-main).
        guard let wmCG = WatermarkImageCache.rasterized(
            atPath: path, size: CGSize(width: targetW, height: targetH)
        ) else { return }

        let x: CGFloat
        let y: CGFloat
        switch watermark.position {
        case .topLeft:
            x = marginH
            y = canvasSize.height - targetH - marginV
        case .topRight:
            x = canvasSize.width - targetW - marginH
            y = canvasSize.height - targetH - marginV
        case .bottomLeft:
            x = marginH
            y = marginV
        case .bottomRight:
            x = canvasSize.width - targetW - marginH
            y = marginV
        }

        context.saveGState()
        context.setAlpha(CGFloat(watermark.opacity))
        context.draw(wmCG, in: CGRect(x: x, y: y, width: targetW, height: targetH))
        context.restoreGState()
    }
}
