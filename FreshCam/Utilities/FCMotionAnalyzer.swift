import Foundation
import CoreMotion

/// Measures gyroscope angular velocity to recommend motion-safe Night Sight shutter times
/// (inspired by Google Night Sight motion metering).
public final class FCMotionAnalyzer: @unchecked Sendable {
    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.mindgrind.freshcam.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let stateLock = FCLock()
    private var recentRotationRates: [Double] = []
    private var isRunning = false

    public init() {}

    public func start() {
        let shouldStart = stateLock.withLock { () -> Bool in
            guard !isRunning, manager.isDeviceMotionAvailable else { return false }
            isRunning = true
            recentRotationRates.removeAll()
            return true
        }
        guard shouldStart else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let r = motion.rotationRate
            let mag = sqrt(r.x * r.x + r.y * r.y + r.z * r.z)
            self.stateLock.withLock {
                self.recentRotationRates.append(mag)
                if self.recentRotationRates.count > 30 {
                    self.recentRotationRates.removeFirst()
                }
            }
        }
    }

    public func stop() {
        let shouldStop = stateLock.withLock { () -> Bool in
            guard isRunning else { return false }
            isRunning = false
            return true
        }
        if shouldStop {
            manager.stopDeviceMotionUpdates()
        }
    }

    /// 0.0 = heavy shake, 1.0 = rock-steady / tripod.
    public var stabilityScore: Double {
        stateLock.withLock {
            guard !recentRotationRates.isEmpty else { return 0.75 }
            let mean = recentRotationRates.reduce(0, +) / Double(recentRotationRates.count)
            return FCMath.clamp(1.0 - (mean / 0.35), min: 0.0, max: 1.0)
        }
    }

    /// Recommends per-frame shutter duration (seconds) for Auto Night Sight.
    public func recommendedNightShutterSeconds(isTelephoto: Bool) -> Double {
        let s = stabilityScore
        let base: Double
        if s >= 0.94 {
            base = 0.85   // Braced / Tripod
        } else if s >= 0.78 {
            base = 0.33   // Steady handheld
        } else if s >= 0.55 {
            base = 1.0 / 8.0
        } else {
            base = 1.0 / 15.0
        }
        return isTelephoto ? min(base, 0.25) : base
    }
}
