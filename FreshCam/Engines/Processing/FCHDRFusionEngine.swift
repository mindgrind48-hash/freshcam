import Foundation
import Metal
import CoreImage
import ImageIO
import Vision

public struct FCHDRFusionOutput: @unchecked Sendable {
    /// Unclipped Extended-Linear Display P3 image (> 1.0 highlight headroom for Apple ISO 21496-1 Gain Map).
    public let linearHDRImage: CIImage
    /// Used true 14-bit Bayer mosaic merge vs CIRAWFilter/RGB fallback.
    public let usedBayerMosaic: Bool
    public let mergedFrameCount: Int
    public let pipelineSummary: String
}

/// Unified DSLR-grade HDR+ & HDR+ Enhanced fusion engine:
/// - Supports 3 to 12 frames using ping-pong `r32Float` Metal accumulators (zero 5-frame cap).
/// - Enforces even-CFA parity shifts + DNG SubIFD black-level subtraction + RCD demosaic + highlight color recovery.
/// - Automatically falls back to linear `CIRAWFilter` or 16-bit half-float RGB merge if a lens doesn't provide 14-bit Bayer.
public final class FCHDRFusionEngine: @unchecked Sendable {
    private let renderer: FCMetalRenderer
    private let rawEngine: FCRawEngine

    public init(renderer: FCMetalRenderer, rawEngine: FCRawEngine = FCRawEngine()) {
        self.renderer = renderer
        self.rawEngine = rawEngine
    }

    public func mergeBurst(
        frames: [FCCapturedFrame],
        hdrMode: FCHDRMode,
        exposureBoost: Float = 1.0
    ) -> FCHDRFusionOutput? {
        guard !frames.isEmpty else { return nil }

        // 1. Primary path: Genuine 14-bit Bayer RAW mosaic merge on Metal GPU
        let bayerFrames = frames.filter { $0.bayerBuffer != nil }
        if bayerFrames.count >= 2,
           let bayerResult = mergeBayerBurst(bayerFrames, hdrMode: hdrMode, exposureBoost: exposureBoost) {
            return bayerResult
        }

        // 2. Secondary path: CIRAWFilter linear DNG decode + 16-bit half-float RGB merge
        let dngFrames = frames.filter { $0.rawDNGData != nil }
        if dngFrames.count >= 2 {
            let refIdx = pickShortReferenceIndex(dngFrames)
            let refProd = FCRawEngine.exposureProduct(from: dngFrames[refIdx].metadata)
            var ciFrames: [CIImage] = []
            for (i, frame) in dngFrames.enumerated() {
                guard let dng = frame.rawDNGData,
                      let dev = rawEngine.developZeroProcess(data: dng) else { continue }
                let compEV = computeCompensationEV(frame: frame, reference: dngFrames[refIdx], refProd: refProd)
                ciFrames.append(applyEV(dev, ev: compEV + Double(log2(max(exposureBoost, 0.1)))))
                if i == refIdx {}
            }
            if ciFrames.count >= 2, let merged = mergeRGBFrames(ciFrames, referenceIndex: min(refIdx, ciFrames.count - 1)) {
                return FCHDRFusionOutput(
                    linearHDRImage: merged,
                    usedBayerMosaic: false,
                    mergedFrameCount: ciFrames.count,
                    pipelineSummary: "\(hdrMode.shortLabel) RAW-Linear (\(ciFrames.count)f)"
                )
            }
        }

        // 3. Processed HEIC / Front camera 16-bit half-float multi-frame merge
        let pairedProcessed: [(frame: FCCapturedFrame, image: CIImage)] = frames.compactMap { frame in
            if let data = frame.processedData,
               let ci = CIImage(data: data, options: [.applyOrientationProperty: true]) {
                return (frame, ci)
            }
            if let dng = frame.rawDNGData,
               let dev = rawEngine.developZeroProcess(data: dng) {
                return (frame, dev)
            }
            return nil
        }
        let processedCIs = pairedProcessed.map(\.image)
        if pairedProcessed.count >= 2 {
            let refIdx = min(pickShortReferenceIndex(pairedProcessed.map(\.frame)), pairedProcessed.count - 1)
            let refFrame = pairedProcessed[refIdx].frame
            let refProd = FCRawEngine.exposureProduct(from: refFrame.metadata)
            let normalizedCIs: [CIImage] = pairedProcessed.enumerated().map { idx, pair in
                guard idx != refIdx else { return pair.image }
                let compEV = computeCompensationEV(frame: pair.frame, reference: refFrame, refProd: refProd)
                return applyEV(pair.image, ev: compEV)
            }
            if let merged = mergeRGBFrames(normalizedCIs, referenceIndex: refIdx) {
                return FCHDRFusionOutput(
                    linearHDRImage: merged,
                    usedBayerMosaic: false,
                    mergedFrameCount: processedCIs.count,
                    pipelineSummary: "\(hdrMode.shortLabel) RGB16 (\(processedCIs.count)f)"
                )
            }
        }

        if let first = processedCIs.first {
            return FCHDRFusionOutput(
                linearHDRImage: first,
                usedBayerMosaic: false,
                mergedFrameCount: 1,
                pipelineSummary: "Single Frame"
            )
        }
        return nil
    }

    // MARK: - Genuine 14-Bit Bayer Mosaic GPU Merge (3..12 frames)

    private func mergeBayerBurst(
        _ frames: [FCCapturedFrame],
        hdrMode: FCHDRMode,
        exposureBoost: Float
    ) -> FCHDRFusionOutput? {
        guard let device = renderer.device,
              let queue = renderer.commandQueue,
              let accumPipe = renderer.bayerAccumPipeline,
              let finalPipe = renderer.bayerFinalizePipeline,
              let demosaicPipe = renderer.bayerDemosaicPipeline else {
            return nil
        }

        let buffers = frames.compactMap(\.bayerBuffer)
        guard buffers.count == frames.count,
              let first = buffers.first,
              buffers.allSatisfy({ $0.width == first.width && $0.height == first.height && $0.pattern == first.pattern }) else {
            return nil
        }

        // Always pick a SHORT highlight-safe frame as reference (Google HDR+ with Bracketing rule!)
        let refIndex = pickShortReferenceIndex(frames)
        let refFrame = frames[refIndex]
        let refBuf = buffers[refIndex]

        // Read DNG calibration from any frame that carries DNG metadata (usually refFrame)
        let dngData = refFrame.rawDNGData ?? frames.compactMap(\.rawDNGData).first
        let cal = FCBayerRAWCalibration.read(from: dngData, cfaPattern: first.pattern)
        guard cal.hasValidColorMatrix else {
            FCLogger.hdr.warning("DNG color matrix unavailable; falling back to CIRAWFilter linear merge.")
            return nil
        }

        let refProd = FCRawEngine.exposureProduct(from: refFrame.metadata)
        let scales: [Float] = frames.map { frame in
            if let rp = refProd, let fp = FCRawEngine.exposureProduct(from: frame.metadata), fp > 0 {
                return Float(FCMath.clamp(rp / fp, min: 0.0625, max: 16.0))
            }
            let deltaEV = Double(refFrame.exposureBiasUsed - frame.exposureBiasUsed)
            return Float(pow(2.0, FCMath.clamp(deltaEV, min: -4.0, max: 4.0)))
        }

        // Compute even-integer CFA-safe translations for each frame relative to reference
        var shifts: [(Int32, Int32)] = Array(repeating: (0, 0), count: frames.count)
        for i in frames.indices where i != refIndex {
            shifts[i] = estimateEvenBayerShift(
                reference: refBuf,
                candidate: buffers[i],
                candidateScale: scales[i],
                blackGreen: cal.blackLevelByColor.y,
                whiteGreen: cal.whiteLevelByColor.y
            )
        }

        guard let refMTL = makeMTLBuffer(device: device, data: refBuf.bytes) else { return nil }

        let w = first.width
        let h = first.height
        let accDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
        accDesc.usage = [.shaderRead, .shaderWrite]
        accDesc.storageMode = .private

        let halfBayerDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
        halfBayerDesc.usage = [.shaderRead, .shaderWrite]
        halfBayerDesc.storageMode = .private

        let outRGBDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        outRGBDesc.usage = [.shaderRead, .shaderWrite]
        outRGBDesc.storageMode = .private

        guard let valA = device.makeTexture(descriptor: accDesc),
              let valB = device.makeTexture(descriptor: accDesc),
              let wtA = device.makeTexture(descriptor: accDesc),
              let wtB = device.makeTexture(descriptor: accDesc),
              let mergedBayer = device.makeTexture(descriptor: halfBayerDesc),
              let linearP3Tex = device.makeTexture(descriptor: outRGBDesc),
              let ghostBuf = device.makeBuffer(length: MemoryLayout<UInt32>.stride, options: .storageModeShared) else {
            return nil
        }
        ghostBuf.contents().assumingMemoryBound(to: UInt32.self).pointee = 0

        struct AccumParams {
            var width: UInt32
            var height: UInt32
            var cfaPattern: UInt32
            var refRowBytes: UInt32
            var candRowBytes: UInt32
            var shiftX: Int32
            var shiftY: Int32
            var exposureScale: Float
            var isFirstFrame: UInt32
            var isReferenceFrame: UInt32
            var blackR: Float
            var blackG: Float
            var blackB: Float
            var whiteR: Float
            var whiteG: Float
            var whiteB: Float
            var ghostThreshold: Float
            var reserved: Float
        }

        var readVal = valA, writeVal = valB
        var readWt = wtA, writeWt = wtB

        // Ping-pong accumulate ALL frames (supports 3, 6, 9, or 12 frames cleanly!)
        for i in frames.indices {
            let candMTL: MTLBuffer
            if i == refIndex {
                candMTL = refMTL
            } else {
                guard let buf = makeMTLBuffer(device: device, data: buffers[i].bytes) else { continue }
                candMTL = buf
            }
            guard let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else { return nil }

            var params = AccumParams(
                width: UInt32(w),
                height: UInt32(h),
                cfaPattern: first.pattern.rawValue,
                refRowBytes: UInt32(refBuf.bytesPerRow),
                candRowBytes: UInt32(buffers[i].bytesPerRow),
                shiftX: shifts[i].0,
                shiftY: shifts[i].1,
                exposureScale: scales[i],
                isFirstFrame: i == 0 ? 1 : 0,
                isReferenceFrame: i == refIndex ? 1 : 0,
                blackR: cal.blackLevelByColor.x,
                blackG: cal.blackLevelByColor.y,
                blackB: cal.blackLevelByColor.z,
                whiteR: cal.whiteLevelByColor.x,
                whiteG: cal.whiteLevelByColor.y,
                whiteB: cal.whiteLevelByColor.z,
                ghostThreshold: 0.22,
                reserved: 0
            )

            enc.setComputePipelineState(accumPipe)
            enc.setBuffer(refMTL, offset: 0, index: 0)
            enc.setBuffer(candMTL, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<AccumParams>.stride, index: 2)
            enc.setBuffer(ghostBuf, offset: 0, index: 3)
            enc.setTexture(readVal, index: 0)
            enc.setTexture(readWt, index: 1)
            enc.setTexture(writeVal, index: 2)
            enc.setTexture(writeWt, index: 3)
            renderer.dispatch(enc, pipeline: accumPipe, width: w, height: h)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else { return nil }
            swap(&readVal, &writeVal)
            swap(&readWt, &writeWt)
        }

        // Finalize merged Bayer & run RCD Directional Demosaic + Zero-Pink Highlight Recovery
        guard let finalCmd = queue.makeCommandBuffer(),
              let finEnc = finalCmd.makeComputeCommandEncoder() else { return nil }
        finEnc.setComputePipelineState(finalPipe)
        finEnc.setTexture(readVal, index: 0)
        finEnc.setTexture(readWt, index: 1)
        finEnc.setTexture(mergedBayer, index: 2)
        renderer.dispatch(finEnc, pipeline: finalPipe, width: w, height: h)
        finEnc.endEncoding()

        guard let demEnc = finalCmd.makeComputeCommandEncoder() else { return nil }
        struct DemosaicParams {
            var width: UInt32
            var height: UInt32
            var cfaPattern: UInt32
            var highlightCeiling: Float
            var wbR: Float
            var wbG: Float
            var wbB: Float
            var exposureBoost: Float
            var m00: Float; var m01: Float; var m02: Float
            var m10: Float; var m11: Float; var m12: Float
            var m20: Float; var m21: Float; var m22: Float
        }

        // Compensate intentional HDR+ underexposure (-1.5 EV -> ~2.4x linear lift into HDR space)
        let underexposureLift: Float = (refFrame.exposureBiasUsed < -0.5)
            ? Float(pow(2.0, min(Double(-refFrame.exposureBiasUsed) * 0.85, 1.8)))
            : 1.0
        let totalBoost = underexposureLift * max(exposureBoost, 0.25)

        var demParams = DemosaicParams(
            width: UInt32(w),
            height: UInt32(h),
            cfaPattern: first.pattern.rawValue,
            highlightCeiling: (scales.max() ?? 1.0) * 0.96,
            wbR: cal.whiteBalanceGains.x,
            wbG: cal.whiteBalanceGains.y,
            wbB: cal.whiteBalanceGains.z,
            exposureBoost: totalBoost,
            m00: cal.cameraToDisplayP3[0], m01: cal.cameraToDisplayP3[1], m02: cal.cameraToDisplayP3[2],
            m10: cal.cameraToDisplayP3[3], m11: cal.cameraToDisplayP3[4], m12: cal.cameraToDisplayP3[5],
            m20: cal.cameraToDisplayP3[6], m21: cal.cameraToDisplayP3[7], m22: cal.cameraToDisplayP3[8]
        )

        demEnc.setComputePipelineState(demosaicPipe)
        demEnc.setTexture(mergedBayer, index: 0)
        demEnc.setTexture(linearP3Tex, index: 1)
        demEnc.setBytes(&demParams, length: MemoryLayout<DemosaicParams>.stride, index: 0)
        renderer.dispatch(demEnc, pipeline: demosaicPipe, width: w, height: h)
        demEnc.endEncoding()

        finalCmd.commit()
        finalCmd.waitUntilCompleted()
        guard finalCmd.status == .completed,
              let sensorCI = CIImage(mtlTexture: linearP3Tex, options: [.colorSpace: renderer.workingColorSpace]) else {
            return nil
        }

        let uprightSensorCI = sensorCI.oriented(.downMirrored)
        let oriented = applyExifOrientation(uprightSensorCI, metadata: refFrame.metadata)
        return FCHDRFusionOutput(
            linearHDRImage: oriented,
            usedBayerMosaic: true,
            mergedFrameCount: frames.count,
            pipelineSummary: "\(hdrMode.shortLabel) Bayer RCD (\(frames.count)f)"
        )
    }

    // MARK: - 16-bit Half-Float RGB Multi-Frame Merge (Front Camera / Fallback)

    public func mergeRGBFrames(_ frames: [CIImage], referenceIndex: Int) -> CIImage? {
        guard frames.count >= 2,
              let device = renderer.device,
              let queue = renderer.commandQueue,
              let mergePipe = renderer.rgbMergePipeline,
              let normPipe = renderer.rgbNormalizePipeline else {
            return frames.first
        }
        let refIdx = FCMath.clamp(referenceIndex, min: 0, max: frames.count - 1)
        let refImg = frames[refIdx]
        let bounds = refImg.extent.integral
        let w = Int(bounds.width), h = Int(bounds.height)
        guard w > 0, h > 0,
              let refTex = renderer.makeRGBA16FloatTexture(from: refImg, extent: bounds) else {
            return refImg
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let cA = device.makeTexture(descriptor: desc),
              let cB = device.makeTexture(descriptor: desc),
              let wA = device.makeTexture(descriptor: desc),
              let wB = device.makeTexture(descriptor: desc),
              let outTex = device.makeTexture(descriptor: desc) else {
            return refImg
        }

        struct MergeParams {
            var ghostThreshold: Float
            var wellExposedSigma: Float
            var isFirstFrame: Float
            var isReferenceFrame: Float
        }

        let refCG = renderer.renderToCGImage(refImg, extent: bounds)
        var readC = cA, writeC = cB
        var readW = wA, writeW = wB
        var started = false

        for (i, frame) in frames.enumerated() {
            let aligned = (i == refIdx) ? frame.cropped(to: bounds) : alignRGB(frame, toRefCG: refCG, bounds: bounds)
            guard let frameTex = renderer.makeRGBA16FloatTexture(from: aligned, extent: bounds),
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else { continue }
            var p = MergeParams(
                ghostThreshold: 0.24,
                wellExposedSigma: 0.28,
                isFirstFrame: started ? 0.0 : 1.0,
                isReferenceFrame: i == refIdx ? 1.0 : 0.0
            )
            enc.setComputePipelineState(mergePipe)
            enc.setTexture(refTex, index: 0)
            enc.setTexture(frameTex, index: 1)
            enc.setTexture(readC, index: 2)
            enc.setTexture(readW, index: 3)
            enc.setTexture(writeC, index: 4)
            enc.setTexture(writeW, index: 5)
            enc.setBytes(&p, length: MemoryLayout<MergeParams>.stride, index: 0)
            renderer.dispatch(enc, pipeline: mergePipe, width: w, height: h)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            swap(&readC, &writeC)
            swap(&readW, &writeW)
            started = true
        }

        guard started,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return refImg }
        enc.setComputePipelineState(normPipe)
        enc.setTexture(readC, index: 0)
        enc.setTexture(readW, index: 1)
        enc.setTexture(outTex, index: 2)
        renderer.dispatch(enc, pipeline: normPipe, width: w, height: h)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        return CIImage(mtlTexture: outTex, options: [.colorSpace: renderer.workingColorSpace])?
            .transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
            .cropped(to: bounds)
    }

    // MARK: - Helpers

    private func pickShortReferenceIndex(_ frames: [FCCapturedFrame]) -> Int {
        frames.indices.min { a, b in
            if abs(frames[a].exposureBiasUsed - frames[b].exposureBiasUsed) > 0.05 {
                return frames[a].exposureBiasUsed < frames[b].exposureBiasUsed
            }
            let pa = FCRawEngine.exposureProduct(from: frames[a].metadata) ?? Double.greatestFiniteMagnitude
            let pb = FCRawEngine.exposureProduct(from: frames[b].metadata) ?? Double.greatestFiniteMagnitude
            return pa < pb
        } ?? 0
    }

    private func computeCompensationEV(frame: FCCapturedFrame, reference: FCCapturedFrame, refProd: Double?) -> Double {
        if let rp = refProd, let fp = FCRawEngine.exposureProduct(from: frame.metadata), fp > 0 {
            return FCMath.clamp(log2(rp / fp), min: -4.0, max: 4.0)
        }
        return FCMath.clamp(Double(reference.exposureBiasUsed - frame.exposureBiasUsed), min: -4.0, max: 4.0)
    }

    private func applyEV(_ image: CIImage, ev: Double) -> CIImage {
        guard abs(ev) > 0.01, let f = CIFilter(name: "CIExposureAdjust") else { return image }
        f.setValue(image, forKey: kCIInputImageKey)
        f.setValue(ev, forKey: kCIInputEVKey)
        return f.outputImage?.cropped(to: image.extent) ?? image
    }

    private func makeMTLBuffer(device: MTLDevice, data: Data) -> MTLBuffer? {
        data.withUnsafeBytes { raw -> MTLBuffer? in
            guard let base = raw.baseAddress, raw.count > 0 else { return nil }
            return device.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
        }
    }

    /// Coarse-to-fine even-integer Bayer translation estimator (preserves RGGB/BGGR/GRBG/GBRG parity!).
    public func estimateEvenBayerShift(
        reference: FCBayerRAWBuffer,
        candidate: FCBayerRAWBuffer,
        candidateScale: Float,
        blackGreen: Float,
        whiteGreen: Float
    ) -> (Int32, Int32) {
        let w = reference.width, h = reference.height
        let margin = max(48, min(w, h) / 10)
        guard w > margin * 2, h > margin * 2 else { return (0, 0) }
        let strideStep = max(24, max(w, h) / 64)
        let denom = max(whiteGreen - blackGreen, 1.0)

        func evalShift(dx: Int, dy: Int) -> Float {
            var err: Float = 0
            var cnt = 0
            var y = margin
            while y < h - margin {
                var x = margin
                while x < w - margin {
                    if reference.pattern.colour(atX: x, y: y) == 1 {
                        let rVal = max(0, (Float(reference.sample14(x: x, y: y)) - blackGreen) / denom)
                        let cVal = max(0, (Float(candidate.sample14(x: x + dx, y: y + dy)) - blackGreen) / denom) * candidateScale
                        if rVal > 0.015 && rVal < 0.92 && cVal > 0.01 && cVal < 1.5 {
                            err += abs(rVal - cVal)
                            cnt += 1
                        }
                    }
                    x += strideStep
                }
                y += strideStep
            }
            return cnt >= 16 ? (err / Float(cnt)) : Float.greatestFiniteMagnitude
        }

        // Level 1: Coarse search in steps of 8 (all even!)
        var bestX = 0, bestY = 0
        var bestErr = evalShift(dx: 0, dy: 0)
        for dy in stride(from: -24, through: 24, by: 8) {
            for dx in stride(from: -24, through: 24, by: 8) {
                let e = evalShift(dx: dx, dy: dy)
                if e < bestErr { bestErr = e; bestX = dx; bestY = dy }
            }
        }

        // Level 2: Fine search in steps of 2 around coarse winner (strictly even!)
        let cx = bestX, cy = bestY
        for dy in stride(from: cy - 6, through: cy + 6, by: 2) {
            for dx in stride(from: cx - 6, through: cx + 6, by: 2) {
                let e = evalShift(dx: dx, dy: dy)
                if e < bestErr { bestErr = e; bestX = dx; bestY = dy }
            }
        }

        // Reject wild mismatch on dark/featureless scenes
        if bestErr > 0.14 { return (0, 0) }
        return (Int32(bestX & ~1), Int32(bestY & ~1))
    }

    private func alignRGB(_ image: CIImage, toRefCG: CGImage?, bounds: CGRect) -> CIImage {
        guard let toRefCG, let floatCG = renderer.renderToCGImage(image, extent: bounds) else {
            return image.cropped(to: bounds)
        }
        let req = VNTranslationalImageRegistrationRequest(targetedCGImage: floatCG)
        let handler = VNImageRequestHandler(cgImage: toRefCG, options: [:])
        if (try? handler.perform([req])) != nil,
           let obs = req.results?.first as? VNImageTranslationAlignmentObservation {
            let t = obs.alignmentTransform
            if abs(t.tx) < bounds.width * 0.12 && abs(t.ty) < bounds.height * 0.12 {
                return image.transformed(by: t).cropped(to: bounds)
            }
        }
        return image.cropped(to: bounds)
    }

    private func applyExifOrientation(_ image: CIImage, metadata: [String: Any]) -> CIImage {
        let raw = (metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let orient = CGImagePropertyOrientation(rawValue: raw) ?? .up
        let rotated = image.oriented(forExifOrientation: Int32(orient.rawValue))
        let ext = rotated.extent
        return rotated.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
    }
}
