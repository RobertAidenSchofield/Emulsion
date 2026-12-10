import CoreImage
import Foundation
import os

/// The editor's settings on top of the film (Develop: Crop, Light, Colour, Effects). Applied to
/// the print, after the film, the way a scan is adjusted; saved in the recipe, never baked into
/// the original. Every neutral value leaves the print untouched.
struct PhotoEdit: Codable, Sendable, Hashable {
    // MARK: Crop & straighten
    /// Clockwise quarter turns, 0–3.
    var quarterTurns = 0
    var flipped = false
    /// Degrees, −45…45; the picture is scaled to fill, so no corners go blank.
    var straighten = 0.0
    /// Normalised (0–1, top-left origin) in the turned, flipped, straightened picture. nil = all of it.
    var crop: CGRect?
    /// The aspect the crop is locked to (width ÷ height), nil = free. For the crop tool only.
    var cropAspect: Double?

    // MARK: Light (−1…1)
    var contrast = 0.0
    var highlights = 0.0
    var shadows = 0.0
    var whites = 0.0
    var blacks = 0.0

    // MARK: Colour (−1…1)
    var tint = 0.0
    var saturation = 0.0
    var vibrance = 0.0
    /// Per-hue changes, one entry per `HueBand`.
    var mixer = HueMixer()

    // MARK: Effects & detail
    var fade = 0.0           // 0…1
    var vignette = 0.0       // −1 (darker edges) … 1 (lighter)
    var clarity = 0.0        // −1…1
    var sharpness = 0.0      // 0…1
    var lightLeak = 0.0      // 0…1
    var border = Border.none

    enum Border: String, Codable, Sendable, CaseIterable { case none, white, black }

    static let neutral = PhotoEdit()

    init() {}

    /// Older recipes and later fields decode to their neutral values.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func d(_ key: CodingKeys) -> Double { (try? c.decodeIfPresent(Double.self, forKey: key)) ?? 0 }
        quarterTurns = (try? c.decodeIfPresent(Int.self, forKey: .quarterTurns)) ?? 0
        flipped = (try? c.decodeIfPresent(Bool.self, forKey: .flipped)) ?? false
        straighten = d(.straighten)
        crop = (try? c.decodeIfPresent(CGRect.self, forKey: .crop)) ?? nil
        cropAspect = (try? c.decodeIfPresent(Double.self, forKey: .cropAspect)) ?? nil
        contrast = d(.contrast); highlights = d(.highlights); shadows = d(.shadows); whites = d(.whites); blacks = d(.blacks)
        tint = d(.tint); saturation = d(.saturation); vibrance = d(.vibrance)
        mixer = (try? c.decodeIfPresent(HueMixer.self, forKey: .mixer)) ?? HueMixer()
        fade = d(.fade); vignette = d(.vignette); clarity = d(.clarity); sharpness = d(.sharpness); lightLeak = d(.lightLeak)
        border = (try? c.decodeIfPresent(Border.self, forKey: .border)) ?? .none
    }

    var hasGeometry: Bool { quarterTurns % 4 != 0 || flipped || straighten != 0 || crop != nil }
    var hasLight: Bool { contrast != 0 || highlights != 0 || shadows != 0 || whites != 0 || blacks != 0 }
    var hasColour: Bool { tint != 0 || saturation != 0 || vibrance != 0 || !mixer.isNeutral }
    var hasEffects: Bool { fade != 0 || vignette != 0 || clarity != 0 || sharpness != 0 || lightLeak != 0 || border != .none }
}

/// The eight hue bands of the colour mixer.
enum HueBand: Int, CaseIterable, Codable, Sendable {
    case red, orange, yellow, green, aqua, blue, purple, magenta

    var name: String { String(describing: self).capitalized }
    /// Band centre, degrees.
    var centre: Double { [0, 30, 60, 120, 180, 225, 270, 315][rawValue] }
}

/// Hue, saturation and luminance changes per band, each −1…1.
struct HueMixer: Codable, Sendable, Hashable {
    var hue = [Double](repeating: 0, count: 8)
    var saturation = [Double](repeating: 0, count: 8)
    var luminance = [Double](repeating: 0, count: 8)

    var isNeutral: Bool { (hue + saturation + luminance).allSatisfy { $0 == 0 } }
}

// MARK: Rendering

/// Applies a `PhotoEdit` to a display-encoded Display P3 print with Core Image. Effects with a
/// size (clarity, sharpening, vignette, border) scale with the picture, so a 2.5 MP preview
/// matches the full-size render.
enum PhotoEditRenderer {
    /// - Parameter includeCrop: false while the crop tool is open: the whole turned, straightened
    ///   picture, so the crop frame can be drawn over it.
    static func apply(_ edit: PhotoEdit, to print: CIImage, includeCrop: Bool = true) -> CIImage {
        guard edit != .neutral else { return print }
        var image = print
        let extent = image.extent
        let longSide = max(extent.width, extent.height)

        // Light and colour: one generated colour cube in Display P3 (tone curve, fade, the
        // mixer, saturation and vibrance), after a tint shift and local highlight/shadow recovery.
        if edit.tint != 0 {
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 6500, y: -edit.tint * 40),
            ])
        }
        if edit.highlights < 0 || edit.shadows > 0 {
            image = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 1 + min(edit.highlights, 0) * 0.6,
                "inputShadowAmount": max(edit.shadows, 0) * 0.5,
                kCIInputRadiusKey: longSide * 0.01,
            ]).cropped(to: extent)
        }
        if edit.hasLight || edit.hasColour || edit.fade != 0, let cube = ToneCube.data(for: edit) {
            image = image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": ToneCube.size,
                "inputCubeData": cube,
                "inputColorSpace": ToneCube.space,
            ])
        }

        // Detail.
        if edit.clarity > 0 {
            image = image.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: longSide * 0.015, kCIInputIntensityKey: edit.clarity * 0.6,
            ]).cropped(to: extent)
        } else if edit.clarity < 0 {
            let soft = image.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: longSide * 0.006]).cropped(to: extent)
            image = soft.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: image, kCIInputTimeKey: 1 + edit.clarity * 0.6,
            ]).cropped(to: extent)
        }
        if edit.sharpness > 0 {
            image = image.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: edit.sharpness * 0.9, kCIInputRadiusKey: max(longSide / 2000, 1),
            ]).cropped(to: extent)
        }

        image = geometry(edit, image, includeCrop: includeCrop)

        // Effects on the final frame.
        let frame = image.extent
        if edit.vignette != 0 {
            let centre = CIVector(x: frame.midX, y: frame.midY)
            let halfDiagonal = hypot(frame.width, frame.height) / 2
            let mask = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": centre, "inputRadius0": halfDiagonal * 0.45, "inputRadius1": halfDiagonal,
                "inputColor0": CIColor.black, "inputColor1": CIColor.white,
            ])?.outputImage?.cropped(to: frame)
            let shifted = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: edit.vignette * 1.3])
            if let mask {
                image = shifted.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask,
                ]).cropped(to: frame)
            }
        }
        if edit.lightLeak > 0 {
            let side = max(frame.width, frame.height)
            let a = edit.lightLeak
            if let leak = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: frame.minX + frame.width * 0.04, y: frame.maxY - frame.height * 0.1),
                "inputRadius0": side * 0.02, "inputRadius1": side * 0.75,
                "inputColor0": CIColor(red: 1, green: 0.42, blue: 0.12, alpha: 0.85 * a),
                "inputColor1": CIColor(red: 1, green: 0.2, blue: 0.05, alpha: 0),
            ])?.outputImage?.cropped(to: frame) {
                image = leak.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: image]).cropped(to: frame)
            }
        }
        // No border while cropping: the crop frame is measured against the picture alone.
        if edit.border != .none, includeCrop {
            let b = (min(frame.width, frame.height) * 0.045).rounded()
            let colour = edit.border == .white ? CIColor(red: 0.96, green: 0.95, blue: 0.93) : CIColor(red: 0.03, green: 0.03, blue: 0.03)
            let canvas = CIImage(color: colour).cropped(to: frame.insetBy(dx: -b, dy: -b))
            image = image.composited(over: canvas)
        }
        return image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    /// Turn, flip, straighten (scaled to fill), crop. The same steps for the negative.
    static func geometry(_ edit: PhotoEdit, _ input: CIImage, includeCrop: Bool = true) -> CIImage {
        guard edit.hasGeometry else { return input }
        var image = input
        let turns = ((edit.quarterTurns % 4) + 4) % 4
        let orientation: CGImagePropertyOrientation = switch (turns, edit.flipped) {
        case (0, false): .up
        case (1, false): .right
        case (2, false): .down
        case (3, false): .left
        case (0, true): .upMirrored
        case (1, true): .rightMirrored
        case (2, true): .downMirrored
        default: .leftMirrored
        }
        if orientation != .up { image = image.oriented(orientation) }
        image = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))

        if edit.straighten != 0 {
            let e = image.extent
            let θ = edit.straighten * .pi / 180
            let k = straightenScale(width: e.width, height: e.height, degrees: edit.straighten)
            let rotated = image.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
                    .concatenating(CGAffineTransform(rotationAngle: -θ))     // CI's y points up: negate for clockwise
                    .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY)))
            let w = e.width * k, h = e.height * k
            image = rotated.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h).integral)
            image = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
        }

        if includeCrop, let crop = edit.crop {
            let e = image.extent
            let r = CGRect(x: crop.minX * e.width, y: (1 - crop.maxY) * e.height,
                           width: crop.width * e.width, height: crop.height * e.height).integral.intersection(e)
            if r.width >= 8, r.height >= 8 {
                image = image.cropped(to: r).transformed(by: .init(translationX: -r.minX, y: -r.minY))
            }
        }
        return image
    }

    /// How much a w×h picture rotated by `degrees` must shrink so a same-shaped frame fits inside it.
    static func straightenScale(width w: CGFloat, height h: CGFloat, degrees: Double) -> CGFloat {
        let θ = abs(degrees) * .pi / 180
        let c = cos(θ), s = sin(θ)
        return min(w / (w * c + h * s), h / (w * s + h * c))
    }
}

/// The Light, Colour and fade settings as one 33³ colour cube in Display P3 (display-encoded).
private enum ToneCube {
    static let size = 33
    static let space = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let cache = OSAllocatedUnfairLock<[Key: Data]>(initialState: [:])

    private struct Key: Hashable {
        let contrast, highlights, shadows, whites, blacks, saturation, vibrance, fade: Double
        let mixer: HueMixer
    }

    static func data(for edit: PhotoEdit) -> Data? {
        let key = Key(contrast: edit.contrast, highlights: edit.highlights, shadows: edit.shadows, whites: edit.whites,
                      blacks: edit.blacks, saturation: edit.saturation, vibrance: edit.vibrance, fade: edit.fade,
                      mixer: edit.mixer)
        if let hit = cache.withLock({ $0[key] }) { return hit }
        let data = build(key)
        cache.withLock { if $0.count > 24 { $0.removeAll() }; $0[key] = data }
        return data
    }

    private static func build(_ k: Key) -> Data {
        let curve = ToneCurve(contrast: k.contrast, highlights: k.highlights, shadows: k.shadows,
                              whites: k.whites, blacks: k.blacks)
        let lift = k.fade * 0.14
        let n = size
        var values = [Float](repeating: 0, count: n * n * n * 4)
        var i = 0
        for bi in 0..<n {
            for gi in 0..<n {
                for ri in 0..<n {
                    var r = Double(ri) / Double(n - 1), g = Double(gi) / Double(n - 1), b = Double(bi) / Double(n - 1)
                    r = curve(r); g = curve(g); b = curve(b)
                    (r, g, b) = colour(r, g, b, k)
                    r = lift + r * (1 - lift); g = lift + g * (1 - lift); b = lift + b * (1 - lift)
                    values[i] = Float(min(max(r, 0), 1))
                    values[i + 1] = Float(min(max(g, 0), 1))
                    values[i + 2] = Float(min(max(b, 0), 1))
                    values[i + 3] = 1
                    i += 4
                }
            }
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// The mixer in HSL; vibrance and saturation around the pixel's luma (Display P3 weights),
    /// so a desaturated colour keeps its brightness.
    private static func colour(_ r0: Double, _ g0: Double, _ b0: Double, _ k: Key) -> (Double, Double, Double) {
        var (r, g, b) = (r0, g0, b0)
        if !k.mixer.isNeutral {
            var (h, s, l) = HSL.from(r, g, b)
            if s > 0.0001 {
                var dh = 0.0, ds = 0.0, dl = 0.0
                for band in HueBand.allCases {
                    let w = weight(hue: h, band: band)
                    guard w > 0 else { continue }
                    dh += w * k.mixer.hue[band.rawValue]
                    ds += w * k.mixer.saturation[band.rawValue]
                    dl += w * k.mixer.luminance[band.rawValue]
                }
                h = (h + dh * 20).truncatingRemainder(dividingBy: 360)
                if h < 0 { h += 360 }
                s = min(max(s * (1 + ds), 0), 1)
                // Luminance moves in proportion to how coloured the pixel is, so greys stay put.
                l = min(max(l + dl * 0.44 * min(s * 1.5, 1) * (dl > 0 ? 1 - l : l), 0), 1)
                (r, g, b) = HSL.to(h, s, l)
            }
        }
        if k.vibrance != 0 || k.saturation != 0 {
            let y = 0.2290 * r + 0.6917 * g + 0.0793 * b
            let chroma = max(r, g, b) - min(r, g, b)
            var factor = 1 + k.saturation
            if k.vibrance != 0 { factor *= 1 + k.vibrance * (1 - min(chroma, 1)) }
            r = y + (r - y) * factor; g = y + (g - y) * factor; b = y + (b - y) * factor
        }
        return (r, g, b)
    }

    /// Smooth falloff between neighbouring band centres.
    private static func weight(hue: Double, band: HueBand) -> Double {
        let centres = HueBand.allCases.map(\.centre)
        let i = band.rawValue
        let previous = centres[(i + 7) % 8], next = centres[(i + 1) % 8]
        func gap(_ a: Double, _ b: Double) -> Double { var d = b - a; if d <= 0 { d += 360 }; return d }
        var d = hue - band.centre
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        let span = d >= 0 ? gap(band.centre, next) : gap(previous, band.centre)
        let t = abs(d) / span
        guard t < 1 else { return 0 }
        return 0.5 + 0.5 * cos(t * .pi)
    }
}

/// Monotone curve through five points: blacks, shadows, mid-grey, highlights, whites.
private struct ToneCurve {
    private let xs: [Double] = [0, 0.25, 0.5, 0.75, 1]
    private let ys: [Double]
    private let slopes: [Double]

    init(contrast: Double, highlights: Double, shadows: Double, whites: Double, blacks: Double) {
        var ys = [
            0 + blacks * 0.12,
            0.25 + shadows * 0.1 - contrast * 0.06,
            0.5,
            0.75 + highlights * 0.1 + contrast * 0.06,
            1 + whites * 0.12,
        ]
        for i in 1..<ys.count { ys[i] = max(ys[i], ys[i - 1] + 0.01) }
        self.ys = ys
        // Fritsch–Carlson slopes: no overshoot, so the curve never reverses.
        let n = ys.count
        var d = (0..<(n - 1)).map { (ys[$0 + 1] - ys[$0]) / 0.25 }
        var m = [Double](repeating: 0, count: n)
        m[0] = d[0]; m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        for i in 0..<(n - 1) where d[i] != 0 {
            let a = m[i] / d[i], b = m[i + 1] / d[i]
            let s = a * a + b * b
            if s > 9 { let t = 3 / s.squareRoot(); m[i] = t * a * d[i]; m[i + 1] = t * b * d[i] }
        }
        d.removeAll()
        slopes = m
    }

    func callAsFunction(_ x: Double) -> Double {
        let i = min(max(Int(x / 0.25), 0), 3)
        let h = 0.25, t = (x - xs[i]) / h
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h * slopes[i]
            + (-2 * t3 + 3 * t2) * ys[i + 1] + (t3 - t2) * h * slopes[i + 1]
    }
}

private enum HSL {
    static func from(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let mx = max(r, g, b), mn = min(r, g, b)
        let l = (mx + mn) / 2
        guard mx - mn > 1e-6 else { return (0, 0, l) }
        let d = mx - mn
        let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
        var h: Double
        if mx == r { h = (g - b) / d + (g < b ? 6 : 0) }
        else if mx == g { h = (b - r) / d + 2 }
        else { h = (r - g) / d + 4 }
        h *= 60
        return (h, s, l)
    }

    static func to(_ h: Double, _ s: Double, _ l: Double) -> (Double, Double, Double) {
        guard s > 1e-6 else { return (l, l, l) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        func channel(_ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1 / 6 { return p + (q - p) * 6 * t }
            if t < 1 / 2 { return q }
            if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
            return p
        }
        let hn = h / 360
        return (channel(hn + 1 / 3), channel(hn), channel(hn - 1 / 3))
    }
}
