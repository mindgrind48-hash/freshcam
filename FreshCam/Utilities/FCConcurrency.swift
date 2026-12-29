import Foundation
import OSLog
import UIKit

/// Synchronous scoped lock wrapper — safe to call from Swift 6 `async` contexts
/// without triggering `NS_SWIFT_UNAVAILABLE_FROM_ASYNC` on Xcode 27.3 / iOS 27 SDK.
public final class FCLock: @unchecked Sendable {
    private let lock = NSLock()
    public init() {}

    @inline(__always)
    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// Explicit `@unchecked Sendable` transport wrapper for immutable or ownership-transferred objects.
public final class FCSendableBox<Value>: @unchecked Sendable {
    public let value: Value
    public init(_ value: Value) { self.value = value }
}

/// Thread-safe mutable value box for crossing Swift 6 `@Sendable` callback boundaries without captured `var` errors.
public final class FCValueBox<Value: Sendable>: @unchecked Sendable {
    private let lock = FCLock()
    private var storage: Value
    public init(_ initial: Value) { self.storage = initial }
    public func set(_ newValue: Value) { lock.withLock { storage = newValue } }
    public func get() -> Value { lock.withLock { storage } }
}

/// Thread-safe one-shot throwing continuation guard (prevents double-resume on watchdog timeout).
public final class FCThrowingContinuationGate<T: Sendable>: @unchecked Sendable {
    private let lock = FCLock()
    private var resumed = false
    private let continuation: CheckedContinuation<T, Error>
    public init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
    public func resume(with result: Result<T, Error>) {
        let shouldFire = lock.withLock { () -> Bool in
            guard !resumed else { return false }
            resumed = true
            return true
        }
        if shouldFire { continuation.resume(with: result) }
    }
}

/// Swift 6 Sendable wrapper around `DispatchWorkItem` for capture timeout watchdogs.
public final class FCWatchdog: @unchecked Sendable {
    private let workItem: DispatchWorkItem
    public init(after seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void) {
        let item = DispatchWorkItem(block: onTimeout)
        self.workItem = item
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds, execute: item)
    }
    public func cancel() {
        workItem.cancel()
    }
}

public enum FCLogger {
    public static let camera = Logger(subsystem: "com.mindgrind.freshcam", category: "camera")
    public static let raw = Logger(subsystem: "com.mindgrind.freshcam", category: "raw")
    public static let hdr = Logger(subsystem: "com.mindgrind.freshcam", category: "hdr")
    public static let metal = Logger(subsystem: "com.mindgrind.freshcam", category: "metal")
    public static let portrait = Logger(subsystem: "com.mindgrind.freshcam", category: "portrait")
    public static let storage = Logger(subsystem: "com.mindgrind.freshcam", category: "storage")
}

public enum FCMath {
    @inline(__always)
    public static func clamp<T: Comparable>(_ value: T, min lo: T, max hi: T) -> T {
        Swift.min(Swift.max(value, lo), hi)
    }

    /// Generates bracket EV offsets for HDR+ or HDR+ Enhanced.
    /// - HDR+: constant highlight-safe underexposure (-1.5 EV) so all frames align cleanly.
    /// - HDR+ Enhanced: short highlight-safe reference frames (-1.5 EV) + long shadow-clean frames (+1.5 EV).
    public static func exposureSchedule(mode: FCHDRMode, count: Int) -> [Float] {
        let n = clamp(count, min: 3, max: 12)
        switch mode {
        case .off:
            return [0.0]
        case .hdrPlus:
            return Array(repeating: Float(-1.5), count: n)
        case .hdrEnhanced:
            // First ~70% are short highlight-safe frames (index 0 is reference);
            // remaining ~30% are long shadow-clean frames (+1.5 EV to +2.0 EV).
            let longCount = max(1, min(3, n / 3))
            let shortCount = max(2, n - longCount)
            var schedule = Array(repeating: Float(-1.5), count: shortCount)
            for i in 0..<longCount {
                let ev: Float = (i == longCount - 1 && longCount >= 2) ? 2.0 : 1.5
                schedule.append(ev)
            }
            return schedule
        }
    }

    /// Splits a total EV schedule into hardware-legal batches (<= maxBatchSize per AVFoundation call).
    public static func chunkSchedule(_ offsets: [Float], maxBatchSize: Int) -> [[Float]] {
        let cap = max(1, maxBatchSize)
        var chunks: [[Float]] = []
        var idx = 0
        while idx < offsets.count {
            let end = min(idx + cap, offsets.count)
            chunks.append(Array(offsets[idx..<end]))
            idx = end
        }
        return chunks
    }

    public static func deviceModelIdentifier() -> String {
        var sys = utsname()
        uname(&sys)
        let mirror = Mirror(reflecting: sys.machine)
        let id = mirror.children.reduce("") { acc, elem in
            guard let v = elem.value as? Int8, v != 0 else { return acc }
            return acc + String(UnicodeScalar(UInt8(v)))
        }
        return id.isEmpty ? "iPhone" : id
    }
}

@MainActor
public enum FCHaptics {
    public static func shutter() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    public static func tick() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
    public static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    public static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}
