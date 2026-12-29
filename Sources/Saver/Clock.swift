import Foundation

/// The show's position, shared by every view in the process so that all displays
/// agree on it. Views run their own engines from the same seed to the same
/// position, which keeps them identical without passing anything between them.
/// Main thread only.
final class Clock {
    static let shared = Clock()

    /// Start this far in, when the strand has grown out of its initial blank.
    private static let start = 400.0
    private static let framesPerSecond = 60.0   // the original's rate

    private(set) var seed: UInt32 = 0
    private var users = 0
    private var basePosition = start
    private var baseTime: Double?
    private var speed = 1.0

    func retain() {
        if users == 0 {
            seed = .random(in: 0...UInt32.max)
            basePosition = Self.start
            baseTime = nil
        }
        users += 1
    }

    func release() { users -= 1 }

    /// Frames of the original's show at `time`, with a fraction.
    func position(at time: Double, speed newSpeed: Double) -> Double {
        guard let base = baseTime else {
            baseTime = time
            speed = newSpeed
            return basePosition
        }
        if newSpeed != speed {
            basePosition += (time - base) * Self.framesPerSecond * speed
            baseTime = time
            speed = newSpeed
            return basePosition
        }
        return basePosition + (time - base) * Self.framesPerSecond * speed
    }
}
