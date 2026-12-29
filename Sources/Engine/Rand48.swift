/// The 48-bit linear congruential generator behind srand48/drand48.
/// Each engine owns one, so several can run in a process without interfering.
struct Rand48 {
    private var state: UInt64

    init(seed: UInt32) {
        state = UInt64(seed) << 16 | 0x330E
    }

    /// Uniform in [0, 1).
    mutating func next() -> Double {
        state = (state &* 0x5_DEEC_E66D &+ 0xB) & 0xFFFF_FFFF_FFFF
        return Double(state) / 281_474_976_710_656 // 2^48
    }
}
