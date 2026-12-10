import Foundation
import Metal
import simd

// MARK: Exported stock data (tools/spectral/export_stock.py)

struct SpectralManifest: Decodable {
    struct Table: Decodable { let file: String; let shape: [Int] }
    struct Axis: Decodable { let start: Double; let step: Double; let count: Int }

    struct FilmExpose: Decodable {
        let tc_lut: Table
        let rgb_to_xyz: [[Double]]
        let exposure_scale: Double
    }
    struct FilmDevelop: Decodable {
        let log_exposure: Axis
        let gamma: [Double]
        let curves: Table
        let curves_before_couplers: Table
        let couplers_matrix: [[Double]]
        let couplers_active: Bool
        let density_max: [Double]
        let positive: Bool
    }
    struct PrintExpose: Decodable {
        let channel_density: Table
        let base_density: Table
        let weights: Table
        let preflash: [Double]
        let exposure_scale: Double
    }
    struct PrintDevelop: Decodable { let log_exposure: Axis; let curves: Table }
    struct Scan: Decodable {
        let channel_density: Table
        let base_density: Table
        let weights: Table
        let xyz_to_rgb: [[Double]]
    }
    struct Stages: Decodable {
        let film_expose: FilmExpose
        let film_develop: FilmDevelop
        let print_expose: PrintExpose
        let print_develop: PrintDevelop
        let scan: Scan
        let enlarger: EnlargerManifest?
    }

    let film: String
    let paper: String
    let stages: Stages
    let fixtures: [String: Table]?
}

// MARK: GPU parameter blocks — must match SpectralStages.metal

struct CurveAxisGPU { var start: Float; var step: Float; var count: UInt32 }

struct FilmExposeParamsGPU {
    var rgbToXYZ: simd_float3x3
    var exposureScale: Float
    var lutSize: UInt32
}

struct FilmDevelopParamsGPU {
    var axis: CurveAxisGPU
    var gamma: SIMD3<Float>
    var couplers: simd_float3x3
    var densityMax: SIMD3<Float>
    var couplersActive: UInt32
    var positive: UInt32
}

struct SpectralParamsGPU {
    var wavelengths: UInt32
    var preflash: SIMD3<Float>
    var exposureScale: Float
    var xyzToRGB: simd_float3x3
}

struct StageParamsGPU {
    var filmExpose: FilmExposeParamsGPU
    var filmDevelop: FilmDevelopParamsGPU
    var printExpose: SpectralParamsGPU
    var printAxis: CurveAxisGPU
    var scan: SpectralParamsGPU
}

/// The spectral pipeline stages, in order.
enum SpectralStage: UInt32, CaseIterable, Comparable, Sendable {
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    case filmExpose, filmDevelop, printExpose, printDevelop, scan

    /// spektrafilm tap each stage writes (and the next stage reads).
    var outputTap: String {
        ["log_e_film", "cmy_film", "log_e_print", "cmy_print", "rgb_uncompressed"][Int(rawValue)]
    }
    var inputTap: String {
        ["input", "log_e_film", "cmy_film", "log_e_print", "cmy_print"][Int(rawValue)]
    }
}

/// One stock's tables on the GPU.
struct SpectralStock: @unchecked Sendable {
    let manifest: SpectralManifest
    var params: StageParamsGPU
    /// In buffer-index order 3…12 of `spectralStages`.
    var tables: [MTLBuffer]

    init(manifest: SpectralManifest, params: StageParamsGPU, tables: [MTLBuffer]) {
        self.manifest = manifest
        self.params = params
        self.tables = tables
    }

    init(directory: URL, device: MTLDevice) throws {
        let manifest = try JSONDecoder().decode(
            SpectralManifest.self, from: Data(contentsOf: directory.appending(path: "manifest.json")))
        let s = manifest.stages

        func buffer(_ table: SpectralManifest.Table) throws -> MTLBuffer {
            let data = try Data(contentsOf: directory.appending(path: table.file))
            let expected = table.shape.reduce(1, *) * MemoryLayout<Float>.size
            guard data.count == expected,
                  let buffer = data.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: data.count) })
            else { throw CubeLUTError.malformed("\(table.file): \(data.count) bytes, expected \(expected)") }
            buffer.label = table.file
            return buffer
        }

        tables = try [
            buffer(s.film_expose.tc_lut),
            buffer(s.film_develop.curves),
            buffer(s.film_develop.curves_before_couplers),
            buffer(s.print_expose.channel_density),
            buffer(s.print_expose.base_density),
            buffer(s.print_expose.weights),
            buffer(s.print_develop.curves),
            buffer(s.scan.channel_density),
            buffer(s.scan.base_density),
            buffer(s.scan.weights),
        ]
        let wavelengths = UInt32(s.print_expose.base_density.shape[0])
        params = StageParamsGPU(
            filmExpose: FilmExposeParamsGPU(
                rgbToXYZ: .appliedOnLeft(s.film_expose.rgb_to_xyz),
                exposureScale: Float(s.film_expose.exposure_scale),
                lutSize: UInt32(s.film_expose.tc_lut.shape[0])),
            filmDevelop: FilmDevelopParamsGPU(
                axis: .init(s.film_develop.log_exposure),
                gamma: .init(s.film_develop.gamma),
                couplers: .appliedOnRight(s.film_develop.couplers_matrix),
                densityMax: .init(s.film_develop.density_max),
                couplersActive: s.film_develop.couplers_active ? 1 : 0,
                positive: s.film_develop.positive ? 1 : 0),
            printExpose: SpectralParamsGPU(
                wavelengths: wavelengths,
                preflash: .init(s.print_expose.preflash),
                exposureScale: Float(s.print_expose.exposure_scale),
                xyzToRGB: matrix_identity_float3x3),
            printAxis: .init(s.print_develop.log_exposure),
            scan: SpectralParamsGPU(
                wavelengths: UInt32(s.scan.base_density.shape[0]),
                preflash: .zero, exposureScale: 1,
                xyzToRGB: .appliedOnLeft(s.scan.xyz_to_rgb)))
        self.manifest = manifest
    }
}

/// Runs a range of spectral stages over a buffer of pixels.
final class SpectralPipeline: @unchecked Sendable {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState

    init(device: MTLDevice, library: MTLLibrary) throws {
        guard let queue = device.makeCommandQueue(),
              let function = library.makeFunction(name: "spectralStages") else {
            throw DevelopError.gpu("missing spectralStages kernel")
        }
        self.device = device
        self.queue = queue
        self.pipeline = try device.makeComputePipelineState(function: function)
    }

    /// - Parameter pixels: RGB (or log E / density) triples, as float4 with w ignored.
    func run(_ stock: SpectralStock, pixels: [SIMD4<Float>], stages: ClosedRange<SpectralStage>) throws -> [SIMD4<Float>] {
        let length = pixels.count * MemoryLayout<SIMD4<Float>>.stride
        guard let input = device.makeBuffer(bytes: pixels, length: length),
              let output = device.makeBuffer(length: length),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { throw DevelopError.gpu("allocation failed") }
        var params = stock.params
        var range = SIMD2<UInt32>(stages.lowerBound.rawValue, stages.upperBound.rawValue)
        var count = UInt32(pixels.count)
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBuffer(output, offset: 0, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<StageParamsGPU>.stride, index: 2)
        for (i, table) in stock.tables.enumerated() { encoder.setBuffer(table, offset: 0, index: 3 + i) }
        encoder.setBytes(&range, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 13)
        encoder.setBytes(&count, length: MemoryLayout<UInt32>.stride, index: 14)
        encoder.dispatchThreads(MTLSize(width: pixels.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(256, pipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw DevelopError.gpu(error.localizedDescription) }
        let result = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: pixels.count)
        return Array(UnsafeBufferPointer(start: result, count: pixels.count))
    }
}

// MARK: Conversions from the manifest's row-major matrices

extension simd_float3x3 {
    /// For y = M · x (M row-major, as NumPy writes it).
    static func appliedOnLeft(_ m: [[Double]]) -> simd_float3x3 {
        simd_float3x3(rows: m.map { SIMD3<Float>($0.map(Float.init)) })
    }
    /// For y = x · M (row vector times M), e.g. coupler inhibition silver @ M.
    static func appliedOnRight(_ m: [[Double]]) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3<Float>(m[0].map(Float.init)),
                                SIMD3<Float>(m[1].map(Float.init)),
                                SIMD3<Float>(m[2].map(Float.init))))
    }
}

extension SIMD3 where Scalar == Float {
    init(_ values: [Double]) { self.init(Float(values[0]), Float(values[1]), Float(values[2])) }
}

extension CurveAxisGPU {
    init(_ axis: SpectralManifest.Axis) {
        self.init(start: Float(axis.start), step: Float(axis.step), count: UInt32(axis.count))
    }
}
