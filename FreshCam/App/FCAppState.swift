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
        var modifiedExposure = false
        defer {
            isCapturing = false
            captureProgress = nil
            if modifiedExposure {
                camera.restoreContinuousAutoExposure()
            }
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
                let isRAW = (frame.rawDNGData != nil)
                let engine = editorEngine
                let baseBox = FCSendableBox(baseLinear)
                let frameBox = FCSendableBox(frame)
                let rec = zeroRecipe
                guard let exported = await Task.detached(priority: .userInitiated) { () -> FCExportedHEIC? in
                    let pair = engine.renderPair(linearInput: baseBox.value, recipe: rec, isSceneReferredLinear: isRAW)
                    return engine.stylesBridge.encodeHybridHEIC(
                        sdrBaseImage: pair.sdrBaseImage,
                        linearHDRImage: isRAW ? pair.linearHDRImage : nil,
                        metadata: frameBox.value.metadata,
                        embedAdaptiveHDRGainMap: rec.embedAdaptiveHDRGainMap && isRAW,
                        unlockStyles3: rec.unlockStyles3OnExport
                    )
                }.value else {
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
                let engine = editorEngine
                let baseBox = FCSendableBox(baseCI)
                let dfBox = FCSendableBox(depthFrame)
                let rec = req.recipe
                guard let exported = await Task.detached(priority: .userInitiated) { () -> FCExportedHEIC? in
                    let df = dfBox.value
                    let pair = engine.renderPair(
                        linearInput: baseBox.value,
                        recipe: rec,
                        depthData: df.depthData,
                        hardwareSkinMatte: df.skinMatteCI,
                        hardwareHairMatte: df.hairMatteCI,
                        hardwarePortraitMatte: df.portraitMatteCI,
                        preferOpticalMetalBokeh: (rec.bokehStyle != .circular),
                        isSceneReferredLinear: false
                    )
                    return engine.stylesBridge.encodeHybridHEIC(
                        sdrBaseImage: pair.sdrBaseImage,
                        linearHDRImage: nil,
                        metadata: df.metadata,
                        depthData: df.depthData,
                        portraitEffectsMatte: df.portraitEffectsMatte,
                        semanticMattes: df.semanticMattes,
                        embedAdaptiveHDRGainMap: false,
                        unlockStyles3: rec.unlockStyles3OnExport
                    )
                }.value else {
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

                var manualBracketExp: (duration: CMTime, iso: Float)? = nil
                if req.isFrontCamera {
                    captureProgress = FCCaptureProgress(stage: "Boosting Front Exposure (+3.0 EV)…", fraction: 0.12)
                    _ = await camera.setExposureBiasAndWait(3.0)
                    appliedFrontBias = true
                    modifiedExposure = true
                } else if let fixedShutter = req.nightShutter.seconds {
                    captureProgress = FCCaptureProgress(stage: "Locking \(req.nightShutter.rawValue) Shutter…", fraction: 0.12)
                    _ = await camera.setManualExposureAndWait(durationSeconds: fixedShutter)
                    manualBracketExp = camera.clampedManualBracketExposure(durationSeconds: fixedShutter)
                    modifiedExposure = true
                }

                let schedule = (req.isFrontCamera || manualBracketExp != nil)
                    ? Array(repeating: Float(0.0), count: targetCount)
                    : FCMath.exposureSchedule(mode: .hdrEnhanced, count: targetCount)

                captureProgress = FCCaptureProgress(stage: "Capturing Night Sight (0/\(targetCount))…", fraction: 0.20)
                let frames = try await captureEngine.captureMultiFrameBurst(
                    evSchedule: schedule,
                    preferBayerRAW: !req.isFrontCamera,
                    supportedDimensions: dims,
                    manualExposure: manualBracketExp
                ) { [weak self] done, total in
                    Task { @MainActor [weak self] in
                        let frac = 0.20 + 0.45 * (Double(done) / Double(max(total, 1)))
                        self?.captureProgress = FCCaptureProgress(stage: "Capturing Night Sight (\(done)/\(total))…", fraction: frac)
                    }
                }

                if appliedFrontBias {
                    camera.restoreContinuousAutoExposure()
                    modifiedExposure = false
                }

                captureProgress = FCCaptureProgress(stage: "Merging & Brightening Night Sight…", fraction: 0.72)
                let nEngine = nightEngine
                let eEngine = editorEngine
                var nightRecipe = req.recipe
                nightRecipe.portraitEnabled = req.combinePortraitWithNightSight
                let finalNightRecipe = nightRecipe
                let isFront = req.isFrontCamera
                let refFrame = frames.first(where: { $0.rawDNGData != nil }) ?? frames.first
                let refFrameBox = FCSendableBox(refFrame)

                let processedNight = await Task.detached(priority: .userInitiated) { () -> (out: FCNightSightOutput, exported: FCExportedHEIC)? in
                    guard let nightOut = nEngine.processNightBurst(frames: frames, isFrontCamera: isFront) else {
                        return nil
                    }
                    let isSceneLinear = nightOut.usedBayerMosaic || (refFrameBox.value?.rawDNGData != nil)
                    let pair = eEngine.renderPair(
                        linearInput: nightOut.linearHDRImage,
                        recipe: finalNightRecipe,
                        preferOpticalMetalBokeh: true,
                        isSceneReferredLinear: isSceneLinear
                    )
                    guard let exported = eEngine.stylesBridge.encodeHybridHEIC(
                        sdrBaseImage: pair.sdrBaseImage,
                        linearHDRImage: isSceneLinear ? pair.linearHDRImage : nil,
                        metadata: refFrameBox.value?.metadata ?? [:],
                        embedAdaptiveHDRGainMap: finalNightRecipe.embedAdaptiveHDRGainMap && isSceneLinear,
                        unlockStyles3: finalNightRecipe.unlockStyles3OnExport
                    ) else {
                        return nil
                    }
                    return (nightOut, exported)
                }.value

                guard let processedNight else {
                    throw FCCaptureError.encodingFailed
                }
                let nightOut = processedNight.out
                let exported = processedNight.exported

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
                let hEngine = hdrEngine
                let modeForMerge = req.hdrMode
                guard let merged = await Task.detached(priority: .userInitiated) {
                    hEngine.mergeBurst(frames: frames, hdrMode: modeForMerge)
                }.value else {
                    throw FCCaptureError.encodingFailed
                }
                linearHDR = merged.linearHDRImage
                let bestRef = frames.first(where: { $0.rawDNGData != nil }) ?? frames.first
                refMeta = bestRef?.metadata ?? [:]
                savedDNG = bestRef?.rawDNGData
                badge = merged.pipelineSummary
            }

            captureProgress = FCCaptureProgress(stage: "AgX DSLR Tone Map & Adaptive HDR Export…", fraction: 0.88)
            let isSceneLinear = (savedDNG != nil) || badge.contains("Bayer") || badge.contains("RAW")
            let eEngine = editorEngine
            let hdrBox = FCSendableBox(linearHDR)
            let metaBox = FCSendableBox(refMeta)
            let rec = req.recipe
            guard let exported = await Task.detached(priority: .userInitiated) { () -> FCExportedHEIC? in
                let pair = eEngine.renderPair(
                    linearInput: hdrBox.value,
                    recipe: rec,
                    isSceneReferredLinear: isSceneLinear
                )
                return eEngine.stylesBridge.encodeHybridHEIC(
                    sdrBaseImage: pair.sdrBaseImage,
                    linearHDRImage: isSceneLinear ? pair.linearHDRImage : nil,
                    metadata: metaBox.value,
                    embedAdaptiveHDRGainMap: rec.embedAdaptiveHDRGainMap && isSceneLinear,
                    unlockStyles3: rec.unlockStyles3OnExport
                )
            }.value else {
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
