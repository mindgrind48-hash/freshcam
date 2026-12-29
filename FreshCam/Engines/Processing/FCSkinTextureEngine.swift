import Foundation
import CoreImage
import Vision

public struct FCPeopleMasks: @unchecked Sendable {
    public let skinMask: CIImage?
    public let personMask: CIImage?
    public let hairMask: CIImage?
}

/// Vision + Hardware Semantic Matte segmentation & pore-preserving frequency-separated skin engine.
/// Protects eyes, eyebrows, eyelashes, lips, and hair strands from smoothing!
public final class FCSkinTextureEngine: @unchecked Sendable {
    private let renderer: FCMetalRenderer

    public init(renderer: FCMetalRenderer) {
        self.renderer = renderer
    }

    /// Generates high-accuracy person & skin masks directly on the FINAL merged image
    /// (zero hand-shake misalignment between mask and Night Sight / HDR+ burst!).
    public func generateMasks(
        for image: CIImage,
        hardwareSkinMatte: CIImage? = nil,
        hardwareHairMatte: CIImage? = nil,
        hardwarePortraitMatte: CIImage? = nil,
        requirePersonMask: Bool
    ) -> FCPeopleMasks {
        let extent = image.extent
        var personMask = hardwarePortraitMatte.map { renderer.alignMask($0, to: extent) }
        let hairMask = hardwareHairMatte.map { renderer.alignMask($0, to: extent) }
        var skinMask = hardwareSkinMatte.map { renderer.alignMask($0, to: extent) }

        guard let cg = renderer.renderToCGImage(image) else {
            return FCPeopleMasks(skinMask: skinMask, personMask: personMask, hairMask: hairMask)
        }

        if requirePersonMask && personMask == nil {
            let segReq = VNGeneratePersonSegmentationRequest()
            segReq.qualityLevel = .accurate
            segReq.outputPixelFormat = kCVPixelFormatType_OneComponent8
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            if (try? handler.perform([segReq])) != nil,
               let pb = segReq.results?.first?.pixelBuffer {
                personMask = renderer.alignMask(CIImage(cvPixelBuffer: pb), to: extent)
            }
        }

        // Build landmark-protected face skin mask (carves out eyes, eyebrows, lips!)
        let faceMask = buildFaceSkinMask(cgImage: cg, extent: extent)
        if let existingSkin = skinMask, let faceMask {
            // Combine hardware semantic skin matte with landmark eye/lip exclusions
            if let mult = CIFilter(name: "CIMultiplyCompositing") {
                mult.setValue(faceMask, forKey: kCIInputImageKey)
                mult.setValue(existingSkin, forKey: kCIInputBackgroundImageKey)
                skinMask = mult.outputImage?.cropped(to: extent) ?? existingSkin
            }
        } else if skinMask == nil {
            skinMask = faceMask ?? personMask
        }

        // Exclude hair strands strictly from skin smoothing
        if let sm = skinMask, let hm = hairMask,
           let inv = CIFilter(name: "CIColorInvert"),
           let blend = CIFilter(name: "CIBlendWithMask") {
            inv.setValue(hm, forKey: kCIInputImageKey)
            if let keepNonHair = inv.outputImage {
                blend.setValue(sm, forKey: kCIInputImageKey)
                blend.setValue(CIImage(color: .black).cropped(to: extent), forKey: kCIInputBackgroundImageKey)
                blend.setValue(keepNonHair, forKey: kCIInputMaskImageKey)
                skinMask = blend.outputImage?.cropped(to: extent) ?? sm
            }
        }

        return FCPeopleMasks(skinMask: skinMask, personMask: personMask, hairMask: hairMask)
    }

    public func applySkinAndTexture(
        _ image: CIImage,
        recipe: FCEditRecipe,
        masks: FCPeopleMasks
    ) -> CIImage {
        var out = image
        if recipe.hasBeautyActive, let sm = masks.skinMask {
            out = renderer.applySkinSmoothing(
                out,
                skinMask: sm,
                smoothStrength: Float(recipe.skinSmoothing),
                microTexture: Float(recipe.microTexture),
                redness: Float(recipe.rednessEvening)
            )
        }
        if recipe.filmGrain > 0.005 || recipe.skinGlow > 0.005 {
            out = renderer.applyGrainAndGlow(
                out,
                grain: Float(recipe.filmGrain),
                glow: Float(recipe.faceSmoothingEnabled ? recipe.skinGlow : 0.0)
            )
        }
        return out
    }

    private func buildFaceSkinMask(cgImage: CGImage, extent: CGRect) -> CIImage? {
        let req = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([req])) != nil,
              let faces = req.results, !faces.isEmpty else {
            return nil
        }

        let maskW = min(Int(extent.width), 512)
        let maskH = max(1, Int(Double(maskW) * Double(extent.height / max(extent.width, 1))))
        guard let ctx = CGContext(
            data: nil,
            width: maskW,
            height: maskH,
            bitsPerComponent: 8,
            bytesPerRow: maskW,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: maskW, height: maskH))

        for face in faces {
            let bb = face.boundingBox
            let rect = CGRect(
                x: bb.minX * CGFloat(maskW),
                y: bb.minY * CGFloat(maskH),
                width: bb.width * CGFloat(maskW),
                height: bb.height * CGFloat(maskH)
            )
            // White oval for face skin
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fillEllipse(in: rect.insetBy(dx: rect.width * 0.06, dy: rect.height * 0.03))

            // Carve out eyes, eyebrows, and lips in black so eyelashes/irises stay 100% crisp!
            if let lm = face.landmarks {
                ctx.setFillColor(gray: 0.0, alpha: 1.0)
                let protected: [VNFaceLandmarkRegion2D?] = [
                    lm.leftEye, lm.rightEye, lm.leftEyebrow, lm.rightEyebrow, lm.outerLips
                ]
                for region in protected.compactMap({ $0 }) {
                    let pts = region.normalizedPoints
                    guard pts.count >= 3 else { continue }
                    let path = CGMutablePath()
                    for (idx, pt) in pts.enumerated() {
                        let px = (bb.minX + pt.x * bb.width) * CGFloat(maskW)
                        let py = (bb.minY + pt.y * bb.height) * CGFloat(maskH)
                        if idx == 0 { path.move(to: CGPoint(x: px, y: py)) }
                        else { path.addLine(to: CGPoint(x: px, y: py)) }
                    }
                    path.closeSubpath()
                    ctx.addPath(path)
                    ctx.fillPath()
                }
            }
        }

        guard let maskCG = ctx.makeImage() else { return nil }
        var ciMask = CIImage(cgImage: maskCG)
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(ciMask.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(4.5, forKey: kCIInputRadiusKey)
            if let b = blur.outputImage {
                ciMask = b.cropped(to: ciMask.extent)
            }
        }
        return renderer.alignMask(ciMask, to: extent)
    }
}
