import CoreImage
import Foundation

/// Where the processed frame comes from in the (oriented) source, and how big it ends up.
public struct FrameGeometry: Equatable, Sendable {
    public var sourceSize: CGSize
    public var cropRect: CGRect
    public var outputSize: CGSize
    /// Output pixels per source pixel. At or below 1 the zoom is lossless.
    public var scale: CGFloat
    /// The highest digital zoom that still maps at least one source pixel to every output pixel.
    public var losslessZoomLimit: CGFloat
    /// Distance (source pixels) the crop can move from center in each direction.
    public var panTravel: CGSize

    public var isLossless: Bool { scale <= 1.001 }

    public static let zero = FrameGeometry(sourceSize: .zero, cropRect: .zero, outputSize: .zero, scale: 1,
                                           losslessZoomLimit: 1, panTravel: .zero)
}

/// Preview-only analysis overlays, never baked into snapshots or recordings.
public struct OverlayOptions: Equatable, Sendable {
    public var zebra = false
    public var zebraThreshold: Double = 0.95
    public var focusPeaking = false
    public var peakingSensitivity: Double = 0.5

    public init() {}
    public var isActive: Bool { zebra || focusPeaking }
}

/// The Core Image pipeline: orientation → framing (crop, digital zoom, pan, output size) → light → color → detail → style.
public final class FrameProcessor: @unchecked Sendable {
    private let lock = NSLock()
    private var storedSettings = ImageSettings()
    private var storedBypass = false

    public init() {}

    public var settings: ImageSettings {
        get { lock.withLock { storedSettings } }
        set { lock.withLock { storedSettings = newValue } }
    }

    /// Skips tone and color adjustments (framing still applies), for before/after comparisons.
    public var bypassAdjustments: Bool {
        get { lock.withLock { storedBypass } }
        set { lock.withLock { storedBypass = newValue } }
    }

    public func process(_ input: CIImage) -> (image: CIImage, geometry: FrameGeometry) {
        let (settings, bypass) = lock.withLock { (storedSettings, storedBypass) }
        let oriented = Self.orient(input, settings)
        let geometry = Self.geometry(source: oriented.extent.size, settings: settings)
        var image = Self.frame(oriented, geometry)
        if !bypass { image = Self.adjust(image, settings, geometry) }
        return (image, geometry)
    }

    // MARK: Orientation

    public static func orient(_ input: CIImage, _ s: ImageSettings) -> CIImage {
        var image = input
        if s.mirror { image = image.oriented(.upMirrored) }
        if s.flip { image = image.oriented(.downMirrored) }
        switch ((s.rotation % 360) + 360) % 360 {
        case 90: image = image.oriented(.right)
        case 180: image = image.oriented(.down)
        case 270: image = image.oriented(.left)
        default: break
        }
        let origin = image.extent.origin
        if origin != .zero { image = image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y)) }
        return image
    }

    // MARK: Framing

    public static func geometry(source: CGSize, settings s: ImageSettings) -> FrameGeometry {
        let width = source.width, height = source.height
        guard width > 0, height > 0 else { return .zero }

        // Largest rectangle with the requested aspect ratio inside the source.
        let aspect = s.aspect.ratio ?? width / height
        var baseWidth = width, baseHeight = width / aspect
        if baseHeight > height {
            baseHeight = height
            baseWidth = height * aspect
        }

        let zoom = CGFloat(min(max(s.zoom, 1), 10))
        let cropWidth = baseWidth / zoom, cropHeight = baseHeight / zoom
        let travel = CGSize(width: max(0, (width - cropWidth) / 2), height: max(0, (height - cropHeight) / 2))
        let centerX = width / 2 + CGFloat(min(max(s.panX, -1), 1)) * travel.width
        let centerY = height / 2 + CGFloat(min(max(s.panY, -1), 1)) * travel.height
        let crop = CGRect(x: centerX - cropWidth / 2, y: centerY - cropHeight / 2, width: cropWidth, height: cropHeight)

        var outputWidth: CGFloat, outputHeight: CGFloat
        if s.outputResolution == .capture {
            outputWidth = baseWidth
            outputHeight = baseHeight
        } else {
            let shortSide = CGFloat(s.outputResolution.rawValue)
            if aspect >= 1 {
                outputHeight = shortSide
                outputWidth = shortSide * aspect
            } else {
                outputWidth = shortSide
                outputHeight = shortSide / aspect
            }
        }
        // Video encoders want even dimensions.
        outputWidth = max(2, (outputWidth / 2).rounded() * 2)
        outputHeight = max(2, (outputHeight / 2).rounded() * 2)

        return FrameGeometry(sourceSize: source, cropRect: crop,
                             outputSize: CGSize(width: outputWidth, height: outputHeight),
                             scale: outputWidth / cropWidth,
                             losslessZoomLimit: min(baseWidth / outputWidth, baseHeight / outputHeight),
                             panTravel: travel)
    }

    public static func frame(_ image: CIImage, _ g: FrameGeometry) -> CIImage {
        let outputRect = CGRect(origin: .zero, size: g.outputSize)
        if g.cropRect.integral == image.extent, g.outputSize == image.extent.size { return image }

        let crop = g.cropRect
        var framed = image.cropped(to: crop).clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        if g.scale < 0.999 {
            // Lanczos keeps downscaled (lossless-zoom) frames crisp and free of aliasing.
            framed = framed.cropped(to: CGRect(x: -4, y: -4, width: crop.width + 8, height: crop.height + 8))
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: g.scale, kCIInputAspectRatioKey: 1.0])
        } else if g.scale > 1.001 {
            framed = framed.transformed(by: CGAffineTransform(scaleX: g.scale, y: g.scale))
        }
        return framed.cropped(to: outputRect)
    }

    // MARK: Adjustments

    public static func adjust(_ input: CIImage, _ s: ImageSettings, _ g: FrameGeometry) -> CIImage {
        var image = input
        let extent = CGRect(origin: .zero, size: g.outputSize)
        let pixelScale = max(extent.width, extent.height) / 1920

        if s.exposure != 0 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: s.exposure])
        }

        // Smart HDR: compress the tonal range (recover highlights, lift shadows),
        // then restore local contrast so the result doesn't look flat.
        let hdr = s.hdr ? min(max(s.hdrStrength, 0), 1) : 0
        let recovery = min(1, s.highlights + 0.5 * hdr)
        let lift = min(1, s.shadows + 0.55 * hdr)
        if recovery > 0 || lift > 0 {
            image = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 1 - 0.7 * recovery,
                "inputShadowAmount": lift,
                "inputRadius": hdr > 0 ? 3.0 : 0.0,
            ])
        }
        if hdr > 0 {
            image = image.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 24 * pixelScale,
                kCIInputIntensityKey: 0.35 * hdr,
            ]).cropped(to: extent)
        }

        if s.brightness != 0 || s.contrast != 1 || s.saturation != 1 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: s.brightness,
                kCIInputContrastKey: s.contrast,
                kCIInputSaturationKey: s.saturation,
            ])
        }
        let vibrance = s.vibrance + 0.2 * hdr
        if vibrance != 0 {
            image = image.applyingFilter("CIVibrance", parameters: ["inputAmount": vibrance])
        }
        if s.temperature != 0 || s.tint != 0 {
            // A higher source neutral warms the image; a negative target tint pushes toward magenta.
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + 30 * s.temperature, y: 0),
                "inputTargetNeutral": CIVector(x: 6500, y: -0.5 * s.tint),
            ])
        }
        if s.hue != 0 {
            image = image.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: s.hue * .pi / 180])
        }
        if s.gamma != 1, s.gamma > 0 {
            image = image.applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 / s.gamma])
        }

        if s.noiseReduction > 0 {
            image = image.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.06 * s.noiseReduction,
                kCIInputSharpnessKey: 0.4,
            ])
        }
        if s.sharpness > 0 {
            image = image.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: s.sharpness,
                kCIInputRadiusKey: 1.5 * pixelScale,
            ])
        }
        if let filter = s.look.filterName {
            image = image.applyingFilter(filter)
        }
        if s.vignette > 0 {
            image = image.applyingFilter("CIVignetteEffect", parameters: [
                kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY),
                kCIInputRadiusKey: hypot(extent.width, extent.height) * 0.42,
                kCIInputIntensityKey: s.vignette,
                "inputFalloff": 0.6,
            ])
        }
        return image.cropped(to: extent)
    }

    // MARK: Overlays

    public static func overlay(_ image: CIImage, options: OverlayOptions) -> CIImage {
        guard options.isActive else { return image }
        let extent = image.extent
        let luminance = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        var result = image

        if options.focusPeaking {
            let sensitivity = min(max(options.peakingSensitivity, 0), 1)
            let edges = luminance.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 3 + 9 * sensitivity])
            let mask = edges.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.55 - 0.35 * sensitivity])
            let color = CIImage(color: CIColor(red: 1, green: 0.12, blue: 0.08)).cropped(to: extent)
            result = color.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: result, kCIInputMaskImageKey: mask,
            ])
        }

        if options.zebra {
            // Threshold in display (sRGB) terms so 95% means what it means on a camera.
            let display = luminance.applyingFilter("CILinearToSRGBToneCurve")
            let mask = display.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": options.zebraThreshold])
            let stripeWidth = max(3, extent.height / 160)
            if let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
                "inputColor0": CIColor(red: 1, green: 1, blue: 1),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0),
                "inputWidth": stripeWidth,
                "inputSharpness": 1,
            ])?.outputImage?.transformed(by: CGAffineTransform(rotationAngle: .pi / 4)).cropped(to: extent) {
                result = stripes.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: result, kCIInputMaskImageKey: mask,
                ])
            }
        }
        return result.cropped(to: extent)
    }
}

// MARK: - Analysis

public struct Histogram: Equatable, Sendable {
    public var red: [Float]
    public var green: [Float]
    public var blue: [Float]
    public var luma: [Float]

    public static let empty = Histogram(red: [], green: [], blue: [], luma: [])

    /// Fraction of pixels in the brightest and darkest bins.
    public var highlightClipping: Double { fraction(luma.suffix(1)) }
    public var shadowClipping: Double { fraction(luma.prefix(1)) }

    private func fraction(_ bins: ArraySlice<Float>) -> Double {
        let total = luma.reduce(0, +)
        guard total > 0 else { return 0 }
        return Double(bins.reduce(0, +) / total)
    }
}

/// Measures frames on the GPU (histograms, average color). Not thread-safe; use from one queue.
public final class FrameAnalyzer {
    private let context: CIContext

    public init(context: CIContext) { self.context = context }

    public func histogram(of image: CIImage, bins: Int = 64) -> Histogram? {
        let longest = max(image.extent.width, image.extent.height)
        guard longest > 0 else { return nil }
        let scale = min(1, 320 / longest)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .applyingFilter("CILinearToSRGBToneCurve")
        let extent = small.extent

        func measure(_ input: CIImage) -> [Float]? {
            guard let output = CIFilter(name: "CIAreaHistogram", parameters: [
                kCIInputImageKey: input,
                kCIInputExtentKey: CIVector(cgRect: extent),
                "inputCount": bins,
                "inputScale": 1.0,
            ])?.outputImage else { return nil }
            var data = [Float](repeating: 0, count: bins * 4)
            context.render(output, toBitmap: &data, rowBytes: bins * 4 * MemoryLayout<Float>.size,
                           bounds: CGRect(x: 0, y: 0, width: bins, height: 1), format: .RGBAf, colorSpace: nil)
            return data
        }

        guard let color = measure(small),
              let gray = measure(small.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])) else { return nil }
        func channel(_ data: [Float], _ offset: Int) -> [Float] { stride(from: offset, to: data.count, by: 4).map { data[$0] } }
        return Histogram(red: channel(color, 0), green: channel(color, 1), blue: channel(color, 2), luma: channel(gray, 0))
    }

    /// Average color in linear light.
    public func averageColor(of image: CIImage) -> SIMD3<Float>? {
        guard !image.extent.isEmpty, let output = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent),
        ])?.outputImage else { return nil }
        var pixel = [Float](repeating: 0, count: 4)
        context.render(output, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return SIMD3(pixel[0], pixel[1], pixel[2])
    }
}

extension ImageSettings {
    /// Nudges exposure, white balance and tone toward a balanced frame, measured on the current output.
    /// Repeated calls converge because each step is a correction on top of the current settings.
    public mutating func autoEnhance(average: SIMD3<Float>, histogram: Histogram?) {
        let r = max(average.x, 1e-4), g = max(average.y, 1e-4), b = max(average.z, 1e-4)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b

        // Exposure toward ~18% linear mid-gray, gently.
        let ev = Double(log2(0.18 / luminance)) * 0.7
        exposure = min(max(exposure + min(max(ev, -1.5), 1.5), -2), 2)

        // Gray-world white balance. Coefficients come from measuring CamDeck's own
        // temperature/tint filter: one slider unit moves log2(r/b) by ~0.0069 and log2(g/rb) by ~0.0044.
        let warmth = Double(log2(r / b))
        temperature = min(max(temperature - warmth / 0.0069 * 0.6, -100), 100)
        let greenCast = Double(log2(g / ((r + b) / 2)))
        tint = min(max(tint + greenCast / 0.0044 * 0.6, -100), 100)

        if let histogram {
            if histogram.highlightClipping > 0.02 { highlights = min(1, max(highlights, 0.3 + histogram.highlightClipping * 4)) }
            if histogram.shadowClipping > 0.05 { shadows = min(1, max(shadows, 0.25 + histogram.shadowClipping * 2)) }
        }
        if vibrance == 0 { vibrance = 0.1 }
    }
}
