import Foundation
import CoreImage
import AVFoundation

/// DSLR & ZEISS-inspired Optical Portrait Engine:
/// - Uses Apple's real `CIDepthBlurEffect` when hardware disparity (`AVDepthData`) is aligned with the photo.
/// - Uses Metal RGB-guided premultiplied `fcPortraitOpticalBokeh` (Circular / ZEISS Biotar / ZEISS Sonnar)
///   for merged Night Sight + Portrait and custom bokeh rendering — eliminating hair/shoulder edge halos!
public final class FCPortraitEngine: @unchecked Sendable {
    private let renderer: FCMetalRenderer

    public init(renderer: FCMetalRenderer) {
        self.renderer = renderer
    }

    public func applyPortrait(
        _ image: CIImage,
        recipe: FCEditRecipe,
        depthData: AVDepthData? = nil,
        personMask: CIImage? = nil,
        hairMask: CIImage? = nil,
        preferOpticalMetalBokeh: Bool = false
    ) -> CIImage {
        guard recipe.portraitEnabled else { return image }
        let extent = image.extent

        // Compute optical blur radius from simulated aperture (f/1.4 -> strong, f/16 -> sharp)
        let fStop = FCMath.clamp(recipe.apertureFStop, min: 1.4, max: 16.0)
        let strength = (16.0 - fStop) / (16.0 - 1.4)
        guard strength > 0.02 else { return image }

        // Path 1: Hardware Disparity (`CIDepthBlurEffect`) when standard circular bokeh & depth is aligned
        if !preferOpticalMetalBokeh && recipe.bokehStyle == .circular,
           let depthData,
           let depthBlur = CIFilter(name: "CIDepthBlurEffect") {
            let disp = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
            let dispCI = renderer.alignMask(CIImage(cvPixelBuffer: disp.depthDataMap), to: extent)
            depthBlur.setValue(image, forKey: kCIInputImageKey)
            depthBlur.setValue(dispCI, forKey: "inputDisparityImage")
            if let personMask, depthBlur.inputKeys.contains("inputMatteImage") {
                depthBlur.setValue(renderer.alignMask(personMask, to: extent), forKey: "inputMatteImage")
            }
            if let hairMask, depthBlur.inputKeys.contains("inputHairImage") {
                depthBlur.setValue(renderer.alignMask(hairMask, to: extent), forKey: "inputHairImage")
            }
            depthBlur.setValue(Float(fStop), forKey: "inputAperture")
            depthBlur.setValue(Float(1.0), forKey: "inputScaleFactor")
            if let out = depthBlur.outputImage {
                return out.cropped(to: extent)
            }
        }

        // Path 2: Guided Premultiplied Optical Bokeh on Metal GPU (ZEISS Biotar / Sonnar / Circular)
        // Zero halo artifacts on Portrait + Night Sight (Back & Front)!
        if let personMask {
            let baseRadius = Float(strength * strength * Double(min(extent.width, extent.height)) * 0.0115)
            return renderer.applyOpticalPortraitBokeh(
                image,
                personMask: personMask,
                radius: max(1.0, min(baseRadius, 34.0)),
                style: recipe.bokehStyle
            )
        }

        return image
    }
}
