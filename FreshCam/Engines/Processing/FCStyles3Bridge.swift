import Foundation
import CoreImage
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

public struct FCExportedHEIC: Sendable {
    public let data: Data
    public let hasAdaptiveHDRGainMap: Bool
    public let hasPortraitDepth: Bool
    public let hasStyles3: Bool
    public let statusNote: String
}

public struct FCPreservedPortraitAux: @unchecked Sendable {
    public let depth: AVDepthData?
    public let portraitMatte: AVPortraitEffectsMatte?
    public let metadata: [String: Any]

    public static let empty = FCPreservedPortraitAux(depth: nil, portraitMatte: nil, metadata: [:])
}

public final class FCStyles3Bridge: @unchecked Sendable {
    private let renderer: FCMetalRenderer

    public init(renderer: FCMetalRenderer) {
        self.renderer = renderer
    }

    public func encodeHybridHEIC(
        sdrBaseImage: CIImage,
        linearHDRImage: CIImage?,
        metadata: [String: Any] = [:],
        depthData: AVDepthData? = nil,
        portraitEffectsMatte: AVPortraitEffectsMatte? = nil,
        semanticMattes: [AVSemanticSegmentationMatte] = [],
        embedAdaptiveHDRGainMap: Bool = true,
        unlockStyles3: Bool = true
    ) -> FCExportedHEIC? {
        var cleanMeta = metadata
        cleanMeta[kCGImagePropertyOrientation as String] = 1
        var tiff = (cleanMeta[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        if tiff[kCGImagePropertyTIFFMake as String] == nil { tiff[kCGImagePropertyTIFFMake as String] = "Apple" }
        if tiff[kCGImagePropertyTIFFModel as String] == nil { tiff[kCGImagePropertyTIFFModel as String] = "iPhone" }
        cleanMeta[kCGImagePropertyTIFFDictionary as String] = tiff

        var exif = (cleanMeta[kCGImagePropertyExifDictionary as String] as? [String: Any]) ?? [:]
        if exif[kCGImagePropertyExifDateTimeOriginal as String] == nil {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
            exif[kCGImagePropertyExifDateTimeOriginal as String] = fmt.string(from: Date())
        }
        cleanMeta[kCGImagePropertyExifDictionary as String] = exif

        let taggedSDR = sdrBaseImage.settingProperties(cleanMeta)

        var options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.94,
            CIImageRepresentationOption(rawValue: kCGImageDestinationEmbedThumbnail as String): true
        ]

        var embeddedHDR = false
        if embedAdaptiveHDRGainMap, let hdr = linearHDRImage {
            options[.hdrImage] = hdr.cropped(to: taggedSDR.extent)
            embeddedHDR = true
        }
        var embeddedDepth = false
        if let depthData {
            options[.avDepthData] = depthData
            embeddedDepth = true
        }
        if let portraitEffectsMatte {
            options[.avPortraitEffectsMatte] = portraitEffectsMatte
        }
        if !semanticMattes.isEmpty {
            options[.avSemanticSegmentationMattes] = semanticMattes
        }

        guard var heicData = renderer.ciContext.heifRepresentation(
            of: taggedSDR,
            format: .RGBA8,
            colorSpace: renderer.displayColorSpace,
            options: options
        ) else {
            return nil
        }

        var styles3Applied = false
        var status = embeddedHDR ? "Adaptive HDR HEIC" : "Display P3 HEIC"
        if embeddedDepth { status += " + Depth" }

        #if HAS_STYLE_PORT_CORE
        if unlockStyles3 {
            let porter = StylePorter()
            let elig = StylePorter.eligibility(of: heicData, allowSDR: true)
            if elig == .alreadyStyled {
                styles3Applied = true
                status += " + Styles 3"
            } else if elig != .unsupported {
                let directOpts = StylePortOptions(
                    analyzePhoto: true, texture: true, livePhoto: false,
                    sdr: true, converted: false, detectPeople: true
                )
                if let patched = try? porter.patch(heicData, options: directOpts) {
                    heicData = patched.data
                    styles3Applied = true
                    status += " + Styles 3 (\(patched.report.mode.rawValue))"
                }
            }

            if !styles3Applied && !embeddedDepth {
                if let tiledHEIC = try? RasterImport.convertedForPort(heicData, captureDate: Date(), allowSDR: true) {
                    let convOpts = StylePortOptions(
                        analyzePhoto: true, texture: true, livePhoto: false,
                        sdr: true, converted: true, detectPeople: true
                    )
                    if let patched = try? porter.patch(tiledHEIC, options: convOpts) {
                        heicData = patched.data
                        embeddedHDR = false
                        styles3Applied = true
                        status = "Styles 3 HEIC (Soft Skin/Texture)"
                    }
                }
            }
        }
        #endif

        return FCExportedHEIC(
            data: heicData,
            hasAdaptiveHDRGainMap: embeddedHDR,
            hasPortraitDepth: embeddedDepth,
            hasStyles3: styles3Applied,
            statusNote: status
        )
    }

    public static func readPreservedPortraitAux(from heicURL: URL, loadDepth: Bool) -> FCPreservedPortraitAux {
        guard let src = CGImageSourceCreateWithURL(heicURL as CFURL, nil) else { return .empty }
        let meta = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]) ?? [:]
        guard loadDepth else {
            return FCPreservedPortraitAux(depth: nil, portraitMatte: nil, metadata: meta)
        }
        var depth: AVDepthData? = nil
        if let dispDict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeDisparity) as? [AnyHashable: Any] {
            depth = try? AVDepthData(fromDictionaryRepresentation: dispDict)
        } else if let depthDict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeDepth) as? [AnyHashable: Any] {
            depth = try? AVDepthData(fromDictionaryRepresentation: depthDict)
        }
        var matte: AVPortraitEffectsMatte? = nil
        if let matteDict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypePortraitEffectsMatte) as? [AnyHashable: Any] {
            matte = try? AVPortraitEffectsMatte(fromDictionaryRepresentation: matteDict)
        }
        return FCPreservedPortraitAux(depth: depth, portraitMatte: matte, metadata: meta)
    }
}
