import Foundation
import AVFoundation
import CoreImage
import ImageIO

public struct FCCapturedFrame: @unchecked Sendable {
    public let processedData: Data?
    public let rawDNGData: Data?
    public let bayerBuffer: FCBayerRAWBuffer?
    public let depthData: AVDepthData?
    public let portraitEffectsMatte: AVPortraitEffectsMatte?
    public let semanticMattes: [AVSemanticSegmentationMatte]
    public let skinMatteCI: CIImage?
    public let hairMatteCI: CIImage?
    public let portraitMatteCI: CIImage?
    public let metadata: [String: Any]
    public let exposureBiasUsed: Float
}

public enum FCCaptureError: LocalizedError, Sendable {
    case busy
    case bayerRAWUnavailable
    case bracketFailed(String)
    case timedOut
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .busy: return "Capture already in progress."
        case .bayerRAWUnavailable: return "12MP Bayer RAW unavailable on this camera."
        case .bracketFailed(let msg): return "Burst capture failed: \(msg)"
        case .timedOut: return "Camera capture timed out and released the shutter."
        case .encodingFailed: return "Failed to encode output HEIC image."
        }
    }
}

/// Clean AVFoundation still & multi-frame burst capture engine (Swift 6 async-lock safe!).
/// - Clamps Bayer RAW strictly to 12MP so 48MP Quad-Bayer sensors never reject Bayer RAW.
/// - Chains 3..4-frame hardware brackets cleanly to deliver 3, 6, 9, or 12-frame HDR+ / HDR+ Enhanced / Night Sight bursts.
public final class FCCaptureEngine: NSObject, @unchecked Sendable {
    private let photoOutput: AVCapturePhotoOutput
    private let delegateLock = FCLock()
    private var delegates: [Int64: NSObject] = [:]

    public init(photoOutput: AVCapturePhotoOutput) {
        self.photoOutput = photoOutput
        super.init()
    }

    public func hasGenuineBayerRAW() -> Bool {
        photoOutput.availableRawPhotoPixelFormatTypes.contains {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }
    }

    public func captureSinglePhoto(
        preferBayerRAW: Bool,
        flashMode: FCFlashMode,
        enableDepthAndMattes: Bool,
        supportedDimensions: [CMVideoDimensions]
    ) async throws -> FCCapturedFrame {
        let bayerType = preferBayerRAW
            ? photoOutput.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
            : nil

        let settings: AVCapturePhotoSettings
        if let bayerType {
            settings = AVCapturePhotoSettings(rawPixelFormatType: bayerType)
            settings.photoQualityPrioritization = .speed
        } else {
            let codec: AVVideoCodecType = photoOutput.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
            settings.photoQualityPrioritization = photoOutput.maxPhotoQualityPrioritization
        }

        // Flash
        switch flashMode {
        case .off: settings.flashMode = .off
        case .auto: settings.flashMode = photoOutput.supportedFlashModes.contains(.auto) ? .auto : .off
        case .on: settings.flashMode = photoOutput.supportedFlashModes.contains(.on) ? .on : .off
        }

        // Dimensions: Clamp genuine Bayer RAW strictly to 12MP!
        if let dims = pickDimensions(from: supportedDimensions, clampTo12MP: (bayerType != nil)) {
            settings.maxPhotoDimensions = dims
        }

        // Depth & Semantic Mattes (skin/hair/teeth/portrait matte) on processed HEIC captures
        if enableDepthAndMattes && bayerType == nil &&
           photoOutput.isDepthDataDeliverySupported && photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
            if photoOutput.isPortraitEffectsMatteDeliverySupported && photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                settings.isPortraitEffectsMatteDeliveryEnabled = true
                settings.embedsPortraitEffectsMatteInPhoto = true
                let mattes = photoOutput.enabledSemanticSegmentationMatteTypes
                if !mattes.isEmpty {
                    settings.enabledSemanticSegmentationMatteTypes = mattes
                    settings.embedsSemanticSegmentationMattesInPhoto = true
                }
            }
        }

        return try await withCheckedThrowingContinuation { cont in
            let gate = FCThrowingContinuationGate<FCCapturedFrame>(cont)
            let id = settings.uniqueID
            let watchdog = FCWatchdog(after: 35.0) { [weak self] in
                self?.removeDelegate(id)
                gate.resume(with: .failure(FCCaptureError.timedOut))
            }
            let proxy = FCSingleCaptureProxy(exposureBias: 0) { [weak self] result in
                watchdog.cancel()
                self?.removeDelegate(id)
                gate.resume(with: result)
            }
            self.storeDelegate(proxy, id: id)
            self.photoOutput.capturePhoto(with: settings, delegate: proxy)
        }
    }

    /// Captures a multi-frame exposure burst (3, 6, 9, or 12 frames) by chaining legal hardware
    /// `AVCapturePhotoBracketSettings` batches (respecting Apple's `maxBracketedCapturePhotoCount` cap of 4).
    public func captureMultiFrameBurst(
        evSchedule: [Float],
        preferBayerRAW: Bool,
        supportedDimensions: [CMVideoDimensions],
        manualExposure: (duration: CMTime, iso: Float)? = nil,
        onBatchProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [FCCapturedFrame] {
        let maxHardwareBatch = max(1, min(photoOutput.maxBracketedCapturePhotoCount, 4))
        let bayerType = preferBayerRAW
            ? photoOutput.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
            : nil

        let batches = FCMath.chunkSchedule(evSchedule, maxBatchSize: maxHardwareBatch)
        var allFrames: [FCCapturedFrame] = []
        allFrames.reserveCapacity(evSchedule.count)

        for (batchIdx, batchOffsets) in batches.enumerated() {
            try Task.checkCancellation()
            let batchFrames: [FCCapturedFrame]
            if batchOffsets.count >= 2 && photoOutput.maxBracketedCapturePhotoCount >= batchOffsets.count {
                do {
                    batchFrames = try await captureSingleBracketBatch(
                        offsets: batchOffsets,
                        bayerType: bayerType,
                        supportedDimensions: supportedDimensions,
                        manualExposure: manualExposure,
                        keepFullDNGOnFirstFrame: allFrames.isEmpty
                    )
                } catch {
                    FCLogger.hdr.warning("Bracket batch \(batchIdx) fell back to sequential: \(error.localizedDescription)")
                    var seq: [FCCapturedFrame] = []
                    for _ in batchOffsets {
                        seq.append(try await captureSinglePhoto(
                            preferBayerRAW: bayerType != nil,
                            flashMode: .off,
                            enableDepthAndMattes: false,
                            supportedDimensions: supportedDimensions
                        ))
                    }
                    batchFrames = seq
                }
            } else {
                var seq: [FCCapturedFrame] = []
                for _ in batchOffsets {
                    seq.append(try await captureSinglePhoto(
                        preferBayerRAW: bayerType != nil,
                        flashMode: .off,
                        enableDepthAndMattes: false,
                        supportedDimensions: supportedDimensions
                    ))
                }
                batchFrames = seq
            }
            allFrames.append(contentsOf: batchFrames)
            onBatchProgress?(allFrames.count, evSchedule.count)
        }

        return allFrames
    }

    private func captureSingleBracketBatch(
        offsets: [Float],
        bayerType: OSType?,
        supportedDimensions: [CMVideoDimensions],
        manualExposure: (duration: CMTime, iso: Float)? = nil,
        keepFullDNGOnFirstFrame: Bool
    ) async throws -> [FCCapturedFrame] {
        let bracketSettings: [AVCaptureBracketedStillImageSettings]
        if let manualExposure {
            bracketSettings = offsets.map { _ in
                AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                    exposureDuration: manualExposure.duration,
                    iso: manualExposure.iso
                )
            }
        } else {
            bracketSettings = offsets.map {
                AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0)
            }
        }
        let processedFmt: [String: Any]? = (bayerType == nil)
            ? [AVVideoCodecKey: photoOutput.availablePhotoCodecTypes.contains(.hevc) ? AVVideoCodecType.hevc : AVVideoCodecType.jpeg]
            : nil

        let settings = AVCapturePhotoBracketSettings(
            rawPixelFormatType: bayerType ?? 0,
            processedFormat: processedFmt,
            bracketedSettings: bracketSettings
        )
        if let dims = pickDimensions(from: supportedDimensions, clampTo12MP: (bayerType != nil)) {
            settings.maxPhotoDimensions = dims
        }
        if photoOutput.isLensStabilizationDuringBracketedCaptureSupported {
            settings.isLensStabilizationEnabled = true
        }

        return try await withCheckedThrowingContinuation { cont in
            let gate = FCThrowingContinuationGate<[FCCapturedFrame]>(cont)
            let id = settings.uniqueID
            let watchdog = FCWatchdog(after: 35.0) { [weak self] in
                self?.removeDelegate(id)
                gate.resume(with: .failure(FCCaptureError.timedOut))
            }
            let proxy = FCBracketCaptureProxy(
                offsets: offsets,
                keepDNGOnFirstOnly: keepFullDNGOnFirstFrame
            ) { [weak self] result in
                watchdog.cancel()
                self?.removeDelegate(id)
                gate.resume(with: result)
            }
            self.storeDelegate(proxy, id: id)
            self.photoOutput.capturePhoto(with: settings, delegate: proxy)
        }
    }

    private func pickDimensions(from supported: [CMVideoDimensions], clampTo12MP: Bool) -> CMVideoDimensions? {
        let ceil = photoOutput.maxPhotoDimensions
        let ceilPixels = Int64(ceil.width) * Int64(ceil.height)
        let valid = supported.filter { d in
            guard d.width > 0, d.height > 0 else { return false }
            if ceilPixels > 0 && Int64(d.width) * Int64(d.height) > ceilPixels { return false }
            return true
        }
        guard !valid.isEmpty else { return ceilPixels > 0 ? ceil : nil }
        if clampTo12MP {
            // Pick closest dimension to 12MP (4032x3024) — guaranteed Bayer RAW legal on 48MP Quad-Bayer iPhones
            let target = 12_200_000.0
            return valid.min { a, b in
                abs(Double(Int64(a.width) * Int64(a.height)) - target) <
                abs(Double(Int64(b.width) * Int64(b.height)) - target)
            }
        }
        return valid.max { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) }
    }

    private func storeDelegate(_ obj: NSObject, id: Int64) {
        delegateLock.withLock { delegates[id] = obj }
    }

    private func removeDelegate(_ id: Int64) {
        delegateLock.withLock { _ = delegates.removeValue(forKey: id) }
    }
}

// MARK: - Delegate Proxies

private final class FCSingleCaptureProxy: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let exposureBias: Float
    private let completion: @Sendable (Result<FCCapturedFrame, Error>) -> Void
    private let lock = FCLock()
    private var finished = false
    private var processedData: Data?
    private var rawData: Data?
    private var bayerBuf: FCBayerRAWBuffer?
    private var depthData: AVDepthData?
    private var portraitMatte: AVPortraitEffectsMatte?
    private var semanticMattes: [AVSemanticSegmentationMatte] = []
    private var skinCI: CIImage?
    private var hairCI: CIImage?
    private var portraitCI: CIImage?
    private var metadata: [String: Any] = [:]

    init(exposureBias: Float, completion: @escaping @Sendable (Result<FCCapturedFrame, Error>) -> Void) {
        self.exposureBias = exposureBias
        self.completion = completion
    }

    private func orientedMatte(_ pb: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CIImage {
        let img = CIImage(cvPixelBuffer: pb).oriented(forExifOrientation: Int32(orientation.rawValue))
        let ext = img.extent
        return img.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        let rawOrient = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let exifOrient = CGImagePropertyOrientation(rawValue: rawOrient) ?? .up

        lock.withLock {
            if !photo.metadata.isEmpty { metadata = photo.metadata }
            if photo.isRawPhoto {
                rawData = photo.fileDataRepresentation() ?? rawData
                bayerBuf = FCBayerRAWBuffer.copy(from: photo.pixelBuffer) ?? bayerBuf
            } else {
                processedData = photo.fileDataRepresentation() ?? processedData
                if let d = photo.depthData { depthData = d.applyingExifOrientation(exifOrient) }
                if let pm = photo.portraitEffectsMatte {
                    let oriented = pm.applyingExifOrientation(exifOrient)
                    portraitMatte = oriented
                    portraitCI = CIImage(cvPixelBuffer: oriented.mattingImage)
                }
                let types: [AVSemanticSegmentationMatte.MatteType] = [.skin, .hair, .teeth, .glasses]
                for t in types {
                    if let m = photo.semanticSegmentationMatte(for: t) {
                        let orientedM = m.applyingExifOrientation(exifOrient)
                        semanticMattes.append(orientedM)
                        if t == .skin { skinCI = orientedMatte(m.mattingImage, orientation: exifOrient) }
                        if t == .hair { hairCI = orientedMatte(m.mattingImage, orientation: exifOrient) }
                    }
                }
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        let frame = lock.withLock {
            FCCapturedFrame(
                processedData: processedData,
                rawDNGData: rawData,
                bayerBuffer: bayerBuf,
                depthData: depthData,
                portraitEffectsMatte: portraitMatte,
                semanticMattes: semanticMattes,
                skinMatteCI: skinCI,
                hairMatteCI: hairCI,
                portraitMatteCI: portraitCI,
                metadata: metadata,
                exposureBiasUsed: exposureBias
            )
        }
        finish(.success(frame))
    }

    private func finish(_ result: Result<FCCapturedFrame, Error>) {
        let shouldFire = lock.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        if shouldFire { completion(result) }
    }
}

private final class FCBracketCaptureProxy: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let offsets: [Float]
    private let keepDNGOnFirstOnly: Bool
    private let completion: @Sendable (Result<[FCCapturedFrame], Error>) -> Void
    private let lock = FCLock()
    private var finished = false
    private var framesByIndex: [Int: FCCapturedFrame] = [:]

    init(offsets: [Float], keepDNGOnFirstOnly: Bool, completion: @escaping @Sendable (Result<[FCCapturedFrame], Error>) -> Void) {
        self.offsets = offsets
        self.keepDNGOnFirstOnly = keepDNGOnFirstOnly
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        let idx = photo.photoCount - 1
        guard offsets.indices.contains(idx) else { return }

        let bayerBuf = photo.isRawPhoto ? FCBayerRAWBuffer.copy(from: photo.pixelBuffer) : nil
        // Only retain full DNG bytes when bayerBuffer is nil OR on the first reference frame to keep memory low
        let needDNG = photo.isRawPhoto && (bayerBuf == nil || (keepDNGOnFirstOnly && idx == 0))
        let rawData = needDNG ? photo.fileDataRepresentation() : nil
        let procData = photo.isRawPhoto ? nil : photo.fileDataRepresentation()

        let frame = FCCapturedFrame(
            processedData: procData,
            rawDNGData: rawData,
            bayerBuffer: bayerBuf,
            depthData: nil,
            portraitEffectsMatte: nil,
            semanticMattes: [],
            skinMatteCI: nil,
            hairMatteCI: nil,
            portraitMatteCI: nil,
            metadata: photo.metadata,
            exposureBiasUsed: offsets[idx]
        )
        lock.withLock { framesByIndex[idx] = frame }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        let ordered = lock.withLock { offsets.indices.compactMap { framesByIndex[$0] } }
        guard !ordered.isEmpty else {
            finish(.failure(FCCaptureError.bracketFailed("No frames delivered.")))
            return
        }
        finish(.success(ordered))
    }

    private func finish(_ result: Result<[FCCapturedFrame], Error>) {
        let shouldFire = lock.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        if shouldFire { completion(result) }
    }
}
