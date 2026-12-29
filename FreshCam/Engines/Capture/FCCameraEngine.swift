import Foundation
import AVFoundation
import CoreMedia
import Combine
import UIKit

public struct FCCameraStateSnapshot: Sendable {
    public var isRunning: Bool = false
    public var isAuthorized: Bool = false
    public var activeLens: FCLensChoice = .wide
    public var isFrontCamera: Bool = false
    public var isDepthSessionActive: Bool = false
    public var supportsBayerRAW: Bool = false
    public var supportsDepthDelivery: Bool = false
    public var activeCameraLabel: String = "24mm Main"
    public var zoomFactor: CGFloat = 1.0
    public var currentISO: Float = 100
    public var currentShutterSeconds: Double = 1.0 / 120.0
    public var exposureBias: Float = 0.0
    public var minExposureBias: Float = -3.0
    public var maxExposureBias: Float = 3.0
    public var activeCaptureRotationAngle: CGFloat = 90.0
}

public final class FCCameraController: NSObject, @unchecked Sendable {
    public let session = AVCaptureSession()
    public let photoOutput = AVCapturePhotoOutput()
    public let sessionQueue = DispatchQueue(label: "com.mindgrind.freshcam.session", qos: .userInitiated)

    private let stateLock = FCLock()
    private var activeInput: AVCaptureDeviceInput?
    private var currentDevice: AVCaptureDevice?
    private var isConfigured = false
    private var currentLens: FCLensChoice = .wide
    private var currentIsFront = false
    private var currentDepthEnabled = false
    private var currentRotationAngle: CGFloat = 90.0
    private var mirrorFront = true

    public var onStateChanged: (@Sendable (FCCameraStateSnapshot) -> Void)?

    public override init() { super.init() }

    public func start(lens: FCLensChoice, isFront: Bool, depthEnabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureLocked(lens: lens, isFront: isFront, depthEnabled: depthEnabled)
            if !self.session.isRunning { self.session.startRunning() }
            self.publishStateLocked()
        }
    }

    public func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            self.publishStateLocked()
        }
    }

    public func resumeIfConfigured() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured else { return }
            if !self.session.isRunning { self.session.startRunning() }
            self.publishStateLocked()
        }
    }

    public func reconfigure(lens: FCLensChoice, isFront: Bool, depthEnabled: Bool) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [weak self] in
                guard let self else { cont.resume(); return }
                let needsDeviceRebuild = !self.isConfigured ||
                    self.currentIsFront != isFront ||
                    self.currentDepthEnabled != depthEnabled ||
                    (!depthEnabled && !isFront && self.physicalDeviceType(for: self.currentLens) != self.physicalDeviceType(for: lens))

                if needsDeviceRebuild {
                    self.configureLocked(lens: lens, isFront: isFront, depthEnabled: depthEnabled)
                } else {
                    self.currentLens = lens
                    if let dev = self.currentDevice {
                        self.applyZoomForCurrentLensLocked(device: dev)
                    }
                }
                if !self.session.isRunning { self.session.startRunning() }
                self.publishStateLocked()
                cont.resume()
            }
        }
    }

    public func applyRotationAngle(_ angle: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentRotationAngle = angle
            if let conn = self.photoOutput.connection(with: .video) {
                if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
                if conn.isVideoMirroringSupported { conn.isVideoMirrored = self.currentIsFront && self.mirrorFront }
            }
        }
    }

    public func currentDeviceSnapshot() -> AVCaptureDevice? {
        stateLock.withLock { currentDevice }
    }

    public func supportedMaxPhotoDimensions() -> [CMVideoDimensions] {
        stateLock.withLock { currentDevice?.activeFormat.supportedMaxPhotoDimensions ?? [] }
    }

    public func isCurrentSceneLowLight() -> Bool {
        stateLock.withLock {
            guard let dev = currentDevice else { return true }
            let dur = CMTimeGetSeconds(dev.exposureDuration)
            return dev.iso >= 250.0 || dur >= (1.0 / 40.0)
        }
    }

    public func clampedManualBracketExposure(durationSeconds: Double) -> FCManualBracketExposure? {
        stateLock.withLock {
            guard let dev = currentDevice, dev.position == .back else { return nil }
            let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
            let maxD = min(1.0, CMTimeGetSeconds(dev.activeFormat.maxExposureDuration))
            let dur = FCMath.clamp(durationSeconds, min: minD, max: maxD)
            let iso = FCMath.clamp(max(dev.iso, 400), min: dev.activeFormat.minISO, max: min(dev.activeFormat.maxISO, 3200))
            return FCManualBracketExposure(duration: CMTimeMakeWithSeconds(dur, preferredTimescale: 1_000_000), iso: iso)
        }
    }

    public func focusAndExpose(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let dev = self.currentDevice else { return }
            do {
                try dev.lockForConfiguration()
                if dev.isFocusPointOfInterestSupported {
                    dev.focusPointOfInterest = devicePoint
                    if dev.isFocusModeSupported(.autoFocus) { dev.focusMode = .autoFocus }
                }
                if dev.isExposurePointOfInterestSupported {
                    dev.exposurePointOfInterest = devicePoint
                    if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                }
                dev.unlockForConfiguration()
            } catch {
                FCLogger.camera.error("Tap focus error: \(error.localizedDescription)")
            }
        }
    }

    public func setExposureBiasAndWait(_ ev: Float) async -> Float {
        await withCheckedContinuation { (cont: CheckedContinuation<Float, Never>) in
            let gate = FCOneShotContinuation<Float>(cont)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.8) {
                gate.resume(returning: 0.0)
            }
            sessionQueue.async { [weak self] in
                guard let self, let dev = self.currentDevice else {
                    gate.resume(returning: 0.0)
                    return
                }
                let prev = dev.exposureTargetBias
                let clamped = FCMath.clamp(ev, min: dev.minExposureTargetBias, max: dev.maxExposureTargetBias)
                do {
                    try dev.lockForConfiguration()
                    dev.setExposureTargetBias(clamped) { [weak self] _ in
                        if let strongSelf = self {
                            strongSelf.sessionQueue.async { strongSelf.publishStateLocked() }
                        }
                        gate.resume(returning: prev)
                    }
                    dev.unlockForConfiguration()
                } catch {
                    FCLogger.camera.error("EV bias error: \(error.localizedDescription)")
                    gate.resume(returning: prev)
                }
            }
        }
    }

    public func setManualExposureAndWait(durationSeconds: Double, targetISO: Float? = nil) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let gate = FCOneShotContinuation<Bool>(cont)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0) {
                gate.resume(returning: false)
            }
            sessionQueue.async { [weak self] in
                guard let self, let dev = self.currentDevice,
                      dev.position == .back,
                      dev.isExposureModeSupported(.custom) else {
                    gate.resume(returning: false)
                    return
                }
                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let maxD = min(1.0, CMTimeGetSeconds(dev.activeFormat.maxExposureDuration))
                let clampedDur = FCMath.clamp(durationSeconds, min: minD, max: maxD)
                let cmDur = CMTimeMakeWithSeconds(clampedDur, preferredTimescale: 1_000_000)
                let isoVal: Float
                if let targetISO {
                    isoVal = FCMath.clamp(targetISO, min: dev.activeFormat.minISO, max: dev.activeFormat.maxISO)
                } else {
                    isoVal = FCMath.clamp(max(dev.iso, 400), min: dev.activeFormat.minISO, max: min(dev.activeFormat.maxISO, 3200))
                }
                do {
                    try dev.lockForConfiguration()
                    dev.setExposureModeCustom(duration: cmDur, iso: isoVal) { [weak self] _ in
                        if let strongSelf = self {
                            strongSelf.sessionQueue.async { strongSelf.publishStateLocked() }
                        }
                        gate.resume(returning: true)
                    }
                    dev.unlockForConfiguration()
                } catch {
                    FCLogger.camera.error("Manual exposure error: \(error.localizedDescription)")
                    gate.resume(returning: false)
                }
            }
        }
    }

    public func restoreContinuousAutoExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let dev = self.currentDevice else { return }
            do {
                try dev.lockForConfiguration()
                if dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
                dev.setExposureTargetBias(0.0, completionHandler: nil)
                dev.unlockForConfiguration()
                self.publishStateLocked()
            } catch {
                FCLogger.camera.error("Restore AE error: \(error.localizedDescription)")
            }
        }
    }

    private func configureLocked(lens: FCLensChoice, isFront: Bool, depthEnabled: Bool) {
        session.beginConfiguration()

        if !depthEnabled && session.outputs.contains(photoOutput) {
            photoOutput.enabledSemanticSegmentationMatteTypes = []
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = false
            photoOutput.isDepthDataDeliveryEnabled = false
        }

        if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        }

        if let existing = activeInput {
            session.removeInput(existing)
            activeInput = nil
        }

        guard let device = pickDevice(lens: lens, isFront: isFront, depthEnabled: depthEnabled),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            FCLogger.camera.error("Could not configure camera input for lens=\(lens.rawValue) front=\(isFront)")
            isConfigured = false
            session.commitConfiguration()
            return
        }

        session.addInput(input)
        activeInput = input
        currentLens = lens
        currentIsFront = isFront
        currentDepthEnabled = depthEnabled
        stateLock.withLock { currentDevice = device }

        if depthEnabled {
            configureDepthFormatLocked(for: device)
        } else if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        }

        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }

        photoOutput.maxPhotoQualityPrioritization = .quality
        photoOutput.isAppleProRAWEnabled = false
        photoOutput.isLivePhotoCaptureEnabled = false
        photoOutput.isAutoDeferredPhotoDeliveryEnabled = false

        let canDepth = depthEnabled && photoOutput.isDepthDataDeliverySupported
        photoOutput.isDepthDataDeliveryEnabled = canDepth
        let canMatte = canDepth && photoOutput.isPortraitEffectsMatteDeliverySupported
        photoOutput.isPortraitEffectsMatteDeliveryEnabled = canMatte
        photoOutput.enabledSemanticSegmentationMatteTypes = canMatte
            ? photoOutput.availableSemanticSegmentationMatteTypes
            : []

        if let maxDim = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
            Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
        }), maxDim.width > 0 {
            photoOutput.maxPhotoDimensions = maxDim
        }

        if let conn = photoOutput.connection(with: .video) {
            if conn.isVideoRotationAngleSupported(currentRotationAngle) {
                conn.videoRotationAngle = currentRotationAngle
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = isFront && mirrorFront
            }
        }

        session.commitConfiguration()

        applyZoomForCurrentLensLocked(device: device)
        isConfigured = true
    }

    private func configureDepthFormatLocked(for device: AVCaptureDevice) {
        let depthFormats = device.formats.filter { !$0.supportedDepthDataFormats.isEmpty }
        let photo43 = depthFormats.filter { fmt in
            let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            guard d.height > 0 else { return false }
            return abs((Double(d.width) / Double(d.height)) - (4.0 / 3.0)) < 0.08
        }
        let pool = photo43.isEmpty ? depthFormats : photo43
        guard let best = pool.max(by: { a, b in
            let am = a.supportedMaxPhotoDimensions.map { Int64($0.width) * Int64($0.height) }.max() ?? 0
            let bm = b.supportedMaxPhotoDimensions.map { Int64($0.width) * Int64($0.height) }.max() ?? 0
            if am != bm { return am < bm }
            let av = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let bv = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int64(av.width) * Int64(av.height) < Int64(bv.width) * Int64(bv.height)
        }) else { return }

        let bestDepth = best.supportedDepthDataFormats.max { a, b in
            let ad = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let bd = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int64(ad.width) * Int64(ad.height) < Int64(bd.width) * Int64(bd.height)
        }
        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            device.activeDepthDataFormat = bestDepth
            device.unlockForConfiguration()
        } catch {
            FCLogger.camera.error("Depth format error: \(error.localizedDescription)")
        }
    }

    private func physicalDeviceType(for lens: FCLensChoice) -> AVCaptureDevice.DeviceType {
        switch lens {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide, .crop2x: return .builtInWideAngleCamera
        case .tele4x: return .builtInTelephotoCamera
        }
    }

    private func pickDevice(lens: FCLensChoice, isFront: Bool, depthEnabled: Bool) -> AVCaptureDevice? {
        if isFront {
            if depthEnabled,
               let td = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) {
                return td
            }
            return AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }

        if depthEnabled {
            let depthTypes: [AVCaptureDevice.DeviceType] = [
                .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInLiDARDepthCamera
            ]
            for t in depthTypes {
                if let dev = AVCaptureDevice.default(t, for: .video, position: .back),
                   dev.formats.contains(where: { !$0.supportedDepthDataFormats.isEmpty }) {
                    return dev
                }
            }
        }

        let desired = physicalDeviceType(for: lens)
        return AVCaptureDevice.default(desired, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    private func applyZoomForCurrentLensLocked(device: AVCaptureDevice) {
        let targetZoom: CGFloat
        if device.position == .front {
            targetZoom = max(1.0, device.minAvailableVideoZoomFactor)
        } else if device.isVirtualDevice {
            let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            let mainSwitch = switches.first ?? 2.0
            let teleSwitch = switches.count >= 2 ? switches[1] : (mainSwitch * 4.0)
            switch currentLens {
            case .ultraWide: targetZoom = max(1.0, device.minAvailableVideoZoomFactor)
            case .wide: targetZoom = mainSwitch
            case .crop2x: targetZoom = mainSwitch * 2.0
            case .tele4x: targetZoom = teleSwitch
            }
        } else {
            switch currentLens {
            case .crop2x: targetZoom = 2.0
            default: targetZoom = max(1.0, device.minAvailableVideoZoomFactor)
            }
        }

        let clamped = FCMath.clamp(targetZoom, min: device.minAvailableVideoZoomFactor, max: min(device.maxAvailableVideoZoomFactor, 25.0))
        do {
            try device.lockForConfiguration()
            device.cancelVideoZoomRamp()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
        } catch {
            FCLogger.camera.error("Zoom error: \(error.localizedDescription)")
        }
    }

    private func publishStateLocked() {
        let dev = currentDevice
        let hasBayer = photoOutput.availableRawPhotoPixelFormatTypes.contains {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }
        let label: String
        if currentIsFront {
            label = "Front TrueDepth"
        } else if currentDepthEnabled {
            label = "\(currentLens.rawValue) Portrait (\(currentLens.focalLabel))"
        } else {
            label = "\(currentLens.rawValue) \(currentLens.focalLabel)"
        }

        let snap = FCCameraStateSnapshot(
            isRunning: session.isRunning,
            isAuthorized: AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
            activeLens: currentLens,
            isFrontCamera: currentIsFront,
            isDepthSessionActive: currentDepthEnabled,
            supportsBayerRAW: hasBayer,
            supportsDepthDelivery: photoOutput.isDepthDataDeliveryEnabled,
            activeCameraLabel: label,
            zoomFactor: dev?.videoZoomFactor ?? 1.0,
            currentISO: dev?.iso ?? 100,
            currentShutterSeconds: dev.map { CMTimeGetSeconds($0.exposureDuration) } ?? (1.0 / 120.0),
            exposureBias: dev?.exposureTargetBias ?? 0.0,
            minExposureBias: dev?.minExposureTargetBias ?? -3.0,
            maxExposureBias: dev?.maxExposureTargetBias ?? 3.0,
            activeCaptureRotationAngle: currentRotationAngle
        )
        onStateChanged?(snap)
    }
}

public final class FCOneShotContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = FCLock()
    private var resumed = false
    private let continuation: CheckedContinuation<T, Never>
    public init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
    public func resume(returning value: T) {
        let shouldResume = lock.withLock { () -> Bool in
            guard !resumed else { return false }
            resumed = true
            return true
        }
        if shouldResume { continuation.resume(returning: value) }
    }
}

@MainActor
public final class FCCameraEngine: ObservableObject {
    public let controller = FCCameraController()

    @Published public private(set) var state = FCCameraStateSnapshot()
    @Published public private(set) var authorizationMessage: String? = nil

    public var session: AVCaptureSession { controller.session }
    public var photoOutput: AVCapturePhotoOutput { controller.photoOutput }

    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var captureRotObs: NSKeyValueObservation?
    private var previewRotObs: NSKeyValueObservation?

    public weak var attachedPreviewLayer: AVCaptureVideoPreviewLayer? {
        didSet { refreshRotationCoordinator() }
    }

    public init() {
        controller.onStateChanged = { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let needsCoordRefresh = (self.rotationCoordinator == nil) ||
                    (self.state.isFrontCamera != snap.isFrontCamera) ||
                    (self.state.isDepthSessionActive != snap.isDepthSessionActive) ||
                    (self.state.activeLens != snap.activeLens)
                self.state = snap
                if needsCoordRefresh {
                    self.refreshRotationCoordinator()
                }
            }
        }
    }

    public func requestPermissionsAndStart(lens: FCLensChoice, isFront: Bool, depthEnabled: Bool) async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            controller.start(lens: lens, isFront: isFront, depthEnabled: depthEnabled)
        case .notDetermined:
            let ok = await AVCaptureDevice.requestAccess(for: .video)
            if ok {
                controller.start(lens: lens, isFront: isFront, depthEnabled: depthEnabled)
            } else {
                authorizationMessage = "Camera permission denied. Enable in Settings > Privacy > Camera."
            }
        default:
            authorizationMessage = "Camera permission denied. Enable in Settings > Privacy > Camera."
        }
    }

    public func reconfigure(lens: FCLensChoice, isFront: Bool, depthEnabled: Bool) async {
        await controller.reconfigure(lens: lens, isFront: isFront, depthEnabled: depthEnabled)
        refreshRotationCoordinator()
    }

    public func stop() { controller.stop() }
    public func resumeIfConfigured() { controller.resumeIfConfigured() }
    public func focusAndExpose(at devicePoint: CGPoint) { controller.focusAndExpose(at: devicePoint) }
    public func setExposureBiasAndWait(_ ev: Float) async -> Float { await controller.setExposureBiasAndWait(ev) }
    public func setManualExposureAndWait(durationSeconds: Double, targetISO: Float? = nil) async -> Bool {
        await controller.setManualExposureAndWait(durationSeconds: durationSeconds, targetISO: targetISO)
    }
    public func restoreContinuousAutoExposure() { controller.restoreContinuousAutoExposure() }
    public func supportedMaxPhotoDimensions() -> [CMVideoDimensions] { controller.supportedMaxPhotoDimensions() }
    public func isCurrentSceneLowLight() -> Bool { controller.isCurrentSceneLowLight() }
    public func clampedManualBracketExposure(durationSeconds: Double) -> FCManualBracketExposure? {
        controller.clampedManualBracketExposure(durationSeconds: durationSeconds)
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let conn = attachedPreviewLayer?.connection else { return }
        if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = state.isFrontCamera
        }
    }

    private func refreshRotationCoordinator() {
        captureRotObs?.invalidate()
        previewRotObs?.invalidate()
        guard let dev = controller.currentDeviceSnapshot() else { return }
        let coord = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: attachedPreviewLayer)
        rotationCoordinator = coord

        controller.applyRotationAngle(coord.videoRotationAngleForHorizonLevelCapture)
        applyPreviewRotation(coord.videoRotationAngleForHorizonLevelPreview)

        captureRotObs = coord.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, ch in
            guard let angle = ch.newValue else { return }
            Task { @MainActor [weak self] in
                self?.controller.applyRotationAngle(angle)
            }
        }
        previewRotObs = coord.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, ch in
            guard let angle = ch.newValue else { return }
            Task { @MainActor [weak self] in
                self?.applyPreviewRotation(angle)
            }
        }
    }
}
