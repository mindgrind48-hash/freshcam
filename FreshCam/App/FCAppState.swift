import Foundation
import SwiftUI
import CoreImage
import AVFoundation

@MainActor
public final class FCAppState: ObservableObject {
    public let camera = FCCameraEngine()
    public let renderer = FCMetalRenderer()
    public let rawEngine = FCRawEngine()
    public let hdrEngine: FCHDRFusionEngine
    public let nightEngine: FCNightSightEngine
    public let editorEngine: FCEditorEngine
    public let library = FCPhotoLibraryEngine()
    public let motion = FCMotionAnalyzer()
    public let captureEngine: FCCaptureEngine

    // Primary Capture Controls
    @Published public var mode: FCCameraMode = .photo
    @Published public var hdrMode: FCHDRMode = .hdrEnhanced
    @Published public var frameCount: FCFrameCount = .six
    @Published public var nightShutter: FCNightShutterOption = .auto
    @Published public var combinePortraitWithNightSight: Bool = false
    @Published public var lens: FCLensChoice = .wide
    @Published public var isFrontCamera: Bool = false
    @Published public var flashMode: FCFlashMode = .off
    @Published public var recipe = FCEditRecipe()

    // UI State
    @Published public var isCapturing: Bool = false
    @Published public var captureProgress: FCCaptureProgress? = nil
    @Published public var toastMessage: String? = nil
    @Published public var showingGallery: Bool = false
    @Published public var showingControlsSheet: Bool = false
    @Published public var focusReticlePoint: CGPoint? = nil

    private var toastTask: Task<Void, Never>?

    public init() {
        let rend = self.renderer
        let raw = self.rawEngine
        let hdr = FCHDRFusionEngine(renderer: rend, rawEngine: raw)
        self.hdrEngine = hdr
        self.nightEngine = FCNightSightEngine(renderer: rend, hdrEngine: hdr)
        self.editorEngine = FCEditorEngine(renderer: rend)
        self.captureEngine = FCCaptureEngine(photoOutput: self.camera.photoOutput)
    }

    public func onAppear() {
        Task {
            await camera.requestPermissionsAndStart(
                lens: lens,
                isFront: isFrontCamera,
                depthEnabled: shouldUseHardwareDepthSession
            )
        }
    }

    public func onDisappear() {
        motion.stop()
        camera.stop()
    }

    /// Hardware depth session activates ONLY in Portrait mode (NOT Photo/HDR/Night Sight!),
    /// guaranteeing genuine 12MP Bayer RAW stays available on all 3 back cameras!
    public var shouldUseHardwareDepthSession: Bool {
        mode == .portrait
    }

    public func selectMode(_ newMode: FCCameraMode) {
        guard !isCapturing, newMode != mode else { return }
        FCHaptics.tick()
        mode = newMode
        if newMode == .nightSight {
            motion.start()
        } else {
            motion.stop()
        }
        recipe.portraitEnabled = (newMode == .portrait) || (newMode == .nightSight && combinePortraitWithNightSight)
        Task {
            await camera.reconfigure(lens: lens, isFront: isFrontCamera, depthEnabled: shouldUseHardwareDepthSession)
        }
    }

    public func selectLens(_ newLens: FCLensChoice) {
        guard !isCapturing else { return }
        FCHaptics.tick()
        isFrontCamera = false
        lens = newLens
        Task {
            await camera.reconfigure(lens: newLens, isFront: false, depthEnabled: shouldUseHardwareDepthSession)
        }
    }

    public func toggleFrontBackCamera() {
        guard !isCapturing else { return }
        FCHaptics.tick()
        isFrontCamera.toggle()
        Task {
            await camera.reconfigure(lens: lens, isFront: isFrontCamera, depthEnabled: shouldUseHardwareDepthSession)
        }
    }

    public func togglePortraitWithNightSight() {
        combinePortraitWithNightSight.toggle()
        if mode == .nightSight {
            recipe.portraitEnabled = combinePortraitWithNightSight
        }
        FCHaptics.tick()
    }

    public func toggleFaceSmoothing() {
        recipe.faceSmoothingEnabled.toggle()
        FCHaptics.tick()
        showToast(recipe.faceSmoothingEnabled ? "Face Smoothing ON (Pores Preserved)" : "Face Smoothing OFF")
    }

    public func handleTapToFocus(viewPoint: CGPoint, devicePoint: CGPoint) {
        focusReticlePoint = viewPoint
        camera.focusAndExpose(at: devicePoint)
        FCHaptics.tick()
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if self.focusReticlePoint == viewPoint {
                self.focusReticlePoint = nil
            }
        }
    }

    public func triggerShutter() {
        guard !isCapturing else { return }
        isCapturing = true
        FCHaptics.shutter()

        var captureRecipe = recipe
        captureRecipe.portraitEnabled = (mode == .portrait) || (mode == .nightSight && combinePortraitWithNightSight)

        let req = FCCaptureRequest(
            mode: mode,
            hdrMode: hdrMode,
            frameCount: frameCount,
            nightShutter: nightShutter,
            combinePortraitWithNightSight: combinePortraitWithNightSight,
            lens: lens,
            isFrontCamera: isFrontCamera,
            flashMode: flashMode,
            recipe: captureRecipe
        )

        Task {
            await executeCapture(req)
        }
    }

    private func executeCapture(_ req: FCCaptureRequest) async {
        defer {
            isCapturing = false
            captureProgress = nil
            camera.restoreContinuousAutoExposure()
        }

        do {
            let dims = camera.supportedMaxPhotoDimensions()
            let lensLabel = req.isFrontCamera ? "Front" : "\(req.lens.rawValue) (\(req.lens.focalLabel))"

            // =========================================================================
            // MODE 1: ZERO-PROCESS BAYER RAW (Pure 12MP DNG for full later editing)
            // =========================================================================
            if req.mode == .rawZero {
                captureProgress = FCCaptureProgress(stage: "Capturing 12MP Bayer RAW…", fraction: 0.35)
                let frame = try await captureEngine.captureSinglePhoto(
                    preferBayerRAW: !req.isFrontCamera,
                    flashMode: req.flashMode,
                    enableDepthAndMattes: false,
                    supportedDimensions: dims
                )
                captureProgress = FCCaptureProgress(stage: "Developing Zero-Process Preview…", fraction: 0.75)

                let baseLinear: CIImage
                if let dng = frame.rawDNGData, let dev = rawEngine.developZeroProcess(data: dng) {
                    baseLinear = dev
                } else if let proc = frame.processedData,
                          let ci = CIImage(data: proc, options: [.applyOrientationProperty: true]) {
                    baseLinear = ci
                } else {
                    throw FCCaptureError.encodingFailed
                }

                var zeroRecipe = req.recipe
                zeroRecipe.captureSharpening = 0.0
                let pair = editorEngine.renderPair(linearInput: baseLinear, recipe: zeroRecipe)
                guard let exported = editorEngine.stylesBridge.encodeHybridHEIC(
                    sdrBaseImage: pair.sdrBaseImage,
                    linearHDRImage: pair.linearHDRImage,
                    metadata: frame.metadata,
                    embedAdaptiveHDRGainMap: req.recipe.embedAdaptiveHDRGainMap,
                    unlockStyles3: req.recipe.unlockStyles3OnExport
                ) else {
                    throw FCCaptureError.encodingFailed
                }

                let origData = frame.rawDNGData ?? frame.processedData ?? exported.data
                let origExt = (frame.rawDNGData != nil) ? "dng" : "heic"
                _ = try await library.saveNewCapture(
                    displayHEIC: exported.data,
                    originalData: origData,
                    originalExtension: origExt,
                    rawDNGData: frame.rawDNGData,
                    modeLabel: "Zero RAW",
                    lensLabel: lensLabel,
                    pipelineBadge: frame.rawDNGData != nil ? "12MP Bayer DNG" : "Zero HEIC",
                    hasHDRGainMap: exported.hasAdaptiveHDRGainMap,
                    hasPortraitDepth: false,
                    hasStyles3: exported.hasStyles3,
                    recipe: zeroRecipe
                )
                FCHaptics.success()
                showToast("Saved \(frame.rawDNGData != nil ? "Zero-Process DNG" : "Zero HEIC") · \(exported.statusNote)")
                return
            }

            // =========================================================================
            // MODE 2: PORTRAIT (Hardware 4x Stereo Depth + Face/Skin/Hair Mattes + ZEISS Bokeh + Styles 3)
            // =========================================================================
            if req.mode == .portrait {
                captureProgress = FCCaptureProgress(stage: "Capturing \(lensLabel) Portrait Depth…", fraction: 0.30)
                let depthFrame = try await captureEngine.captureSinglePhoto(
                    preferBayerRAW: false,
                    flashMode: req.flashMode,
                    enableDepthAndMattes: true,
                    supportedDimensions: dims
                )

                guard let procData = depthFrame.processedData,
                      let baseCI = CIImage(data: procData, options: [.applyOrientationProperty: true]) else {
                    throw FCCaptureError.encodingFailed
                }

                captureProgress = FCCaptureProgress(stage: "Rendering \(req.recipe.bokehStyle.rawValue) Bokeh & Skin…", fraction: 0.70)
                let pair = editorEngine.renderPair(
                    linearInput: baseCI,
                    recipe: req.recipe,
                    depthData: depthFrame.depthData,
                    hardwareSkinMatte: depthFrame.skinMatteCI,
                    hardwareHairMatte: depthFrame.hairMatteCI,
                    hardwarePortraitMatte: depthFrame.portraitMatteCI,
                    preferOpticalMetalBokeh: (req.recipe.bokehStyle != .circular)
                )

                captureProgress = FCCaptureProgress(stage: "Embedding Depth, Gain Map & Styles 3…", fraction: 0.90)
                guard let exported = editorEngine.stylesBridge.encodeHybridHEIC(
                    sdrBaseImage: pair.sdrBaseImage,
                    linearHDRImage: pair.linearHDRImage,
                    metadata: depthFrame.metadata,
                    depthData: depthFrame.depthData,
                    portraitEffectsMatte: depthFrame.portraitEffectsMatte,
                    semanticMattes: depthFrame.semanticMattes,
                    embedAdaptiveHDRGainMap: req.recipe.embedAdaptiveHDRGainMap,
                    unlockStyles3: req.recipe.unlockStyles3OnExport
                ) else {
                    throw FCCaptureError.encodingFailed
                }

                _ = try await library.saveNewCapture(
                    displayHEIC: exported.data,
                    originalData: procData,
                    originalExtension: "heic",
                    rawDNGData: nil,
                    modeLabel: "Portrait",
                    lensLabel: lensLabel,
                    pipelineBadge: depthFrame.depthData != nil ? "\(req.lens.rawValue) Depth + \(req.recipe.bokehStyle.rawValue)" : "Portrait \(req.recipe.bokehStyle.rawValue)",
                    hasHDRGainMap: exported.hasAdaptiveHDRGainMap,
                    hasPortraitDepth: exported.hasPortraitDepth,
                    hasStyles3: exported.hasStyles3,
                    recipe: req.recipe
                )
                FCHaptics.success()
                showToast("Saved Portrait · \(exported.statusNote)")
                return
            }

            // =========================================================================
            // MODE 3: NIGHT SIGHT (Back 12MP Bayer RAW + Front iOS 27 EV Bias + Optional Portrait Bokeh!)
            // =========================================================================
            if req.mode == .nightSight {
                let targetCount = req.frameCount.rawValue
                var appliedFrontBias = false

                if req.isFrontCamera {
                    // Confirmed iOS 27 TrueDepth workaround: setExposureTargetBias works while setExposureModeCustom is ignored!
                    captureProgress = FCCaptureProgress(stage: "Boosting Front Exposure (+3.0 EV)…", fraction: 0.12)
                    _ = await camera.setExposureBiasAndWait(3.0)
                    appliedFrontBias = true
                } else {
                    let chosenShutter = req.nightShutter.seconds ?? motion.recommendedNightShutterSeconds(isTelephoto: req.lens == .tele4x)
                    if req.nightShutter != .auto {
                        captureProgress = FCCaptureProgress(stage: "Locking \(req.nightShutter.rawValue) Shutter…", fraction: 0.12)
                        _ = await camera.setManualExposureAndWait(durationSeconds: chosenShutter)
                    }
                }

                let schedule = req.isFrontCamera
                    ? Array(repeating: Float(0.0), count: targetCount)
                    : FCMath.exposureSchedule(mode: .hdrEnhanced, count: targetCount)

                captureProgress = FCCaptureProgress(stage: "Capturing Night Sight (0/\(targetCount))…", fraction: 0.20)
                let frames = try await captureEngine.captureMultiFrameBurst(
                    evSchedule: schedule,
                    preferBayerRAW: !req.isFrontCamera,
                    supportedDimensions: dims
                ) { [weak self] done, total in
                    Task { @MainActor [weak self] in
                        let frac = 0.20 + 0.45 * (Double(done) / Double(max(total, 1)))
                        self?.captureProgress = FCCaptureProgress(stage: "Capturing Night Sight (\(done)/\(total))…", fraction: frac)
                    }
                }

                if appliedFrontBias {
                    camera.restoreContinuousAutoExposure()
                }

                captureProgress = FCCaptureProgress(stage: "Merging & Brightening Night Sight…", fraction: 0.72)
                guard let nightOut = nightEngine.processNightBurst(frames: frames, isFrontCamera: req.isFrontCamera) else {
                    throw FCCaptureError.encodingFailed
                }

                // If Portrait + Night Sight is enabled, run Vision segmentation DIRECTLY on the merged,
                // brightened frame + premultiplied Metal optical bokeh -> ZERO edge artifacts!
                let stageLabel = req.combinePortraitWithNightSight
                    ? "Applying Halo-Free Night Portrait Bokeh…"
                    : "AgX DSLR Tone Map & Adaptive HDR…"
                captureProgress = FCCaptureProgress(stage: stageLabel, fraction: 0.86)

                var nightRecipe = req.recipe
                nightRecipe.portraitEnabled = req.combinePortraitWithNightSight
                let pair = editorEngine.renderPair(
                    linearInput: nightOut.linearHDRImage,
                    recipe: nightRecipe,
                    preferOpticalMetalBokeh: true
                )

                let refFrame = frames.first
                guard let exported = editorEngine.stylesBridge.encodeHybridHEIC(
                    sdrBaseImage: pair.sdrBaseImage,
                    linearHDRImage: pair.linearHDRImage,
                    metadata: refFrame?.metadata ?? [:],
                    embedAdaptiveHDRGainMap: req.recipe.embedAdaptiveHDRGainMap,
                    unlockStyles3: req.recipe.unlockStyles3OnExport
                ) else {
                    throw FCCaptureError.encodingFailed
                }

                let origData = refFrame?.rawDNGData ?? exported.data
                let origExt = (refFrame?.rawDNGData != nil) ? "dng" : "heic"
                let badge = req.combinePortraitWithNightSight ? "\(nightOut.summary) + Portrait" : nightOut.summary

                _ = try await library.saveNewCapture(
                    displayHEIC: exported.data,
                    originalData: origData,
                    originalExtension: origExt,
                    rawDNGData: refFrame?.rawDNGData,
                    modeLabel: req.combinePortraitWithNightSight ? "Night Portrait" : "Night Sight",
                    lensLabel: lensLabel,
                    pipelineBadge: badge,
                    hasHDRGainMap: exported.hasAdaptiveHDRGainMap,
                    hasPortraitDepth: false,
                    hasStyles3: exported.hasStyles3,
                    recipe: nightRecipe
                )
                FCHaptics.success()
                showToast("Saved \(badge) · \(exported.statusNote)")
                return
            }

            // =========================================================================
            // MODE 4: PHOTO (Off / HDR+ / HDR+ Enhanced with 3..12 Frame 12MP Bayer RAW RCD Merge!)
            // =========================================================================
            let linearHDR: CIImage
            let refMeta: [String: Any]
            let savedDNG: Data?
            let badge: String

            if req.hdrMode == .off {
                captureProgress = FCCaptureProgress(stage: "Capturing Photo…", fraction: 0.35)
                let frame = try await captureEngine.captureSinglePhoto(
                    preferBayerRAW: !req.isFrontCamera,
                    flashMode: req.flashMode,
                    enableDepthAndMattes: false,
                    supportedDimensions: dims
                )
                refMeta = frame.metadata
                savedDNG = frame.rawDNGData
                if let dng = frame.rawDNGData, let dev = rawEngine.developZeroProcess(data: dng) {
                    linearHDR = dev
                    badge = "Single RAW"
                } else if let proc = frame.processedData,
                          let ci = CIImage(data: proc, options: [.applyOrientationProperty: true]) {
                    linearHDR = ci
                    badge = "Single HEIC"
                } else {
                    throw FCCaptureError.encodingFailed
                }
            } else {
                let schedule = FCMath.exposureSchedule(mode: req.hdrMode, count: req.frameCount.rawValue)
                captureProgress = FCCaptureProgress(stage: "Capturing \(req.hdrMode.shortLabel) (0/\(schedule.count))…", fraction: 0.15)
                let frames = try await captureEngine.captureMultiFrameBurst(
                    evSchedule: schedule,
                    preferBayerRAW: !req.isFrontCamera,
                    supportedDimensions: dims
                ) { [weak self] done, total in
                    Task { @MainActor [weak self] in
                        let frac = 0.15 + 0.45 * (Double(done) / Double(max(total, 1)))
                        self?.captureProgress = FCCaptureProgress(stage: "Capturing \(req.hdrMode.shortLabel) (\(done)/\(total))…", fraction: frac)
                    }
                }

                captureProgress = FCCaptureProgress(stage: "Bayer RCD Merge & Highlight Recovery…", fraction: 0.70)
                guard let merged = hdrEngine.mergeBurst(frames: frames, hdrMode: req.hdrMode) else {
                    throw FCCaptureError.encodingFailed
                }
                linearHDR = merged.linearHDRImage
                refMeta = frames.first?.metadata ?? [:]
                savedDNG = frames.first?.rawDNGData
                badge = merged.pipelineSummary
            }

            captureProgress = FCCaptureProgress(stage: "AgX DSLR Tone Map & Adaptive HDR Export…", fraction: 0.88)
            let pair = editorEngine.renderPair(linearInput: linearHDR, recipe: req.recipe)
            guard let exported = editorEngine.stylesBridge.encodeHybridHEIC(
                sdrBaseImage: pair.sdrBaseImage,
                linearHDRImage: pair.linearHDRImage,
                metadata: refMeta,
                embedAdaptiveHDRGainMap: req.recipe.embedAdaptiveHDRGainMap,
                unlockStyles3: req.recipe.unlockStyles3OnExport
            ) else {
                throw FCCaptureError.encodingFailed
            }

            let origData = savedDNG ?? exported.data
            let origExt = (savedDNG != nil) ? "dng" : "heic"
            _ = try await library.saveNewCapture(
                displayHEIC: exported.data,
                originalData: origData,
                originalExtension: origExt,
                rawDNGData: savedDNG,
                modeLabel: req.hdrMode == .off ? "Photo" : req.hdrMode.shortLabel,
                lensLabel: lensLabel,
                pipelineBadge: badge,
                hasHDRGainMap: exported.hasAdaptiveHDRGainMap,
                hasPortraitDepth: false,
                hasStyles3: exported.hasStyles3,
                recipe: req.recipe
            )
            FCHaptics.success()
            showToast("Saved \(badge) · \(exported.statusNote)")
        } catch {
            FCHaptics.error()
            showToast("Capture error: \(error.localizedDescription)")
        }
    }

    public func showToast(_ text: String) {
        toastMessage = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled {
                self.toastMessage = nil
            }
        }
    }
}
