import Foundation
import Metal
import CoreImage
import CoreGraphics

/// Core GPU processing engine running in Extended-Linear Display P3 (`RGBA16Float`)
/// so scene-referred HDR highlights (> 1.0) survive intact until Apple ISO 21496-1 Gain Map export.
public final class FCMetalRenderer: @unchecked Sendable {
    public let device: MTLDevice?
    public let commandQueue: MTLCommandQueue?
    public let ciContext: CIContext
    public let displayColorSpace: CGColorSpace
    public let workingColorSpace: CGColorSpace

    public let bayerAccumPipeline: MTLComputePipelineState?
    public let bayerFinalizePipeline: MTLComputePipelineState?
    public let bayerDemosaicPipeline: MTLComputePipelineState?
    public let sharpenPipeline: MTLComputePipelineState?
    public let rgbMergePipeline: MTLComputePipelineState?
    public let rgbNormalizePipeline: MTLComputePipelineState?
    public let agxPipeline: MTLComputePipelineState?
    public let nightSightPipeline: MTLComputePipelineState?
    public let chromaDenoisePipeline: MTLComputePipelineState?
    public let skinPipeline: MTLComputePipelineState?
    public let portraitBokehPipeline: MTLComputePipelineState?
    public let grainGlowPipeline: MTLComputePipelineState?

    public init() {
        let mtl = MTLCreateSystemDefaultDevice()
        self.device = mtl
        self.commandQueue = mtl?.makeCommandQueue()

        let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let extendedLinear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? displayP3
        self.displayColorSpace = displayP3
        self.workingColorSpace = extendedLinear

        let options: [CIContextOption: Any] = [
            .workingColorSpace: extendedLinear,
            .outputColorSpace: displayP3,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            .highQualityDownsample: true
        ]

        if let mtl {
            self.ciContext = CIContext(mtlDevice: mtl, options: options)
            let lib = mtl.makeDefaultLibrary()
            func pipe(_ name: String) -> MTLComputePipelineState? {
                guard let fn = lib?.makeFunction(name: name) else { return nil }
                return try? mtl.makeComputePipelineState(function: fn)
            }
            self.bayerAccumPipeline = pipe("fcBayerAccumulate")
            self.bayerFinalizePipeline = pipe("fcBayerFinalize")
            self.bayerDemosaicPipeline = pipe("fcBayerRCDDemosaic")
            self.sharpenPipeline = pipe("fcCaptureSharpening")
            self.rgbMergePipeline = pipe("fcRGBHDRMerge")
            self.rgbNormalizePipeline = pipe("fcRGBHDRNormalize")
            self.agxPipeline = pipe("fcAgXToneMap")
            self.nightSightPipeline = pipe("fcNightSightBoost")
            self.chromaDenoisePipeline = pipe("fcChromaDenoise")
            self.skinPipeline = pipe("fcBilateralSkinSmooth")
            self.portraitBokehPipeline = pipe("fcPortraitOpticalBokeh")
            self.grainGlowPipeline = pipe("fcFilmGrainAndGlow")
        } else {
            self.ciContext = CIContext(options: options)
            self.bayerAccumPipeline = nil
            self.bayerFinalizePipeline = nil
            self.bayerDemosaicPipeline = nil
            self.sharpenPipeline = nil
            self.rgbMergePipeline = nil
            self.rgbNormalizePipeline = nil
            self.agxPipeline = nil
            self.nightSightPipeline = nil
            self.chromaDenoisePipeline = nil
            self.skinPipeline = nil
            self.portraitBokehPipeline = nil
            self.grainGlowPipeline = nil
        }
    }

    public func dispatch(_ encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let tgW = min(pipeline.threadExecutionWidth, 16)
        let tgH = max(1, min(pipeline.maxTotalThreadsPerThreadgroup / tgW, 16))
        encoder.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
        )
    }

    public func renderToCGImage(_ image: CIImage, extent: CGRect? = nil) -> CGImage? {
        let rect = extent ?? image.extent
        guard rect.width > 0, rect.height > 0, rect.width.isFinite, rect.height.isFinite else { return nil }
        return ciContext.createCGImage(image, from: rect, format: .RGBA8, colorSpace: displayColorSpace)
    }

    public func renderToRGBA8(_ image: CIImage, extent: CGRect? = nil) -> (bytes: [UInt8], width: Int, height: Int)? {
        let rect = (extent ?? image.extent).integral
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 0, h > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            ciContext.render(image, toBitmap: base, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: displayColorSpace)
        }
        return (bytes, w, h)
    }

    public func makeRGBA16FloatTexture(from image: CIImage, extent: CGRect? = nil) -> MTLTexture? {
        guard let device, let queue = commandQueue else { return nil }
        let rect = (extent ?? image.extent).integral
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 0, h > 0, w <= 16384, h <= 16384 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer() else { return nil }
        let shifted = image.transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        ciContext.render(
            shifted,
            to: tex,
            commandBuffer: cmd,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            colorSpace: workingColorSpace
        )
        cmd.commit()
        cmd.waitUntilCompleted()
        return cmd.status == .completed ? tex : nil
    }

    public func measureMeanDisplayLuminance(_ image: CIImage) -> Float {
        let ext = image.extent
        let maxEdge = max(ext.width, ext.height)
        guard maxEdge > 0 else { return 0.25 }
        let scale = min(1.0, 128.0 / maxEdge)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let buf = renderToRGBA8(small) else { return 0.25 }
        let count = buf.width * buf.height
        guard count > 0 else { return 0.25 }
        let step = max(1, count / 1024)
        var sum = 0.0
        var n = 0
        var i = 0
        while i < count {
            let off = i * 4
            let r = Double(buf.bytes[off]) / 255.0
            let g = Double(buf.bytes[off + 1]) / 255.0
            let b = Double(buf.bytes[off + 2]) / 255.0
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            n += 1
            i += step
        }
        return n > 0 ? Float(sum / Double(n)) : 0.25
    }

    public func applyCaptureSharpening(_ image: CIImage, strength: Float) -> CIImage {
        guard strength > 0.01,
              let device, let queue = commandQueue, let pipe = sharpenPipeline,
              let inTex = makeRGBA16FloatTexture(from: image) else { return image }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: inTex.width, height: inTex.height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return image }
        struct Params {
            var strength: Float
            var noiseFloor: Float
            var haloLimit: Float
            var reserved: Float
        }
        var p = Params(strength: FCMath.clamp(strength, min: 0, max: 1), noiseFloor: 0.012, haloLimit: 0.08, reserved: 0)
        enc.setComputePipelineState(pipe)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(enc, pipeline: pipe, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed,
              let out = CIImage(mtlTexture: outTex, options: [.colorSpace: workingColorSpace]) else { return image }
        return out
            .transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
            .cropped(to: image.extent)
    }

    public func applyAgXToneMap(
        _ image: CIImage,
        exposureEV: Float,
        shadowLift: Float,
        highlightRecover: Float,
        contrast: Float,
        vibrance: Float,
        warmth: Float,
        applyAgXCurve: Bool = true
    ) -> CIImage {
        guard let device, let queue = commandQueue, let pipe = agxPipeline,
              let inTex = makeRGBA16FloatTexture(from: image) else { return image }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: inTex.width, height: inTex.height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return image }
        struct Params {
            var exposureEV: Float
            var shadowLift: Float
            var highlightRecover: Float
            var contrast: Float
            var vibrance: Float
            var warmth: Float
            var applyAgXCurve: UInt32
            var reserved1: Float
        }
        var p = Params(
            exposureEV: exposureEV,
            shadowLift: shadowLift,
            highlightRecover: highlightRecover,
            contrast: contrast,
            vibrance: vibrance,
            warmth: warmth,
            applyAgXCurve: applyAgXCurve ? 1 : 0,
            reserved1: 0
        )
        enc.setComputePipelineState(pipe)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(enc, pipeline: pipe, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed,
              let out = CIImage(mtlTexture: outTex, options: [.colorSpace: workingColorSpace]) else { return image }
        return out
            .transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
            .cropped(to: image.extent)
    }

    public func applyNightSightBoost(_ image: CIImage, boostMultiplier: Float) -> CIImage {
        guard let device, let queue = commandQueue, let pipe = nightSightPipeline,
              let inTex = makeRGBA16FloatTexture(from: image) else { return image }
        let meanLuma = measureMeanDisplayLuminance(image)
        let gain: Float
        let shadowLift: Float
        if meanLuma < 0.28 {
            let target = min(Float(0.36), max(meanLuma * 2.6, Float(0.16) + meanLuma * 1.15))
            gain = FCMath.clamp((target / max(meanLuma, 0.018)) * boostMultiplier, min: 1.35, max: 4.5)
            shadowLift = min(1.25, 0.58 + (0.28 - meanLuma) * 2.5)
        } else {
            gain = 1.10
            shadowLift = 0.28
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: inTex.width, height: inTex.height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return image }
        struct Params {
            var gain: Float
            var shadowLift: Float
            var highlightRoll: Float
            var contrast: Float
        }
        var p = Params(gain: gain, shadowLift: shadowLift, highlightRoll: 0.85, contrast: 0.22)
        enc.setComputePipelineState(pipe)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(enc, pipeline: pipe, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed,
              let out = CIImage(mtlTexture: outTex, options: [.colorSpace: workingColorSpace]) else { return image }
        return out
            .transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
            .cropped(to: image.extent)
    }

    public func applyChromaDenoise(_ image: CIImage, strength: Float) -> CIImage {
        guard strength > 0.01,
              let device, let queue = commandQueue, let pipe = chromaDenoisePipeline,
              let inTex = makeRGBA16FloatTexture(from: image) else { return image }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: inTex.width, height: inTex.height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return image }
        struct Params {
            var strength: Float
            var reserved0: Float
            var reserved1: Float
            var reserved2: Float
        }
        var p = Params(strength: FCMath.clamp(strength, min: 0, max: 1), reserved0: 0, reserved1: 0, reserved2: 0)
        enc.setComputePipelineState(pipe)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(enc, pipeline: pipe, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed,
              let out = CIImage(mtlTexture: outTex, options: [.colorSpace: workingColorSpace]) else { return image }
        return out
            .transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
            .cropped(to: image.extent)
    }

    public func applySkinSmoothing(_ image: CIImage, skinMask: CIImage, smoothStrength: Float, microTexture: Float, redness: Float) -> CIImage {
        guard (smoothStrength > 0.005 || redness > 0.005),
              let device, let queue = commandQueue, let pipe = skinPipeline else { return image }
        let bounds = image.extent.integral
        let w = Int(bounds.width), h = Int(bounds.height)
        guard w > 0, h > 0, let inTex = makeRGBA16FloatTexture(from: image, extent: bounds) else { return image }
        let alignedMask = alignMask(skinMask, to: bounds)
        guard let maskTex = makeRGBA16FloatTexture(from: alignedMask, extent: bounds) else { return image }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return image }
        struct Params {
            var smoothStrength: Float
            var textureRetention: Float
            var rednessEvening: Float
            var reserved: Float
        }
        var p = Params(
            smoothStrength: FCMath.clamp(smoothStrength, min: 0, max: 1),
            textureRetention: FCMath.clamp(microTexture, min: 0, max: 1),
            rednessEvening: FCMath.clamp(redness, min: 0, max: 1),
            reserved: 0
        )
        enc.setComputePipelineState(pipe)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(maskTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(enc, pipeline: pipe, width: w, height: h)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed,
              let out = CIImage(mtlTexture: outTex, options: [.colorSpace: workingColorSpace]) else { return image }
        return out
            .transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
            .cropped(to: bounds)
    }

    public func applyOpticalPortraitBokeh(_ image: CIImage, personMask: CIImage, radius: Float, style: FCBokehStyle) -> CIImage {
        guard radius >= 0.5,
              let device, let queue = commandQueue, let pipe = portraitBokehPipeline else { return image }
        let bounds = image.extent.integral
        let w = Int(bounds.width), h = Int(bounds.height)
        guard w > 0, h > 0, let inTex = makeRGBA16FloatTexture(from: image, extent: bounds) else { return image }
        let alignedMask = alignMask(personMask, to: bounds)
        guard let maskTex = makeRGBA16FloatTexture(from: alignedMask, extent: bounds) else { return image }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return image }
        struct Params {
            var maxRadius: Float
            var refineStrength: Float
            var bokehStyle: UInt32
            var reserved: Float
        }
        var p = Params(maxRadius: min(radius, 34.0), refineStrength: 0.80, bokehStyle: style.shaderID, reserved: 0)
        enc.setComputePipelineState(pipe)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(maskTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(enc, pipeline: pipe, width: w, height: h)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed,
              let out = CIImage(mtlTexture: outTex, options: [.colorSpace: workingColorSpace]) else { return image }
        return out
            .transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
            .cropped(to: bounds)
    }

    public func applyGrainAndGlow(_ image: CIImage, grain: Float, glow: Float) -> CIImage {
        guard (grain > 0.005 || glow > 0.005),
              let device, let queue = commandQueue, let pipe = grainGlowPipeline,
              let inTex = makeRGBA16FloatTexture(from: image) else { return image }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: inTex.width, height: inTex.height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return image }
        struct Params {
            var grainStrength: Float
            var glowStrength: Float
            var seed: Float
            var reserved: Float
        }
        var p = Params(
            grainStrength: FCMath.clamp(grain, min: 0, max: 1),
            glowStrength: FCMath.clamp(glow, min: 0, max: 1),
            seed: Float.random(in: 1.0...999.0),
            reserved: 0
        )
        enc.setComputePipelineState(pipe)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(enc, pipeline: pipe, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed,
              let out = CIImage(mtlTexture: outTex, options: [.colorSpace: workingColorSpace]) else { return image }
        return out
            .transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
            .cropped(to: image.extent)
    }

    public func alignMask(_ mask: CIImage, to extent: CGRect) -> CIImage {
        let src = mask.extent
        guard src.width > 0, src.height > 0, extent.width > 0, extent.height > 0 else {
            return mask.cropped(to: extent)
        }
        let sx = extent.width / src.width
        let sy = extent.height / src.height
        return mask.transformed(
            by: CGAffineTransform(
                a: sx, b: 0, c: 0, d: sy,
                tx: extent.minX - src.minX * sx,
                ty: extent.minY - src.minY * sy
            )
        ).cropped(to: extent)
    }
}
