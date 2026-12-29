// This file is part of a port of ElectroPaint, a work by David Tristram,
// distributed with permission. ElectroPaint is a US trademark owned by
// Tristram Visual. See LICENSE.md at the root of the repository.

/// The parameters ("acts") the script animates, by their original numbers.
enum Act: Int, CaseIterable {
    // Raw values are ascending: targets are drawn in this order, and the order
    // decides which act gets which random number.
    case outline = 18
    case zoom = 31
    case twist = 38
    case timeStep = 45
    case count = 52
    case wheel = 73
    case spin = 80
    case flip = 87
    case arm = 94
    case wrist = 101
    case size = 108
    case hue = 123
    case hueRate = 127
    case lightness = 130
}

enum Command {
    case set(Act, Float)
    /// The two ends of the range an act wanders in. `limitB` also starts it moving.
    case limitA(Act, Float)
    case limitB(Act, Float)
    /// Typical number of frames an act takes to reach each new target.
    case duration(Float)
    /// Pause the sequence for a random time around this many frames.
    case randomDelay(Float)
    case start(sequence: Int)
    case loop
}

/// The built-in "mello" script by Dave Tristram.
enum MelloScript {
    static let main: [Command] = [
        .set(.outline, 1),
        .set(.zoom, 0.06),
        .set(.twist, 60),
        .set(.size, 1.2),
        .set(.count, 40),
        .start(sequence: 1), .start(sequence: 2), .start(sequence: 3), .start(sequence: 4),
        .start(sequence: 5), .start(sequence: 6), .start(sequence: 7), .start(sequence: 8),
    ]

    static let sequences: [[Command]] = [
        // 1: gentle radius modulation
        [.duration(160), .limitA(.wrist, -1.5), .limitB(.wrist, 1.5)],
        // 2: hue and lightness; the hues are chosen to avoid too much green
        [.duration(60), .set(.hueRate, 0),
         .limitA(.hue, 0.544053), .limitB(.hue, 1.295),
         .duration(80), .limitA(.lightness, 0), .limitB(.lightness, 1)],
        // 3: very slow rocking
        [.duration(120), .limitA(.wheel, 0.137), .limitB(.wheel, -0.137)],
        // 4: spin, occasionally fast
        [.duration(100), .limitA(.spin, 0.23), .limitB(.spin, -0.23), .randomDelay(1000),
         .duration(40), .limitA(.spin, 5.23), .limitB(.spin, -5.23), .randomDelay(200),
         .loop],
        // 5: flip, occasionally fast
        [.duration(50), .limitA(.flip, 2), .limitB(.flip, -2), .randomDelay(1200),
         .limitA(.flip, 10), .limitB(.flip, -10), .randomDelay(220),
         .loop],
        // 6: gentle radius modulation
        [.duration(90), .limitA(.arm, -2), .limitB(.arm, 2)],
        // 7: twist of the whole strand
        [.duration(2250), .limitA(.twist, 200), .limitB(.twist, -200)],
        // 8: outline (always above zero, so in practice always on)
        [.duration(5000), .limitA(.outline, 0.2), .limitB(.outline, 1)],
    ]
}
