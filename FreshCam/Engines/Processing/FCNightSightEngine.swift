import Foundation
import CoreImage

public struct FCNightSightOutput: @unchecked Sendable {
    public let linearHDRImage: CIImage
    public let usedBayerMosaic: Bool
    public let frameCount: Int
    public let summary: String
}

/// GCam-inspired Night Sight processing engine:
/// 1. Merges 3..12 low-light frames (12MP Bayer RAW on back cameras; +2.5/+3.5 EV bias RGB16 on Front TrueDepth).
/// 2. Applies adaptive scene-luminance gain + black-floor-protected shadow lift + highlight rolloff.
/// 3. Runs luminance-preserving edge-aware chroma denoising so dark shadows stay clean without smearing detail.
public final class FCNightSightEngine: @unchecked Sendable {
    private let renderer: FCMetalRenderer
    private let hdrEngine: FCHDRFusionEngine

    public init(renderer: FCMetalRenderer, hdrEngine: FCHDRFusionEngine) {
        self.renderer = renderer
        self.hdrEngine = hdrEngine
    }

    public func processNightBurst(
        frames: [FCCapturedFrame],
        isFrontCamera: Bool
    ) -> FCNightSightOutput? {
        guard let merged = hdrEngine.mergeBurst(frames: frames, hdrMode: .hdrEnhanced, exposureBoost: 1.0) else {
            return nil
        }

        // Front camera gets a stronger adaptive digital boost to overcome iOS 27 TrueDepth custom-exposure lock
        let boostMult: Float = isFrontCamera ? 1.38 : 1.15
        let brightened = renderer.applyNightSightBoost(merged.linearHDRImage, boostMultiplier: boostMult)
        let denoised = renderer.applyChromaDenoise(brightened, strength: isFrontCamera ? 0.72 : 0.60)
        let modeTag = merged.usedBayerMosaic ? "Night Sight RAW" : (isFrontCamera ? "Night Sight Front" : "Night Sight")
        return FCNightSightOutput(
            linearHDRImage: denoised,
            usedBayerMosaic: merged.usedBayerMosaic,
            frameCount: merged.mergedFrameCount,
            summary: "\(modeTag) (\(merged.mergedFrameCount)f)"
        )
    }
}
