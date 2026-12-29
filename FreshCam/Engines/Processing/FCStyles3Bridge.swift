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

/// Hybrid Apple Adaptive HDR + Depth/Mattes + iOS 27 Styles 3 (`StylePortCore` / Shalielie) Exporter.
/// 1. Uses Core Image `heifRepresentation` with `.hdrImage` (iOS 18+ ISO 21496-1 Adaptive HDR Gain Map),
///    `.avDepthData`, `.avPortraitEffectsMatte`, and `.avSemanticSegmentationMattes` in a single native HEIC pass.
/// 2. When `StylePortCore` is bundled (`-DHAS_STYLE_PORT_CORE`), patches the HEIC ISO-BMFF graph in-place
///    so iOS 27 Photos unlocks native Styles 3 controls (Soft Skin, Glow, Film, Grain) without re-encoding!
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
        // Normalize EXIF orientation to 1 because CI pipeline pixels are already upright
        var cleanMeta = metadata
        cleanMeta[kCGImagePropertyOrientation as String] = 1
        var tiff = (cleanMeta[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        cleanMeta[kCGImagePropertyTIFFDictionary as String] = tiff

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
            } else {
                let portOptions = StylePortOptions(
                    analyzePhoto: true,
                    texture: true,
                    livePhoto: false,
                    sdr: true,
                    converted: (elig == .unsupported),
                    detectPeople: true
                )
                if let patched = try? porter.patch(heicData, options: portOptions) {
                    heicData = patched.data
                    styles3Applied = true
                    status += " + Styles 3 (\(patched.report.mode.rawValue))"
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
}
