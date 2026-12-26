import Foundation
import Metal

enum CubeLUTError: LocalizedError {
    case missing(String), malformed(String)
    var errorDescription: String? {
        switch self {
        case .missing(let name): "LUT \(name).cube is not in the app bundle."
        case .malformed(let why): "Bad .cube file: \(why)"
        }
    }
}

/// Loads a 3D `.cube` LUT (domain 0–1, red varying fastest) into a 3D Metal texture.
enum CubeLUT {
    /// Loads a `.flut` (compressed half-float, from bake_catalogue.py) or `.cube` file.
    static func loadTexture(url: URL?, device: MTLDevice) throws -> MTLTexture {
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            throw CubeLUTError.missing(url?.lastPathComponent ?? "LUT")
        }
        let data = try Data(contentsOf: url)
        let (size, values) = url.pathExtension == "flut" ? try parseFLUT(data) : try parse(data)
        return try makeTexture(size: size, rgb: values, device: device, label: url.lastPathComponent)
    }

    /// `.flut`: raw-deflate of "FLUT" | u32 size | u32 channels (3) | u32 dtype (1 = float16) | size³×3 values.
    static func parseFLUT(_ compressed: Data) throws -> (size: Int, rgb: [Float]) {
        // Apple's .zlib algorithm is raw DEFLATE (RFC 1951), which is what the baker writes.
        let data = try (compressed as NSData).decompressed(using: .zlib) as Data
        guard data.count >= 16, data.prefix(4) == Data("FLUT".utf8) else { throw CubeLUTError.malformed("not a .flut file") }
        let header = data.withUnsafeBytes { raw in (1...3).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) } }
        let size = Int(UInt32(littleEndian: header[0]))
        guard header[1] == 3, header[2] == 1, size >= 2, data.count == 16 + size * size * size * 3 * 2 else {
            throw CubeLUTError.malformed("unexpected .flut header")
        }
        let rgb = data.dropFirst(16).withUnsafeBytes { raw in
            raw.bindMemory(to: Float16.self).map { Float($0) }
        }
        return (size, rgb)
    }

    /// Returns the cube size and its RGB values in file order.
    ///
    /// Reads numbers straight from the bytes with `strtof`: a 65³ cube has ~275k lines,
    /// and making a Swift String per line is slow, especially in Debug builds.
    static func parse(_ data: Data) throws -> (size: Int, rgb: [Float]) {
        var size = 0
        var rgb: [Float] = []
        var bytes = [CChar](repeating: 0, count: data.count + 1)  // NUL-terminated for strtof
        bytes.withUnsafeMutableBytes { _ = data.copyBytes(to: $0) }

        try bytes.withUnsafeMutableBufferPointer { buffer in
            guard var p = buffer.baseAddress else { return }
            let end = p + data.count
            func isSpace(_ c: CChar) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }

            while p < end {
                while p < end, isSpace(p.pointee) { p += 1 }
                guard p < end else { break }
                let c = UInt8(bitPattern: p.pointee)

                if (c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9")) || c == UInt8(ascii: "-") || c == UInt8(ascii: ".") {
                    // A data row: three floats.
                    for _ in 0..<3 {
                        var next: UnsafeMutablePointer<CChar>?
                        let value = strtof(p, &next)
                        guard let next, next != p else { throw CubeLUTError.malformed("bad number in data row") }
                        rgb.append(value)
                        p = next
                    }
                    continue
                }

                // A comment or keyword line: only these few lines become Strings.
                let lineStart = p
                while p < end, p.pointee != 10 { p += 1 }
                guard c != UInt8(ascii: "#") else { continue }
                let line = String(decoding: UnsafeRawBufferPointer(start: lineStart, count: p - lineStart), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasPrefix("LUT_3D_SIZE") {
                    size = Int(line.split(separator: " ").last ?? "") ?? 0
                    rgb.reserveCapacity(size * size * size * 3)
                } else if line.hasPrefix("LUT_1D_SIZE") {
                    throw CubeLUTError.malformed("1D LUTs are not supported")
                } else if line.hasPrefix("DOMAIN_MIN") || line.hasPrefix("DOMAIN_MAX") {
                    let v = line.split(separator: " ").dropFirst().compactMap { Float($0) }
                    let expected: Float = line.hasPrefix("DOMAIN_MIN") ? 0 : 1
                    guard v.allSatisfy({ $0 == expected }) else { throw CubeLUTError.malformed("domain must be 0–1") }
                }
                // TITLE and other keywords are ignored.
            }
        }
        guard size >= 2, rgb.count == size * size * size * 3 else {
            throw CubeLUTError.malformed("expected \(size)³ entries, found \(rgb.count / 3)")
        }
        return (size, rgb)
    }

    /// x = red, y = green, z = blue, matching .cube's red-fastest order.
    static func makeTexture(size: Int, rgb: [Float], device: MTLDevice, label: String) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float  // filterable on every Apple GPU; plenty for a preview
        descriptor.width = size
        descriptor.height = size
        descriptor.depth = size
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw CubeLUTError.malformed("could not allocate texture")
        }
        texture.label = label

        var rgba = [Float16](repeating: 1, count: size * size * size * 4)
        for i in 0..<(size * size * size) {
            rgba[i * 4 + 0] = Float16(rgb[i * 3 + 0])
            rgba[i * 4 + 1] = Float16(rgb[i * 3 + 1])
            rgba[i * 4 + 2] = Float16(rgb[i * 3 + 2])
        }
        let bytesPerRow = size * 4 * MemoryLayout<Float16>.size
        rgba.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake3D(0, 0, 0, size, size, size),
                            mipmapLevel: 0, slice: 0,
                            withBytes: bytes.baseAddress!,
                            bytesPerRow: bytesPerRow,
                            bytesPerImage: bytesPerRow * size)
        }
        return texture
    }

    /// 2³ identity cube, bound when no film LUT is active.
    static func identity(device: MTLDevice) throws -> MTLTexture {
        var rgb: [Float] = []
        for b in 0..<2 { for g in 0..<2 { for r in 0..<2 { rgb += [Float(r), Float(g), Float(b)] } } }
        return try makeTexture(size: 2, rgb: rgb, device: device, label: "identity")
    }
}

/// Viewfinder LUTs for a set of stocks, keyed by stock id. Textures are immutable once
/// loaded, so the container can cross threads.
struct LUTLibrary: @unchecked Sendable {
    private(set) var textures: [String: MTLTexture] = [:]
    private(set) var failures: [String: String] = [:]

    subscript(stock: Stock) -> MTLTexture? { textures[stock.id] }

    /// Loads the viewfinder LUTs of `stocks` not already loaded, off the main thread,
    /// so switching between rolls in the bag is instant.
    /// `bake` returns an on-device LUT (spectral stocks, matching the capture render); stocks it
    /// returns nil for load their bundled LUT.
    func adding(_ stocks: [Stock], device: MTLDevice,
                bake: @escaping @Sendable (Stock) async -> SendableTexture? = { _ in nil }) async -> LUTLibrary {
        let device = UncheckedDevice(device)
        let missing = stocks.filter { textures[$0.id] == nil }
        guard !missing.isEmpty else { return self }
        let loaded = await Task.detached(priority: .userInitiated) {
            var library = LUTLibrary()
            for stock in missing {
                if let baked = await bake(stock) { library.textures[stock.id] = baked.texture; continue }
                do { library.textures[stock.id] = try CubeLUT.loadTexture(url: stock.viewfinderLUTURL, device: device.value) }
                catch { library.failures[stock.id] = error.localizedDescription }
            }
            return library
        }.value
        var merged = self
        merged.textures.merge(loaded.textures) { _, new in new }
        merged.failures.merge(loaded.failures) { _, new in new }
        return merged
    }

    /// Install one completed look without overwriting other loads that finished meanwhile.
    mutating func install(_ stock: Stock, from prepared: LUTLibrary) {
        guard let texture = prepared[stock] else { return }
        textures[stock.id] = texture
        failures[stock.id] = nil
    }

    /// Drops one stock's texture (its look changed; it will be baked again).
    func removing(_ id: String) -> LUTLibrary {
        var copy = self
        copy.textures[id] = nil
        return copy
    }

    /// Keeps only these stocks' textures (frees LUTs of rolls taken out of the bag).
    func keeping(_ ids: Set<String>) -> LUTLibrary {
        var kept = self
        kept.textures = textures.filter { ids.contains($0.key) }
        return kept
    }

    private struct UncheckedDevice: @unchecked Sendable {
        let value: MTLDevice
        init(_ value: MTLDevice) { self.value = value }
    }
}
