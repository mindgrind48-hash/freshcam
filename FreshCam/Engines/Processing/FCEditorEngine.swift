import Foundation
import CoreImage
import AVFoundation

public struct FCRenderedPair: @unchecked Sendable {
    public let sdrBaseImage: CIImage
    public let linearHDRImage: CIImage
}

/// Non-destructive master rendering pipeline shared by BOTH live capture and the in-app Gallery Editor.
/// Produces BOTH an AgX DSLR tone-mapped SDR base AND an extended-linear HDR buffer for Apple Gain Map export!
public final class FCEditorEngine: @unchecked Sendable {
    public let renderer: FCMetalRenderer
    public let skinEngine: FCSkinTextureEngine
    public let portraitEngine: FCPortraitEngine
    public let stylesBridge: FCStyles3Bridge

    public init(renderer: FCMetalRenderer) {
        self.renderer = renderer
        self.skinEngine = FCSkinTextureEngine(renderer: renderer)
        self.portraitEngine = FCPortraitEngine(renderer: renderer)
        self.stylesBridge = FCStyles3Bridge(renderer: renderer)
    }

    public func renderPair(
        linearInput: CIImage,
        recipe: FCEditRecipe,
        depthData: AVDepthData? = nil,
        hardwareSkinMatte: CIImage? = nil,
        hardwareHairMatte: CIImage? = nil,
        hardwarePortraitMatte: CIImage? = nil,
        preferOpticalMetalBokeh: Bool = false,
        isSceneReferredLinear: Bool = true
    ) -> FCRenderedPair {
        var hdr = linearInput

        // 1. DSLR Capture Sharpening (noise-variance masked)
        if recipe.captureSharpening > 0.01 {
            hdr = renderer.applyCaptureSharpening(hdr, strength: Float(recipe.captureSharpening))
        }

        // 2. Vision / Hardware People Masks (generated directly on final merged image for zero shake offset!)
        let needsMasks = recipe.hasBeautyActive || recipe.portraitEnabled
        let masks: FCPeopleMasks
        if needsMasks {
            masks = skinEngine.generateMasks(
                for: hdr,
                hardwareSkinMatte: hardwareSkinMatte,
                hardwareHairMatte: hardwareHairMatte,
                hardwarePortraitMatte: hardwarePortraitMatte,
                requirePersonMask: recipe.portraitEnabled
            )
        } else {
            masks = FCPeopleMasks(skinMask: nil, personMask: nil, hairMask: nil)
        }

        // 3. Optical Portrait Bokeh (Hardware 4x Depth OR Guided Premultiplied ZEISS Biotar/Sonnar)
        if recipe.portraitEnabled {
            hdr = portraitEngine.applyPortrait(
                hdr,
                recipe: recipe,
                depthData: depthData,
                personMask: masks.personMask,
                hairMask: masks.hairMask,
                preferOpticalMetalBokeh: preferOpticalMetalBokeh
            )
        }

        // 4. Frequency-Separated Pore-Preserving Skin Smoothing + Glow + Grain
        hdr = skinEngine.applySkinAndTexture(hdr, recipe: recipe, masks: masks)

        // 5. Scene-referred AgX DSLR Tone Map -> Rich SDR Base (while `hdr` keeps > 1.0 extended highlights!)
        let sdr = renderer.applyAgXToneMap(
            hdr,
            exposureEV: Float(recipe.exposureEV),
            shadowLift: Float(recipe.shadows),
            highlightRecover: Float(-recipe.highlights),
            contrast: Float(recipe.contrast),
            vibrance: Float(recipe.vibrance),
            warmth: Float(recipe.warmth),
            applyAgXCurve: isSceneReferredLinear
        )

        return FCRenderedPair(sdrBaseImage: sdr, linearHDRImage: hdr)
    }
}
