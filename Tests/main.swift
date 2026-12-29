// Checks the animation against the original ElectroPaint.
//
// The fingerprints below were recorded from the decompiled original (ep.c in
// https://github.com/drvink/electroportis). They cover every OpenGL call it makes,
// so a match means the port draws exactly the same show.
//
// Usage: engine-test <seed>

import Foundation

/// By seed: the fingerprint after every 5,000 frames.
let original: [UInt32: [UInt64]] = [
    1: [0xA1A6A48B13CF3640, 0x53A503E924077C51, 0x9BCD3FDCF2FBA734, 0x58ED10F7649EBEB7],
    2: [0xC686A911FCEEF1D6, 0xAD2315FA8B713C7A, 0x0FCBC3A2B24E3E71, 0xCB802D8D853E1944],
    3: [0xD5DDA02E8FBF1F91, 0x1C89482560260404, 0x84746CFB85E6A58F, 0x4303A87DA469E247],
    1234567: [0x78A6432609870077, 0xE8E397E1A1F2E138, 0xD0CDC52CD95AC0DD, 0x19782AEAE6F0353D],
    4294967295: [0xB041D62A9278D610, 0xD99329660B6BA669, 0x793C3D24F1B5E16C, 0x0A89CB5D29138DA1],
]

/// One OpenGL call.
struct EPCall {
    var op: Int32
    var args: (Float, Float, Float, Float)
}
let (EPColor, EPPush, EPRotate, EPTranslate, EPPop) = (0, 1, 2, 3, 4)
let (EPScale, EPBegin, EPVertex, EPEnd, EPClear, EPFinish) = (5, 6, 7, 8, 9, 10)

/// The calls the original's drawit() would make for the engine's current frame.
func calls(for engine: Engine) -> [EPCall] {
    var out: [EPCall] = []
    func emit(_ op: Int, _ a: Float = 0, _ b: Float = 0, _ c: Float = 0, _ d: Float = 0) {
        out.append(EPCall(op: Int32(op), args: (a, b, c, d)))
    }
    func color(_ c: SIMD3<Float>) { emit(EPColor, c.x, c.y, c.z) }
    let corners: [(Float, Float)] = [(-0.1, -0.1), (0.1, -0.1), (0.1, 0.1), (-0.1, 0.1)]

    func square(_ tile: Tile) {
        color(tile.fill)
        emit(EPBegin, 9) // GL_POLYGON
        for c in corners { emit(EPVertex, c.0, c.1) }
        emit(EPEnd)
        guard tile.outlined else { return }
        color(tile.line)
        emit(EPBegin, 1) // GL_LINES
        for i in 0..<4 {
            emit(EPVertex, corners[i].0, corners[i].1)
            emit(EPVertex, corners[(i + 1) % 4].0, corners[(i + 1) % 4].1)
        }
        emit(EPEnd)
    }
    func placed(_ tile: Tile, scaled: Bool) {
        emit(EPPush)
        emit(EPTranslate)
        emit(EPRotate, tile.spin, 0, 0, 1)
        emit(EPTranslate, 0, tile.arm)
        emit(EPRotate, tile.flip, 0, 1, 0)
        emit(EPTranslate, tile.wrist)
        if scaled { emit(EPScale, 0, 0, 1) }
        square(tile)
        emit(EPPop)
    }

    let tiles = engine.tiles()
    emit(EPClear)
    color([1, 1, 1])
    color([1, 1, 1])
    emit(EPPush)
    emit(EPRotate, engine.wheelAngle(), 1, 0, 0)
    for tile in tiles { emit(EPTranslate, 0, 0, tile.zoom * -0.5) }
    for tile in tiles {
        placed(tile, scaled: false)
        // Three mirrored copies, which the original scales to nothing.
        emit(EPScale, 1, -1, 1)
        placed(tile, scaled: true)
        emit(EPRotate, 180, 0, 0, 1)
        placed(tile, scaled: true)
        emit(EPScale, 1, -1, 1)
        placed(tile, scaled: true)
        emit(EPRotate, tile.twist, 0, 0, 1)
        emit(EPTranslate, 0, 0, tile.zoom)
    }
    emit(EPPop)
    emit(EPFinish)
    return out
}

/// A running FNV-1a hash of every call, to the last bit.
struct Fingerprint {
    private(set) var value: UInt64 = 0xCBF2_9CE4_8422_2325

    mutating func add(_ call: EPCall) {
        add(UInt32(bitPattern: call.op))
        // Adding zero turns -0 into 0; GL draws them alike.
        add((call.args.0 + 0).bitPattern)
        add((call.args.1 + 0).bitPattern)
        add((call.args.2 + 0).bitPattern)
        add((call.args.3 + 0).bitPattern)
    }

    private mutating func add(_ word: UInt32) {
        value = (value ^ UInt64(word)) &* 0x100_0000_01B3
    }
}

setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count == 2, let seed = UInt32(CommandLine.arguments[1]),
      let expected = original[seed] else {
    print("usage: engine-test <seed>, one of \(original.keys.sorted())")
    exit(2)
}
var engine = Engine(seed: seed)
var fingerprint = Fingerprint()
for (block, value) in expected.enumerated() {
    for _ in 0..<5000 {
        engine.step()
        for call in calls(for: engine) { fingerprint.add(call) }
    }
    guard fingerprint.value == value else {
        print("FAIL seed \(seed): differs from the original within frames \(block * 5000 + 1)-\((block + 1) * 5000)")
        exit(1)
    }
}
print("ok   seed \(seed): \(expected.count * 5000) frames identical to the original")
