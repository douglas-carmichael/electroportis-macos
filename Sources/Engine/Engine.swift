// This file is part of a port of ElectroPaint, a work by David Tristram,
// distributed with permission. ElectroPaint is a US trademark owned by
// Tristram Visual. See LICENSE.md at the root of the repository.

import Darwin

/// One square of the strand, as the original's drawing code sees it.
struct Tile {
    var spin: Float      // degrees about z
    var arm: Float       // then a move along y
    var flip: Float      // degrees about y
    var wrist: Float     // then a move along x
    var twist: Float     // turn passed on to the next tile
    var zoom: Float      // step in z passed on to the next tile
    var outlined: Bool
    var fill: SIMD3<Float>
    var line: SIMD3<Float>
    var hue: Float
    var lightness: Float
}

/// ElectroPaint's animation, rewritten from the decompiled `ep.c`.
///
/// Every frame, the current value of each animated parameter is pushed into a
/// ring; tile *k* of the strand is drawn with the values from *k* frames ago.
/// The arithmetic deliberately keeps the original's mix of float and double, so
/// the output is bit-for-bit what `ep.c` produces (see Tests/).
///
/// The engine is a value with its own random generator: the same seed always
/// gives the same show, which is how several displays stay in step.
struct Engine {
    private struct ActState {
        var active = false
        var moving = false
        var direction: Float = 1
        var target: Float = 0
        var upper: Float = 0
        var lower: Float = 0
        var rate: Float = 0
        var value: Float = 0
        var duration: Float = 0
        var variance: Float = 0.6
    }

    private struct Sequence {
        var commands: [Command]
        var startFrame: Float = 0
        var cursor: Int
        var duration: Float = 300
        // The script never changes a sequence's variance from 1.
        let variance: Float = 1

        init(_ commands: [Command], running: Bool) {
            self.commands = commands
            cursor = running ? 0 : commands.count
        }
    }

    private struct Slot {
        var zoom: Float = 0, arm: Float = 0, wrist: Float = 0, twist: Float = 0
        var flip: Float = 0, spin: Float = 0, hue: Float = 0, light: Float = 0
        var outlined = true
    }

    private static let ringSize = 128
    /// Where to start again from before `Float` can no longer count frames
    /// (the original would seize up after 2^24 frames, about three days).
    private static let frameRebase: Float = 4_194_304 // 2^22

    private var random: Rand48
    private var acts: [ActState]
    private var sequences: [Sequence]   // index 0 is the main script
    private var ring = [Slot](repeating: Slot(), count: ringSize)
    private var head = 0
    private var count = 52
    private var frame: Float = 0
    private var flipAngle: Float = 0
    private var spinAngle: Float = 0
    private var wheel: Float = 0

    init(seed: UInt32) {
        random = Rand48(seed: seed)
        acts = [ActState](repeating: ActState(), count: Act.allCases.last!.rawValue + 1)
        acts[Act.count.rawValue].value = 52
        acts[Act.timeStep.rawValue].value = 1
        sequences = [Sequence(MelloScript.main, running: true)]
            + MelloScript.sequences.map { Sequence($0, running: false) }
    }

    private func value(_ act: Act) -> Float { acts[act.rawValue].value }

    // MARK: Simulation

    /// Advances by one of the original's frames (it ran at 60 a second).
    mutating func step() {
        // The original also has a sub-frame clock, but the script leaves its
        // step at 1, so every frame starts a new slot.
        head = (head + 1) % Self.ringSize

        runSequences()
        chooseTargets()
        moveActs()

        var slot = Slot()
        slot.zoom = value(.zoom)
        slot.arm = value(.arm)
        slot.wrist = value(.wrist)
        slot.twist = value(.twist)
        slot.outlined = value(.outline) > 0
        slot.light = value(.lightness)

        var hue = value(.hue)
        if hue >= 1 { hue += -1 }
        if hue <= 1 { hue += 1 }
        slot.hue = hue

        flipAngle = fmodf(flipAngle + value(.flip), 360)
        spinAngle = fmodf(spinAngle + value(.spin), 360)
        slot.flip = flipAngle
        slot.spin = spinAngle
        ring[head] = slot

        count = Int(value(.count))
        wheel = fmodf(wheel - value(.wheel), 360)
    }

    private mutating func runSequences() {
        frame += 1
        if frame >= 2 * Self.frameRebase {
            frame -= Self.frameRebase
            for i in sequences.indices { sequences[i].startFrame -= Self.frameRebase }
        }
        // Newest first, as in the original's linked list: sequences started by
        // the main script get going one frame later.
        for i in sequences.indices.reversed() {
            while sequences[i].cursor < sequences[i].commands.count,
                  Double(sequences[i].startFrame) < Double(frame) + 0.5 {
                run(sequences[i].commands[sequences[i].cursor], in: i)
            }
        }
    }

    private mutating func run(_ command: Command, in i: Int) {
        sequences[i].cursor += 1
        switch command {
        case let .set(act, value):
            acts[act.rawValue].value = value

        // Limits only ever widen: once the script has asked for a fast spin,
        // later slow limits no longer rein it in. That is how the original is.
        case let .limitA(act, value):
            acts[act.rawValue].lower = min(value, acts[act.rawValue].lower)

        case let .limitB(act, value):
            var a = acts[act.rawValue]
            if a.lower < value {
                a.upper = max(value, a.upper)
            } else {
                a.upper = max(a.lower, a.upper)
                a.lower = min(value, a.lower)
            }
            a.duration = sequences[i].duration
            a.variance = sequences[i].variance
            a.active = true
            acts[act.rawValue] = a

        case let .duration(frames):
            sequences[i].duration = max(frames, 1)

        case let .randomDelay(frames):
            let variance = sequences[i].variance
            let r = Double(exponentialRandom()) * 2
            let varied = Double(variance) * (Double(frames) * r)
            let fixed = Double(frames * (1 - variance))
            sequences[i].startFrame = Float(Double(sequences[i].startFrame) + (fixed + varied))

        case let .start(target):
            sequences[target].cursor = 0
            sequences[target].startFrame = frame

        case .loop:
            sequences[i].cursor = 0
        }
    }

    /// In [0, 1), leaning towards zero.
    private mutating func exponentialRandom() -> Float {
        Float(expm1(random.next()) / expm1(1.0))
    }

    private mutating func randomDuration(of a: ActState) -> Float {
        let varied = a.duration * (exponentialRandom() * 2)
        return a.duration * (1 - a.variance) + a.variance * varied
    }

    private mutating func chooseTargets() {
        for act in Act.allCases {
            var a = acts[act.rawValue]
            guard a.active, !a.moving else { continue }
            a.moving = true
            let r = Float(random.next())
            a.target = a.upper * r + a.lower * (1 - r)
            // The original draws a second duration when the first is long enough.
            let frames = randomDuration(of: a) < 1 ? 1 : randomDuration(of: a)
            // Measured from the old rate rather than the value: an original quirk.
            a.rate = (a.target - a.rate) / frames
            a.direction = a.rate > 0 ? 1 : -1
            acts[act.rawValue] = a
        }
    }

    private mutating func moveActs() {
        for act in Act.allCases {
            let i = act.rawValue
            guard acts[i].active, acts[i].moving else { continue }
            var next = acts[i].rate + acts[i].value
            if acts[i].direction * (acts[i].target - next) < 0 {
                next = acts[i].target
                acts[i].moving = false
            }
            acts[i].value = next
        }
    }

    // MARK: Drawing

    /// Rotation of the whole strand about x, in degrees.
    func wheelAngle(at t: Float = 0) -> Float {
        wheel - value(.wheel) * t
    }

    /// The strand, first tile first. `t` in 0..<1 is how far to glide towards the
    /// next frame. The original always drew with 0 but has the interpolation; it
    /// is what makes the show smooth at 120 Hz and in slow motion.
    func tiles(at t: Float = 0) -> [Tile] {
        guard count > 0 else { return [] }
        return (0..<count).map { k in
            let i = (head - k + Self.ringSize * 2) % Self.ringSize
            let now = ring[i]
            let before = ring[(i + Self.ringSize - 1) % Self.ringSize]

            let hue = Self.wrappedMix(before.hue, now.hue, t, range: 1)
            let light = Self.wrappedMix(before.light, now.light, t, range: 1)
            var opposite = hue + 0.5
            if opposite > 1 { opposite += -1 }

            return Tile(
                spin: Self.wrappedMix(before.spin, now.spin, t, range: 360),
                arm: Self.mix(before.arm, now.arm, t),
                flip: Self.wrappedMix(before.flip, now.flip, t, range: 360),
                wrist: Self.mix(before.wrist, now.wrist, t),
                twist: Self.mix(before.twist, now.twist, t),
                zoom: Self.mix(before.zoom, now.zoom, t),
                outlined: now.outlined,
                fill: Self.rgb(hue: hue, lightness: light),
                line: Self.rgb(hue: opposite, lightness: 1 - light),
                hue: hue,
                lightness: light)
        }
    }

    private static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float {
        b * t + a * (1 - t)
    }

    /// Interpolates the short way round for values that wrap at `range`.
    private static func wrappedMix(_ a: Float, _ b: Float, _ t: Float, range: Float) -> Float {
        let difference = b - a
        if difference > range * 0.5 { return (1 - t) * (a + range) + b * t }
        if difference < range * -0.5 { return (1 - t) * a + t * (b + range) }
        return (1 - t) * a + b * t
    }

    /// HLS to RGB at full saturation.
    static func rgb(hue: Float, lightness l: Float) -> SIMD3<Float> {
        let high = Double(l) <= 0.5 ? l * 2 : l + 1 - l
        let low = l * 2 - high
        let degrees = Double(Float(Double(hue) * 360))

        func channel(_ offset: Double) -> Float {
            var h = Float(degrees + offset)
            if h > 360 { h -= 360 }
            if h < 0 { h += 360 }
            func ramp(_ x: Double) -> Float {
                Float(Double(low) + Double(high - low) * (x / 60))
            }
            if h < 60 { return ramp(Double(h)) }
            if h < 180 { return high }
            if h < 240 { return ramp(Double(240 - h)) }
            return low
        }
        return [channel(120), channel(0), channel(-120)]
    }
}
