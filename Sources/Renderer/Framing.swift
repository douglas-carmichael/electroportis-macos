import simd

/// Spreads the strand over the whole picture, whatever its shape.
///
/// The original's strand is about as wide as it is tall and often small, which
/// leaves most of a wide screen empty. This follows where the tiles are and how
/// far they reach, smoothed over a second or two, and moves them apart to suit.
/// Tiles are moved and enlarged but never stretched.
///
/// It advances with the engine's frames rather than with real time, so displays
/// sharing a picture always agree.
struct Framing {
    /// Averages over the tiles, as projected: 1 is half the picture's height.
    private var centre = SIMD2<Float>(0, 0)
    private var spread = SIMD2<Float>(1, 1)
    private var isEmpty = true

    /// Frames that still matter; a longer catch-up can skip the ones before.
    static let memory = 900

    mutating func step(_ engine: Engine) {
        var sum = SIMD2<Float>(0, 0), squares = SIMD2<Float>(0, 0), count: Float = 0
        for (_, m) in Strand.matrices(for: engine.tiles(), wheel: engine.wheelAngle()) {
            let depth = -m.columns.3.z
            guard depth > 0.5 else { continue }     // beside or behind the camera
            let p = simd_clamp(Self.projected(m, depth), SIMD2(repeating: -3), SIMD2(repeating: 3))
            sum += p
            squares += p * p
            count += 1
        }
        guard count > 0 else { return }
        let mean = sum / count
        let variance = simd_max(squares / count - mean * mean, SIMD2(repeating: 0))
        let deviation = SIMD2(variance.x.squareRoot(), variance.y.squareRoot())
        let rate: Float = isEmpty ? 1 : 1 / 90
        centre += (mean - centre) * rate
        spread += (deviation - spread) * rate
        isEmpty = false
    }

    static func mix(_ a: Framing, _ b: Framing, _ t: Float) -> Framing {
        var m = b
        m.centre = simd_mix(a.centre, b.centre, SIMD2(repeating: t))
        m.spread = simd_mix(a.spread, b.spread, SIMD2(repeating: t))
        return m
    }

    /// Places tiles for a picture of the given shape, width over height.
    func apply(to matrix: simd_float4x4, aspect: Float) -> simd_float4x4 {
        let depth = -matrix.columns.3.z
        guard depth > 0 else { return matrix }
        // Most tiles lie within about 1.6 deviations of the middle.
        let reach = simd_max(spread * 1.6, SIMD2(repeating: 0.01))
        // The upper limits let a strand that closes up still look closed.
        let scale = simd_clamp(SIMD2(0.84 * aspect, 0.72) / reach,
                               SIMD2(repeating: 0.7), SIMD2(5 * aspect, 2.6))
        let size = min(max((scale.x * scale.y).squareRoot(), 1), 2.2)

        let p = (Self.projected(matrix, depth) - centre) * scale / Strand.focalLength * depth
        var m = matrix
        m.columns.0 *= size
        m.columns.1 *= size
        m.columns.3.x = p.x
        m.columns.3.y = p.y
        return m
    }

    private static func projected(_ m: simd_float4x4, _ depth: Float) -> SIMD2<Float> {
        SIMD2(m.columns.3.x, m.columns.3.y) / depth * Strand.focalLength
    }
}
