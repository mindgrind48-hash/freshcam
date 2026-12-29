import Foundation
import CoreGraphics
import AVFoundation

public enum FCCameraMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case photo = "Photo"
    case portrait = "Portrait"
    case nightSight = "Night Sight"
    case rawZero = "Zero RAW"

    public var id: String { rawValue }
}

public enum FCHDRMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "Off"
    case hdrPlus = "HDR+"
    case hdrEnhanced = "HDR+ Enhanced"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .off: return "Off"
        case .hdrPlus: return "HDR+"
        case .hdrEnhanced: return "HDR+ E"
        }
    }
}

public enum FCFrameCount: Int, CaseIterable, Identifiable, Codable, Sendable {
    case three = 3
    case six = 6
    case nine = 9
    case twelve = 12

    public var id: Int { rawValue }
    public var label: String { "\(rawValue)f" }
}

public enum FCNightShutterOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case fast = "1/15s"
    case medium = "1/4s"
    case slow = "0.5s"
    case tripod = "1.0s"

    public var id: String { rawValue }

    public var seconds: Double? {
        switch self {
        case .auto: return nil
        case .fast: return 1.0 / 15.0
        case .medium: return 0.25
        case .slow: return 0.5
        case .tripod: return 1.0
        }
    }
}

public enum FCBokehStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case circular = "Circular"
    case biotar = "ZEISS Biotar"
    case sonnar = "ZEISS Sonnar"

    public var id: String { rawValue }

    public var shaderID: UInt32 {
        switch self {
        case .circular: return 0
        case .biotar: return 1
        case .sonnar: return 2
        }
    }
}

public enum FCLensChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case ultraWide = "0.5×"
    case wide = "1×"
    case crop2x = "2×"
    case tele4x = "4×"

    public var id: String { rawValue }

    public var focalLabel: String {
        switch self {
        case .ultraWide: return "13mm"
        case .wide: return "24mm"
        case .crop2x: return "48mm"
        case .tele4x: return "100mm"
        }
    }
}

public enum FCFlashMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "Off"
    case auto = "Auto"
    case on = "On"

    public var id: String { rawValue }
}

public struct FCEditRecipe: Codable, Equatable, Sendable {
    // Skin & Texture (DSLR + iPhone 18 Pro Max inspired)
    public var faceSmoothingEnabled: Bool = false
    public var skinSmoothing: Double = 0.38      // 0...1
    public var microTexture: Double = 0.65       // 0...1 (pore retention)
    public var rednessEvening: Double = 0.20     // 0...1
    public var skinGlow: Double = 0.0            // 0...1
    public var filmGrain: Double = 0.0           // 0...1

    // Tone & Colour
    public var exposureEV: Double = 0.0          // -2...2
    public var highlights: Double = 0.0          // -1...1
    public var shadows: Double = 0.0             // -1...1
    public var contrast: Double = 0.0            // -0.5...0.5
    public var warmth: Double = 0.0              // -1...1
    public var vibrance: Double = 0.08           // -0.5...0.5
    public var captureSharpening: Double = 0.35  // 0...1

    // Portrait Depth & Optical Bokeh
    public var portraitEnabled: Bool = false
    public var apertureFStop: Double = 2.0       // 1.4...16.0
    public var bokehStyle: FCBokehStyle = .biotar

    // Export Options
    public var embedAdaptiveHDRGainMap: Bool = true
    public var unlockStyles3OnExport: Bool = true

    public init() {}

    public var hasBeautyActive: Bool {
        faceSmoothingEnabled && (skinSmoothing > 0.01 || rednessEvening > 0.01 || skinGlow > 0.01)
    }

    public var hasToneAdjustments: Bool {
        abs(exposureEV) > 0.01 ||
        abs(highlights) > 0.01 ||
        abs(shadows) > 0.01 ||
        abs(contrast) > 0.01 ||
        abs(warmth) > 0.01 ||
        abs(vibrance) > 0.01 ||
        filmGrain > 0.01 ||
        skinGlow > 0.01
    }
}

public struct FCCaptureRequest: Sendable {
    public let id: UUID
    public let mode: FCCameraMode
    public let hdrMode: FCHDRMode
    public let frameCount: FCFrameCount
    public let nightShutter: FCNightShutterOption
    public let combinePortraitWithNightSight: Bool
    public let lens: FCLensChoice
    public let isFrontCamera: Bool
    public let flashMode: FCFlashMode
    public let recipe: FCEditRecipe
    public let maxQualityMode: Bool

    public init(
        id: UUID = UUID(),
        mode: FCCameraMode,
        hdrMode: FCHDRMode,
        frameCount: FCFrameCount,
        nightShutter: FCNightShutterOption,
        combinePortraitWithNightSight: Bool,
        lens: FCLensChoice,
        isFrontCamera: Bool,
        flashMode: FCFlashMode,
        recipe: FCEditRecipe,
        maxQualityMode: Bool = true
    ) {
        self.id = id
        self.mode = mode
        self.hdrMode = hdrMode
        self.frameCount = frameCount
        self.nightShutter = nightShutter
        self.combinePortraitWithNightSight = combinePortraitWithNightSight
        self.lens = lens
        self.isFrontCamera = isFrontCamera
        self.flashMode = flashMode
        self.recipe = recipe
        self.maxQualityMode = maxQualityMode
    }
}

public struct FCCaptureProgress: Sendable, Equatable {
    public let stage: String
    public let fraction: Double

    public init(stage: String, fraction: Double) {
        self.stage = stage
        self.fraction = min(max(fraction, 0.0), 1.0)
    }
}

public struct FCVaultItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public var displayFileName: String
    public let originalFileName: String
    public let rawDNGFileName: String?
    public let modeLabel: String
    public let lensLabel: String
    public let pipelineBadge: String
    public let hasHDRGainMap: Bool
    public let hasPortraitDepth: Bool
    public let hasStyles3: Bool
    public var recipe: FCEditRecipe
    public var photoKitLocalIdentifier: String?
}
