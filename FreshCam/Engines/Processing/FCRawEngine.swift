import Foundation
import CoreImage
import ImageIO

/// Zero-process & linear DNG decoder via Apple `CIRAWFilter`.
/// Used for Zero-Process RAW editing AND as automatic fallback when a lens exposes packed RAW (e.g. btp2).
public final class FCRawEngine: @unchecked Sendable {
    public init() {}

    /// Develops a DNG with zero Apple tone-boost crunch, zero forced sharpening, and linear headroom intact.
    public func developZeroProcess(data: Data, exposureEV: Double = 0.0, lensCorrection: Bool = true) -> CIImage? {
        guard let filter = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else {
            FCLogger.raw.warning("CIRAWFilter failed to open RAW payload (\(data.count) bytes).")
            return nil
        }
        filter.exposure = Float(FCMath.clamp(exposureEV, min: -4.0, max: 4.0))
        filter.boostAmount = 0.0
        filter.boostShadowAmount = 0.0
        filter.luminanceNoiseReductionAmount = 0.0
        filter.colorNoiseReductionAmount = 0.10
        filter.sharpnessAmount = 0.0
        filter.contrastAmount = 0.0
        filter.detailAmount = 0.0
        filter.extendedDynamicRangeAmount = 1.0
        filter.isGamutMappingEnabled = true
        filter.isLensCorrectionEnabled = lensCorrection
        filter.isDraftModeEnabled = false
        return filter.outputImage
    }

    public func developZeroProcess(url: URL, exposureEV: Double = 0.0, lensCorrection: Bool = true) -> CIImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return developZeroProcess(data: data, exposureEV: exposureEV, lensCorrection: lensCorrection)
    }

    public static func exposureProduct(from metadata: [String: Any]) -> Double? {
        guard let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let shutter = (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue,
              let isoArr = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber],
              let iso = isoArr.first?.doubleValue,
              shutter.isFinite, iso.isFinite, shutter > 0, iso > 0 else {
            return nil
        }
        return shutter * iso
    }
}
