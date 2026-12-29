import Foundation
import CoreVideo
import ImageIO
import simd

public enum FCBayerCFAPattern: UInt32, Codable, Sendable {
    case rggb = 0
    case bggr = 1
    case grbg = 2
    case gbrg = 3

    public func colour(atX x: Int, y: Int) -> Int {
        let px = x & 1
        let py = y & 1
        switch self {
        case .rggb:
            if py == 0 { return px == 0 ? 0 : 1 }
            return px == 0 ? 1 : 2
        case .bggr:
            if py == 0 { return px == 0 ? 2 : 1 }
            return px == 0 ? 1 : 0
        case .grbg:
            if py == 0 { return px == 0 ? 1 : 0 }
            return px == 0 ? 2 : 1
        case .gbrg:
            if py == 0 { return px == 0 ? 1 : 2 }
            return px == 0 ? 0 : 1
        }
    }
}

public struct FCBayerRAWBuffer: Sendable {
    public let pixelFormatType: UInt32
    public let pattern: FCBayerCFAPattern
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let bytes: Data

    public init(
        pixelFormatType: UInt32,
        pattern: FCBayerCFAPattern,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bytes: Data
    ) {
        self.pixelFormatType = pixelFormatType
        self.pattern = pattern
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bytes = bytes
    }

    public static func copy(from pixelBuffer: CVPixelBuffer?) -> FCBayerRAWBuffer? {
        guard let pixelBuffer else { return nil }
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let pattern: FCBayerCFAPattern
        switch format {
        case kCVPixelFormatType_14Bayer_RGGB: pattern = .rggb
        case kCVPixelFormatType_14Bayer_BGGR: pattern = .bggr
        case kCVPixelFormatType_14Bayer_GRBG: pattern = .grbg
        case kCVPixelFormatType_14Bayer_GBRG: pattern = .gbrg
        default: return nil
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 1, height > 1,
              width <= Int.max / 2,
              rowBytes >= width * 2,
              height <= Int.max / max(rowBytes, 1) else {
            return nil
        }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let owned = Data(bytes: base, count: rowBytes * height)
        return FCBayerRAWBuffer(
            pixelFormatType: UInt32(format),
            pattern: pattern,
            width: width,
            height: height,
            bytesPerRow: rowBytes,
            bytes: owned
        )
    }

    public func sample14(x: Int, y: Int) -> UInt16 {
        let sx = FCMath.clamp(x, min: 0, max: width - 1)
        let sy = FCMath.clamp(y, min: 0, max: height - 1)
        let off = sy * bytesPerRow + sx * 2
        guard off >= 0, off + 1 < bytes.count else { return 0 }
        return bytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            return (UInt16(p[off]) | (UInt16(p[off + 1]) << 8)) & 0x3FFF
        }
    }
}

/// Complete DNG calibration reader walking BOTH ImageIO metadata AND raw TIFF IFD0/SubIFDs (0x014A).
/// Prevents missing BlackLevel/WhiteLevel (the #1 cause of pink/magenta RAW photos on iPhone).
public struct FCBayerRAWCalibration: Sendable, Equatable {
    public var blackLevelByColor: SIMD3<Float>
    public var whiteLevelByColor: SIMD3<Float>
    public var whiteBalanceGains: SIMD3<Float>
    public var cameraToDisplayP3: [Float]
    public var hasValidColorMatrix: Bool

    public init(
        blackLevelByColor: SIMD3<Float> = SIMD3<Float>(repeating: 512),
        whiteLevelByColor: SIMD3<Float> = SIMD3<Float>(repeating: 16_383),
        whiteBalanceGains: SIMD3<Float> = SIMD3<Float>(1, 1, 1),
        cameraToDisplayP3: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1],
        hasValidColorMatrix: Bool = false
    ) {
        self.blackLevelByColor = blackLevelByColor
        self.whiteLevelByColor = whiteLevelByColor
        self.whiteBalanceGains = whiteBalanceGains
        self.cameraToDisplayP3 = cameraToDisplayP3
        self.hasValidColorMatrix = hasValidColorMatrix
    }

    public static func channelLevels(from values: [Float], pattern: FCBayerCFAPattern, fallback: Float) -> SIMD3<Float> {
        guard !values.isEmpty else { return SIMD3<Float>(repeating: fallback) }
        guard values.count >= 4 else {
            let v = values[0].isFinite ? values[0] : fallback
            return SIMD3<Float>(repeating: v)
        }
        var sums = SIMD3<Float>(repeating: 0)
        var counts = SIMD3<Float>(repeating: 0)
        let coords = [(0, 0), (1, 0), (0, 1), (1, 1)]
        for i in 0..<4 {
            let v = values[i].isFinite ? values[i] : fallback
            switch pattern.colour(atX: coords[i].0, y: coords[i].1) {
            case 0: sums.x += v; counts.x += 1
            case 1: sums.y += v; counts.y += 1
            default: sums.z += v; counts.z += 1
            }
        }
        return SIMD3<Float>(
            counts.x > 0 ? sums.x / counts.x : fallback,
            counts.y > 0 ? sums.y / counts.y : fallback,
            counts.z > 0 ? sums.z / counts.z : fallback
        )
    }

    public static func read(from dngData: Data?, cfaPattern: FCBayerCFAPattern) -> FCBayerRAWCalibration {
        guard let dngData else { return FCBayerRAWCalibration() }

        var dngDict: [String: Any] = [:]
        if let src = CGImageSourceCreateWithData(dngData as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
            dngDict = (props[kCGImagePropertyDNGDictionary as String] as? [String: Any]) ?? props
        }

        func imageIONumbers(_ key: CFString) -> [Float] {
            let v = dngDict[key as String]
            if let arr = v as? [NSNumber] { return arr.map(\.floatValue) }
            if let num = v as? NSNumber { return [num.floatValue] }
            return []
        }

        let sub = parseDNGSubIFDTags(from: dngData)
        let blackVals = !imageIONumbers(kCGImagePropertyDNGBlackLevel).isEmpty ? imageIONumbers(kCGImagePropertyDNGBlackLevel) : sub.blackLevel
        let whiteVals = !imageIONumbers(kCGImagePropertyDNGWhiteLevel).isEmpty ? imageIONumbers(kCGImagePropertyDNGWhiteLevel) : sub.whiteLevel
        let neutral = !imageIONumbers(kCGImagePropertyDNGAsShotNeutral).isEmpty ? imageIONumbers(kCGImagePropertyDNGAsShotNeutral) : sub.asShotNeutral
        let cm1 = !imageIONumbers(kCGImagePropertyDNGColorMatrix1).isEmpty ? imageIONumbers(kCGImagePropertyDNGColorMatrix1) : sub.colorMatrix1
        let cm2 = !imageIONumbers(kCGImagePropertyDNGColorMatrix2).isEmpty ? imageIONumbers(kCGImagePropertyDNGColorMatrix2) : sub.colorMatrix2
        let fm1 = !imageIONumbers(kCGImagePropertyDNGForwardMatrix1).isEmpty ? imageIONumbers(kCGImagePropertyDNGForwardMatrix1) : sub.forwardMatrix1
        let fm2 = !imageIONumbers(kCGImagePropertyDNGForwardMatrix2).isEmpty ? imageIONumbers(kCGImagePropertyDNGForwardMatrix2) : sub.forwardMatrix2
        let ill1 = imageIONumbers(kCGImagePropertyDNGCalibrationIlluminant1).first ?? sub.illuminant1 ?? 0
        let ill2 = imageIONumbers(kCGImagePropertyDNGCalibrationIlluminant2).first ?? sub.illuminant2 ?? 0

        let blackByColor = channelLevels(from: blackVals, pattern: cfaPattern, fallback: 0)
        let whiteByColor = channelLevels(from: whiteVals, pattern: cfaPattern, fallback: 16_383)

        var gains = SIMD3<Float>(1, 1, 1)
        if neutral.count >= 3, neutral[0] > 0, neutral[1] > 0, neutral[2] > 0 {
            let inv = SIMD3<Float>(1 / neutral[0], 1 / neutral[1], 1 / neutral[2])
            let g = max(inv.y, 1e-4)
            gains = SIMD3<Float>(
                FCMath.clamp(inv.x / g, min: 0.3, max: 6.0),
                1.0,
                FCMath.clamp(inv.z / g, min: 0.3, max: 6.0)
            )
        }

        let refCM = cm1.count >= 9 ? Array(cm1.prefix(9)) : cm2
        let estTemp = estimateKelvin(colorMatrix: refCM, asShotNeutral: neutral)
        let colorMatrix = interpolateMired(m1: cm1, ill1: ill1, m2: cm2, ill2: ill2, kelvin: estTemp)
        let forwardMatrix = interpolateMired(m1: fm1, ill1: ill1, m2: fm2, ill2: ill2, kelvin: estTemp)

        let cameraToXYZD50: [Float]?
        if forwardMatrix.count >= 9 {
            cameraToXYZD50 = Array(forwardMatrix.prefix(9))
        } else if colorMatrix.count >= 9, let inv = invert3x3(Array(colorMatrix.prefix(9))) {
            // Normalize white-balanced [1,1,1] to exact D50 white so zero pink/magenta tint occurs.
            cameraToXYZD50 = normalizeRowsToD50White(inv)
        } else {
            cameraToXYZD50 = nil
        }

        var cameraToP3: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        var valid = false
        if let toXYZ = cameraToXYZD50 {
            let d50ToD65: [Float] = [
                 0.9555766, -0.0230393,  0.0631636,
                -0.0282895,  1.0099416,  0.0210077,
                 0.0122982, -0.0204830,  1.3299098
            ]
            let xyzD65ToP3: [Float] = [
                 2.49349691, -0.93138362, -0.40271078,
                -0.82948897,  1.76266406,  0.02362469,
                 0.03584583, -0.07617239,  0.95688452
            ]
            let mat = multiply3x3(multiply3x3(xyzD65ToP3, d50ToD65), toXYZ)
            if mat.allSatisfy({ $0.isFinite && abs($0) < 16.0 }) {
                cameraToP3 = mat
                valid = true
            }
        }

        return FCBayerRAWCalibration(
            blackLevelByColor: blackByColor,
            whiteLevelByColor: whiteByColor,
            whiteBalanceGains: gains,
            cameraToDisplayP3: cameraToP3,
            hasValidColorMatrix: valid
        )
    }

    public static func normalizeRowsToD50White(_ m: [Float]) -> [Float] {
        guard m.count == 9 else { return m }
        let d50: [Float] = [0.96422, 1.00000, 0.82521]
        var out = m
        for r in 0..<3 {
            let sum = m[r * 3] + m[r * 3 + 1] + m[r * 3 + 2]
            guard sum.isFinite, abs(sum) > 1e-5 else { return m }
            let s = d50[r] / sum
            out[r * 3] *= s
            out[r * 3 + 1] *= s
            out[r * 3 + 2] *= s
        }
        return out
    }

    private struct SubIFDTags {
        var blackLevel: [Float] = []
        var whiteLevel: [Float] = []
        var asShotNeutral: [Float] = []
        var colorMatrix1: [Float] = []
        var colorMatrix2: [Float] = []
        var forwardMatrix1: [Float] = []
        var forwardMatrix2: [Float] = []
        var illuminant1: Float? = nil
        var illuminant2: Float? = nil
    }

    private static func parseDNGSubIFDTags(from data: Data) -> SubIFDTags {
        var res = SubIFDTags()
        guard data.count >= 8 else { return res }
        let le: Bool
        if data[0] == 0x49 && data[1] == 0x49 { le = true }
        else if data[0] == 0x4D && data[1] == 0x4D { le = false }
        else { return res }

        func u16(_ o: Int) -> UInt16? {
            guard o >= 0, o + 2 <= data.count else { return nil }
            let a = UInt16(data[o]), b = UInt16(data[o + 1])
            return le ? (a | (b << 8)) : ((a << 8) | b)
        }
        func u32(_ o: Int) -> UInt32? {
            guard o >= 0, o + 4 <= data.count else { return nil }
            let a = UInt32(data[o]), b = UInt32(data[o + 1]), c = UInt32(data[o + 2]), d = UInt32(data[o + 3])
            return le ? (a | (b << 8) | (c << 16) | (d << 24)) : ((a << 24) | (b << 16) | (c << 8) | d)
        }
        func readFloats(type: UInt16, count: Int, valOff: Int) -> [Float] {
            guard count > 0, count <= 16 else { return [] }
            let unit: Int
            switch type {
            case 3: unit = 2
            case 4, 13, 11: unit = 4
            case 5, 10, 12: unit = 8
            default: return []
            }
            let total = count * unit
            let base: Int
            if total <= 4 { base = valOff }
            else {
                guard let ptr = u32(valOff) else { return [] }
                base = Int(ptr)
            }
            guard base >= 0, base + total <= data.count else { return [] }
            var vals: [Float] = []
            vals.reserveCapacity(count)
            for i in 0..<count {
                let o = base + i * unit
                switch type {
                case 3: if let v = u16(o) { vals.append(Float(v)) }
                case 4, 13: if let v = u32(o) { vals.append(Float(v)) }
                case 5:
                    if let n = u32(o), let d = u32(o + 4), d != 0 { vals.append(Float(Double(n) / Double(d))) }
                case 10:
                    if let n = u32(o), let d = u32(o + 4) {
                        let sn = Int32(bitPattern: n), sd = Int32(bitPattern: d)
                        if sd != 0 { vals.append(Float(Double(sn) / Double(sd))) }
                    }
                case 11:
                    if let bits = u32(o) { vals.append(Float(bitPattern: bits)) }
                case 12:
                    if let a = u32(o), let b = u32(o + 4) {
                        let bits = le ? (UInt64(a) | (UInt64(b) << 32)) : ((UInt64(a) << 32) | UInt64(b))
                        vals.append(Float(Double(bitPattern: bits)))
                    }
                default: break
                }
            }
            return vals
        }

        guard let first = u32(4) else { return res }
        var queue = [Int(first)]
        var visited = Set<Int>()
        var steps = 0
        while let ifd = queue.first, steps < 16 {
            queue.removeFirst()
            steps += 1
            guard !visited.contains(ifd), let nEntries = u16(ifd) else { continue }
            visited.insert(ifd)
            let count = min(Int(nEntries), 256)
            for i in 0..<count {
                let eo = ifd + 2 + i * 12
                guard let tag = u16(eo), let type = u16(eo + 2), let cnt = u32(eo + 4) else { break }
                let vo = eo + 8
                switch tag {
                case 0x014A:
                    for off in readFloats(type: type, count: Int(cnt), valOff: vo) {
                        let io = Int(off)
                        if io > 0 && io < data.count && !visited.contains(io) { queue.append(io) }
                    }
                case 0xC61A:
                    let v = readFloats(type: type, count: Int(cnt), valOff: vo)
                    if !v.isEmpty { res.blackLevel = v }
                case 0xC61D:
                    let v = readFloats(type: type, count: Int(cnt), valOff: vo)
                    if !v.isEmpty { res.whiteLevel = v }
                case 0xC628:
                    let v = readFloats(type: type, count: Int(cnt), valOff: vo)
                    if v.count >= 3 && res.asShotNeutral.isEmpty { res.asShotNeutral = v }
                case 0xC621:
                    let v = readFloats(type: type, count: Int(cnt), valOff: vo)
                    if v.count >= 9 && res.colorMatrix1.isEmpty { res.colorMatrix1 = v }
                case 0xC622:
                    let v = readFloats(type: type, count: Int(cnt), valOff: vo)
                    if v.count >= 9 && res.colorMatrix2.isEmpty { res.colorMatrix2 = v }
                case 0xC714:
                    let v = readFloats(type: type, count: Int(cnt), valOff: vo)
                    if v.count >= 9 && res.forwardMatrix1.isEmpty { res.forwardMatrix1 = v }
                case 0xC715:
                    let v = readFloats(type: type, count: Int(cnt), valOff: vo)
                    if v.count >= 9 && res.forwardMatrix2.isEmpty { res.forwardMatrix2 = v }
                case 0xC65A:
                    if let f = readFloats(type: type, count: Int(cnt), valOff: vo).first, res.illuminant1 == nil { res.illuminant1 = f }
                case 0xC65B:
                    if let f = readFloats(type: type, count: Int(cnt), valOff: vo).first, res.illuminant2 == nil { res.illuminant2 = f }
                default: break
                }
            }
            if let next = u32(ifd + 2 + Int(nEntries) * 12), next > 0, Int(next) < data.count {
                queue.append(Int(next))
            }
        }
        return res
    }

    private static func interpolateMired(m1: [Float], ill1: Float, m2: [Float], ill2: Float, kelvin: Float?) -> [Float] {
        let a = m1.count >= 9 ? Array(m1.prefix(9)) : nil
        let b = m2.count >= 9 ? Array(m2.prefix(9)) : nil
        guard let a else { return b ?? [] }
        guard let b, let k = kelvin, k.isFinite,
              let t1 = illuminantKelvin(ill1), let t2 = illuminantKelvin(ill2) else { return a }
        let mired1 = 1.0 / t1
        let mired2 = 1.0 / t2
        let denom = mired2 - mired1
        guard abs(denom) > 1e-8 else { return a }
        let w = FCMath.clamp((1.0 / max(k, 1.0) - mired1) / denom, min: 0.0, max: 1.0)
        return zip(a, b).map { $0 + ($1 - $0) * w }
    }

    private static func illuminantKelvin(_ code: Float) -> Float? {
        switch Int(code.rounded()) {
        case 1, 4, 9: return 5500
        case 2, 14: return 4150
        case 3, 17: return 2856
        case 10, 12, 21: return 6504
        case 11, 22: return 7504
        case 13, 23: return 5003
        case 16, 24: return 3200
        case 18: return 4874
        case 19: return 6774
        case 20: return 5503
        default: return nil
        }
    }

    private static func estimateKelvin(colorMatrix: [Float], asShotNeutral: [Float]) -> Float? {
        guard colorMatrix.count == 9, asShotNeutral.count >= 3,
              let inv = invert3x3(colorMatrix) else { return nil }
        let x = inv[0] * asShotNeutral[0] + inv[1] * asShotNeutral[1] + inv[2] * asShotNeutral[2]
        let y = inv[3] * asShotNeutral[0] + inv[4] * asShotNeutral[1] + inv[5] * asShotNeutral[2]
        let z = inv[6] * asShotNeutral[0] + inv[7] * asShotNeutral[1] + inv[8] * asShotNeutral[2]
        let sum = x + y + z
        guard sum.isFinite, sum > 0 else { return nil }
        let cx = x / sum, cy = y / sum
        let denom = 0.1858 - cy
        guard abs(denom) > 1e-5 else { return nil }
        let n = (cx - 0.3320) / denom
        let temp = -449 * n * n * n + 3525 * n * n - 6823.3 * n + 5520.33
        return (temp.isFinite && temp >= 1500 && temp <= 25000) ? temp : nil
    }

    private static func invert3x3(_ m: [Float]) -> [Float]? {
        guard m.count == 9 else { return nil }
        let a = m[0], b = m[1], c = m[2]
        let d = m[3], e = m[4], f = m[5]
        let g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard det.isFinite, abs(det) > 1e-8 else { return nil }
        let s = 1.0 / det
        return [
            (e * i - f * h) * s, (c * h - b * i) * s, (b * f - c * e) * s,
            (f * g - d * i) * s, (a * i - c * g) * s, (c * d - a * f) * s,
            (d * h - e * g) * s, (b * g - a * h) * s, (a * e - b * d) * s
        ]
    }

    private static func multiply3x3(_ a: [Float], _ b: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                out[r * 3 + c] = a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c]
            }
        }
        return out
    }
}
