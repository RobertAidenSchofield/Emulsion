import Foundation
import Metal
import simd

/// Darkroom and emulsion settings for the spectral engine (Develop screen, Lab drawer).
/// Neutral values reproduce spektrafilm's defaults exactly.
struct FilmLook: Codable, Sendable, Hashable {
    /// Enlarger exposure, in stops (print density, not scene exposure).
    var printExposureEV = 0.0
    /// Enlarger filtration change from the neutral pack, in Kodak CC (100 = 1.0 density).
    /// More yellow filtration → bluer print; more magenta → greener print.
    var yellowCC = 0.0
    var magentaCC = 0.0
    /// Multipliers on spektrafilm's grain, halation and DIR coupler strength (1 = default).
    var grain = 1.0
    var halation = 1.0
    var couplers = 1.0

    static let neutral = FilmLook()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        printExposureEV = try c.decodeIfPresent(Double.self, forKey: .printExposureEV) ?? 0
        yellowCC = try c.decodeIfPresent(Double.self, forKey: .yellowCC) ?? 0
        magentaCC = try c.decodeIfPresent(Double.self, forKey: .magentaCC) ?? 0
        grain = try c.decodeIfPresent(Double.self, forKey: .grain) ?? 1
        halation = try c.decodeIfPresent(Double.self, forKey: .halation) ?? 1
        couplers = try c.decodeIfPresent(Double.self, forKey: .couplers) ?? 1
    }
}

/// Each film's default look ("Use as default for this film"); new captures and the
/// on-device viewfinder LUT use it.
enum FilmLookDefaults {
    private static let key = "filmLooks"

    static func look(for stockID: String) -> FilmLook {
        guard let data = UserDefaults.standard.data(forKey: key),
              let all = try? JSONDecoder().decode([String: FilmLook].self, from: data) else { return .neutral }
        return all[stockID] ?? .neutral
    }

    static func set(_ look: FilmLook, for stockID: String) {
        var all = (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: FilmLook].self, from: $0) } ?? [:]
        all[stockID] = look == .neutral ? nil : look
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: key)
    }
}

// MARK: Enlarger ingredients (export_stock.py export_enlarger)

struct EnlargerManifest: Decodable {
    let lamp: SpectralManifest.Table
    let filters: SpectralManifest.Table
    let neutral_cc: [Double]          // C, M, Y
    let paper_sensitivity: SpectralManifest.Table
    let midgray_density: SpectralManifest.Table
    let wavelength_mask: SpectralManifest.Table
    let normalize: Bool
    let print_exposure: Double
}

/// CPU-side copies of the small tables needed to rebuild look-dependent GPU tables.
struct LookIngredients: Sendable {
    let lamp: [Double], filters: [Double], sensitivity: [Double], midgray: [Double], mask: [Double]
    let neutralCC: [Double]
    let normalize: Bool
    let filmCurves: [Double]          // N×3, normalised (after couplers)
    let logExposure: [Double]         // N
    let couplers: [[Double]]          // amount 1, row = donor layer
    let positive: Bool

    init(directory: URL, manifest: SpectralManifest, enlarger: EnlargerManifest) throws {
        func read(_ t: SpectralManifest.Table) throws -> [Double] {
            try Data(contentsOf: directory.appending(path: t.file)).withUnsafeBytes { raw in
                raw.bindMemory(to: Float.self).map(Double.init)
            }
        }
        lamp = try read(enlarger.lamp)
        filters = try read(enlarger.filters)
        sensitivity = try read(enlarger.paper_sensitivity)
        midgray = try read(enlarger.midgray_density)
        mask = try read(enlarger.wavelength_mask)
        neutralCC = enlarger.neutral_cc
        normalize = enlarger.normalize
        let d = manifest.stages.film_develop
        filmCurves = try read(d.curves)
        logExposure = (0..<d.log_exposure.count).map { d.log_exposure.start + d.log_exposure.step * Double($0) }
        couplers = d.couplers_matrix
        positive = d.positive
    }

    /// Print-exposure weights (Λ×3) for a filtration change; mirrors print_weights_numpy.
    func printWeights(yellowCC: Double, magentaCC: Double) -> [Float] {
        let cc = [neutralCC[0], neutralCC[1] + magentaCC, neutralCC[2] + yellowCC]
        let count = lamp.count
        var light = [Double](repeating: 0, count: count)
        for l in 0..<count {
            var transmit = 1.0
            for k in 0..<3 { transmit *= 1 - (1 - filters[l * 3 + k]) * (1 - pow(10, -cc[k] / 100)) }
            light[l] = lamp[l] * transmit
        }
        var factor = 1.0
        if normalize {
            var raw = [0.0, 0.0, 0.0]
            for l in 0..<count where !midgray[l].isNaN {
                let t = pow(10, -midgray[l]) * light[l]
                for c in 0..<3 { raw[c] += t * sensitivity[l * 3 + c] }
            }
            factor = 1 / exp(raw.map { log(max($0, 1e-10)) }.reduce(0, +) / 3)
        }
        return (0..<(count * 3)).map { i in Float(light[i / 3] * sensitivity[i] * factor * mask[i / 3]) }
    }

    /// Density curves before DIR couplers for a coupler strength (compute_density_curves_before_dir_couplers).
    func curvesBeforeCouplers(amount: Double) -> [Float] {
        let n = logExposure.count
        let dmax = (0..<3).map { c in (0..<n).map { filmCurves[$0 * 3 + c] }.max() ?? 0 }
        var out = [Float](repeating: 0, count: n * 3)
        for c in 0..<3 {
            // Exposure each sample needed before inhibition: log E0 = log E − Σ_k silver_k · M[k][c].
            var axis = [Double](repeating: 0, count: n)
            var values = [Double](repeating: 0, count: n)
            for i in 0..<n {
                var inhibition = 0.0
                for k in 0..<3 {
                    let d = filmCurves[i * 3 + k]
                    inhibition += (positive ? dmax[k] - d : d) * couplers[k][c] * amount
                }
                axis[i] = logExposure[i] - inhibition
                values[i] = positive ? -filmCurves[i * 3 + c] : filmCurves[i * 3 + c]
            }
            for i in 0..<n {
                let v = Self.interp(logExposure[i], axis, values)
                out[i * 3 + c] = Float(positive ? -v : v)
            }
        }
        return out
    }

    /// np.interp: linear, clamped to the end values; axis increasing.
    static func interp(_ x: Double, _ xp: [Double], _ fp: [Double]) -> Double {
        if x <= xp[0] { return fp[0] }
        if x >= xp[xp.count - 1] { return fp[fp.count - 1] }
        var lo = 0, hi = xp.count - 1
        while hi - lo > 1 { let mid = (lo + hi) / 2; if xp[mid] <= x { lo = mid } else { hi = mid } }
        let dx = xp[hi] - xp[lo]
        return dx == 0 ? fp[hi] : fp[lo] + (x - xp[lo]) / dx * (fp[hi] - fp[lo])
    }
}

extension SpectralStockFull {
    /// This stock with a look applied: rebuilt print weights, print exposure and coupler tables.
    /// Grain and halation multipliers travel in SpectralRenderOptions.
    func applying(_ look: FilmLook, device: MTLDevice) -> SpectralStockFull {
        guard let ingredients, look != .neutral else { return self }
        var copy = self
        var params = base.params
        var tables = base.tables
        if look.yellowCC != 0 || look.magentaCC != 0 {
            let weights = ingredients.printWeights(yellowCC: look.yellowCC, magentaCC: look.magentaCC)
            if let b = device.makeBuffer(bytes: weights, length: weights.count * 4) { tables[5] = b }
        }
        params.printExpose.exposureScale *= Float(pow(2, look.printExposureEV))
        if look.couplers != 1 {
            let curves = ingredients.curvesBeforeCouplers(amount: look.couplers)
            if let b = device.makeBuffer(bytes: curves, length: curves.count * 4) { tables[2] = b }
            params.filmDevelop.couplers = .appliedOnRight(ingredients.couplers) * Float(look.couplers)
        }
        copy.base = SpectralStock(manifest: base.manifest, params: params, tables: tables)
        return copy
    }
}
