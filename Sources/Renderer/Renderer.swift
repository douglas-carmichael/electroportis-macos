import Metal
import MetalFX
import QuartzCore
import simd

enum Style: String, CaseIterable {
    case classic, luminous, mirror
}

struct RenderSettings: Equatable {
    var style = Style.luminous
    var glow: Float = 0.6
    var trails: Float = 0.5
}

/// What part of a larger picture to draw, in fractions with the origin at the
/// bottom left. Used to spread one show over several displays.
struct Viewport: Equatable {
    var origin = SIMD2<Float>(0, 0)
    var size = SIMD2<Float>(1, 1)
    /// Width over height of the whole picture.
    var aspect: Float
}

/// Pipelines and other objects that every view on a GPU can share.
final class RenderResources {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let tilePipelines: [Style: MTLRenderPipelineState]
    let classicOutput: MTLRenderPipelineState
    let glowOutput: MTLRenderPipelineState
    let bloomDown: MTLComputePipelineState
    let bloomUp: MTLComputePipelineState
    let trails: MTLComputePipelineState

    static let sceneFormat = MTLPixelFormat.rgba16Float
    static let outputFormat = MTLPixelFormat.rgba16Float
    static let sampleCount = 4

    var supportsMirror: Bool { tilePipelines[.mirror] != nil }

    init(device: MTLDevice, library: MTLLibrary) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw RenderError.noCommandQueue }
        self.queue = queue

        func function(_ name: String) throws -> MTLFunction {
            guard let f = library.makeFunction(name: name) else { throw RenderError.missingFunction(name) }
            return f
        }
        func tiles(_ fragment: String, blended: Bool) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = try function("tileVertex")
            d.fragmentFunction = try function(fragment)
            d.rasterSampleCount = Self.sampleCount
            let c = d.colorAttachments[0]!
            c.pixelFormat = Self.sceneFormat
            c.isBlendingEnabled = blended
            c.sourceRGBBlendFactor = .sourceAlpha
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: d)
        }
        func output(_ fragment: String) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = try function("screenVertex")
            d.fragmentFunction = try function(fragment)
            d.colorAttachments[0].pixelFormat = Self.outputFormat
            return try device.makeRenderPipelineState(descriptor: d)
        }

        var pipelines = [
            Style.classic: try tiles("classicFragment", blended: false),
            Style.luminous: try tiles("luminousFragment", blended: true),
        ]
        if device.supportsRaytracingFromRender {
            pipelines[.mirror] = try tiles("mirrorFragment", blended: false)
        }
        tilePipelines = pipelines
        classicOutput = try output("classicOutput")
        glowOutput = try output("glowOutput")
        bloomDown = try device.makeComputePipelineState(function: function("bloomDown"))
        bloomUp = try device.makeComputePipelineState(function: function("bloomUp"))
        trails = try device.makeComputePipelineState(function: function("lightTrails"))
    }
}

enum RenderError: Error {
    case noDevice, noCommandQueue, missingFunction(String), outOfMemory
}

/// Draws one view. Not thread-safe: call it from one thread.
final class Renderer {
    let resources: RenderResources
    private var device: MTLDevice { resources.device }

    /// Fraction of full resolution the scene is drawn at. MetalFX scales it up.
    private(set) var renderScale: Float = 1

    private struct Slot {
        let tiles: MTLBuffer
        let corners: MTLBuffer
        var structure: MTLAccelerationStructure?
        var scratch: MTLBuffer?
    }

    private struct Targets {
        let width: Int, height: Int
        let scale: Float
        let glows: Bool
        let multisampled: MTLTexture
        let scene: MTLTexture
        let upscaler: MTLFXSpatialScaler?
        let upscaled: MTLTexture?
        let down: [MTLTexture]
        let up: [MTLTexture]
        /// Last frame's light trails and this one's, taking turns.
        let trails: [MTLTexture]
    }

    private static let framesInFlight = 3
    private static let maxTiles = 128
    private static let bloomLevels = 7

    private let available = DispatchSemaphore(value: framesInFlight)
    private var slots: [Slot] = []
    private var slotIndex = 0
    private let triangleIndices: MTLBuffer
    private var targets: Targets?
    private var trailIndex = 0
    private var trailTime: Double?

    // GPU times arrive on Metal's own thread.
    private let timingLock = NSLock()
    private var gpuTimes: [Double] = []
    private var framesUntilRescale = 60

    init(resources: RenderResources) throws {
        self.resources = resources
        let device = resources.device
        let indices: [UInt32] = (0..<UInt32(Self.maxTiles)).flatMap { t in [0, 1, 2, 0, 2, 3].map { t * 4 + $0 } }
        guard let b = device.makeBuffer(bytes: indices, length: indices.count * 4, options: .storageModeShared)
        else { throw RenderError.outOfMemory }
        triangleIndices = b

        for _ in 0..<Self.framesInFlight {
            guard let tiles = device.makeBuffer(length: Self.maxTiles * MemoryLayout<TileInstance>.stride, options: .storageModeShared),
                  let corners = device.makeBuffer(length: Self.maxTiles * 4 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
            else { throw RenderError.outOfMemory }
            slots.append(Slot(tiles: tiles, corners: corners))
        }
    }

    // MARK: Frame

    struct Frame {
        var tiles: [Tile]
        var wheel: Float
        /// How to fill the picture, or nil to frame it as the original did.
        var framing: Framing?
        var time: Double
        var fade: Float = 1
        var headroom: Float = 1
        /// Seconds until the next frame is due, for choosing the resolution.
        var budget: Double = 1.0 / 60
    }

    /// Draws into `output`. Returns the command buffer uncommitted so the caller
    /// can present, or nil if the GPU has fallen behind and the frame is skipped.
    func encode(_ frame: Frame, settings: RenderSettings, viewport: Viewport,
                to output: MTLTexture, wait: Bool = false) -> MTLCommandBuffer? {
        guard available.wait(timeout: wait ? .distantFuture : .now()) == .success else { return nil }
        var style = settings.style
        if resources.tilePipelines[style] == nil { style = .luminous }

        adjustScale(style: style, budget: frame.budget)
        guard let commands = resources.queue.makeCommandBuffer(),
              let targets = prepareTargets(for: output, glows: style != .classic) else {
            available.signal()
            return nil
        }
        commands.addCompletedHandler { [weak self, available] buffer in
            self?.recordGPUTime(buffer.gpuEndTime - buffer.gpuStartTime)
            available.signal()
        }

        slotIndex = (slotIndex + 1) % slots.count
        let count = min(frame.tiles.count, Self.maxTiles)
        fill(slots[slotIndex], with: frame, style: style, aspect: viewport.aspect)

        var uniforms = FrameUniforms()
        uniforms.projection = Self.projection(for: viewport)
        uniforms.viewport = [Float(targets.scene.width), Float(targets.scene.height)]
        // Lines keep the same proportion to the picture at any size.
        let pictureHeight = Float(targets.scene.height) / viewport.size.y
        uniforms.lineWidth = max(style == .classic ? 1.25 : 1.6, pictureHeight / (style == .classic ? 1000 : 620))
        uniforms.glow = settings.glow
        uniforms.headroom = max(frame.headroom, 1)
        uniforms.fade = frame.fade
        uniforms.time = Float(frame.time.truncatingRemainder(dividingBy: 86_400))
        uniforms.trailDecay = trailDecay(at: frame.time, length: settings.trails)

        if style == .mirror { buildStructure(tileCount: count, commands) }
        drawTiles(count: count, style: style, &uniforms, targets, commands)

        var scene = targets.scene
        if let upscaler = targets.upscaler, let upscaled = targets.upscaled {
            upscaler.colorTexture = targets.scene
            upscaler.outputTexture = upscaled
            upscaler.encode(commandBuffer: commands)
            scene = upscaled
        }
        if targets.glows { blur(scene, targets, &uniforms, commands) }
        finish(scene, targets, style: style, &uniforms, to: output, commands)
        return commands
    }

    private func fill(_ slot: Slot, with frame: Frame, style: Style, aspect: Float) {
        let instances = slot.tiles.contents().bindMemory(to: TileInstance.self, capacity: Self.maxTiles)
        let corners = slot.corners.contents().bindMemory(to: SIMD4<Float>.self, capacity: Self.maxTiles * 4)

        for (i, (tile, original)) in Strand.matrices(for: frame.tiles, wheel: frame.wheel).prefix(Self.maxTiles).enumerated() {
            let matrix = frame.framing?.apply(to: original, aspect: aspect) ?? original
            let (fill, line) = style == .classic
                ? (Color.linearP3(fromSRGB: tile.fill), Color.linearP3(fromSRGB: tile.line))
                : Color.vivid(tile)
            instances[i] = TileInstance(
                toEye: matrix,
                fill: SIMD4(fill, 1),
                line: SIMD4(line, tile.outlined ? 1 : 0))
            let h = Strand.halfSize
            for (c, p) in [SIMD2<Float>(-h, -h), [h, -h], [h, h], [-h, h]].enumerated() {
                corners[i * 4 + c] = matrix * SIMD4(p.x, p.y, 0, 1)
            }
        }
    }

    /// Rebuilt every frame: it is only a few hundred triangles and all move.
    private func buildStructure(tileCount: Int, _ commands: MTLCommandBuffer) {
        guard tileCount > 0 else { return }
        let geometry = MTLAccelerationStructureTriangleGeometryDescriptor()
        geometry.vertexBuffer = slots[slotIndex].corners
        geometry.vertexStride = MemoryLayout<SIMD4<Float>>.stride
        geometry.vertexFormat = .float3
        geometry.indexBuffer = triangleIndices
        geometry.indexType = .uint32
        geometry.triangleCount = tileCount * 2
        geometry.opaque = true
        let descriptor = MTLPrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = [geometry]

        if slots[slotIndex].structure == nil {
            geometry.triangleCount = Self.maxTiles * 2
            let sizes = device.accelerationStructureSizes(descriptor: descriptor)
            geometry.triangleCount = tileCount * 2
            slots[slotIndex].structure = device.makeAccelerationStructure(size: sizes.accelerationStructureSize)
            slots[slotIndex].scratch = device.makeBuffer(length: max(sizes.buildScratchBufferSize, 16), options: .storageModePrivate)
        }
        guard let structure = slots[slotIndex].structure, let scratch = slots[slotIndex].scratch,
              let encoder = commands.makeAccelerationStructureCommandEncoder() else { return }
        encoder.label = "Build strand"
        encoder.build(accelerationStructure: structure, descriptor: descriptor, scratchBuffer: scratch, scratchBufferOffset: 0)
        encoder.endEncoding()
    }

    private func drawTiles(count: Int, style: Style, _ uniforms: inout FrameUniforms,
                           _ targets: Targets, _ commands: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = targets.multisampled
        color.resolveTexture = targets.scene
        color.loadAction = .clear
        color.storeAction = .multisampleResolve
        color.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.label = "Tiles"
        if count > 0, let pipeline = resources.tilePipelines[style] {
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(slots[slotIndex].tiles, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            encoder.setFragmentBuffer(slots[slotIndex].tiles, offset: 0, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            if style == .mirror {
                encoder.setFragmentAccelerationStructure(slots[slotIndex].structure, bufferIndex: 2)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Int(VERTICES_PER_TILE), instanceCount: count)
        }
        encoder.endEncoding()
    }

    /// Trails fade with the show's own time, so their length in space doesn't
    /// depend on the frame rate or the speed setting.
    private func trailDecay(at time: Double, length: Float) -> Float {
        defer { trailTime = time }
        guard length > 0, let last = trailTime, time >= last, time - last < 1 else { return 0 }
        return Float(exp(-(time - last) / (0.7 * Double(length))))
    }

    private func blur(_ scene: MTLTexture, _ targets: Targets, _ uniforms: inout FrameUniforms,
                      _ commands: MTLCommandBuffer) {
        guard let encoder = commands.makeComputeCommandEncoder() else { return }
        encoder.label = "Bloom"
        func run(_ textures: [MTLTexture]) {
            encoder.setTextures(textures, range: 0..<textures.count)
            let target = textures.last!
            encoder.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        encoder.setComputePipelineState(resources.bloomDown)
        for (i, level) in targets.down.enumerated() {
            var index = UInt32(i)
            encoder.setBytes(&index, length: 4, index: 0)
            run([i == 0 ? scene : targets.down[i - 1], level])
        }
        encoder.setComputePipelineState(resources.bloomUp)
        var smaller = targets.down.last!
        for i in targets.up.indices.reversed() {
            run([smaller, targets.down[i], targets.up[i]])
            smaller = targets.up[i]
        }
        let previous = targets.trails[trailIndex]
        trailIndex = 1 - trailIndex
        encoder.setComputePipelineState(resources.trails)
        encoder.setBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        run([previous, targets.down[0], targets.trails[trailIndex]])
        encoder.endEncoding()
    }

    private func finish(_ scene: MTLTexture, _ targets: Targets, style: Style, _ uniforms: inout FrameUniforms,
                        to output: MTLTexture, _ commands: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.label = "Output"
        encoder.setRenderPipelineState(style == .classic ? resources.classicOutput : resources.glowOutput)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        encoder.setFragmentTexture(scene, index: 0)
        if let bloom = targets.up.first {
            encoder.setFragmentTexture(bloom, index: 1)
            encoder.setFragmentTexture(targets.trails[trailIndex], index: 2)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    // MARK: Resolution

    private func recordGPUTime(_ seconds: Double) {
        timingLock.lock()
        defer { timingLock.unlock() }
        gpuTimes.append(seconds)
        if gpuTimes.count > 45 { gpuTimes.removeFirst() }
    }

    /// Mean GPU time of recent frames, in seconds.
    var averageGPUTime: Double {
        timingLock.lock()
        defer { timingLock.unlock() }
        return gpuTimes.isEmpty ? 0 : gpuTimes.reduce(0, +) / Double(gpuTimes.count)
    }

    /// Mirror is the one style whose cost depends on the picture, so it alone
    /// drops resolution when the GPU can't keep up. Steps are far apart and
    /// upward ones need a wide margin, so it settles instead of hunting.
    private func adjustScale(style: Style, budget: Double) {
        guard style == .mirror, MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            renderScale = 1
            return
        }
        framesUntilRescale -= 1
        guard framesUntilRescale <= 0 else { return }
        let time = averageGPUTime
        let steps: [Float] = [0.5, 0.67, 0.83, 1]
        let i = steps.firstIndex(of: renderScale) ?? steps.count - 1
        if time > budget * 0.7, i > 0 {
            renderScale = steps[i - 1]
            framesUntilRescale = 60
        } else if time > 0, time < budget * 0.3, i < steps.count - 1 {
            renderScale = steps[i + 1]
            framesUntilRescale = 600
        } else {
            framesUntilRescale = 60
        }
    }

    private func prepareTargets(for output: MTLTexture, glows: Bool) -> Targets? {
        if let t = targets, t.width == output.width, t.height == output.height,
           t.scale == renderScale, t.glows == glows { return t }
        targets = nil

        func texture(_ w: Int, _ h: Int, _ usage: MTLTextureUsage, samples: Int = 1) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: RenderResources.sceneFormat,
                                                             width: max(w, 1), height: max(h, 1), mipmapped: false)
            d.usage = usage
            d.storageMode = .private
            if samples > 1 {
                d.textureType = .type2DMultisample
                d.sampleCount = samples
                // Apple GPUs keep the samples in tile memory: no RAM at all.
                if device.supportsFamily(.apple1) { d.storageMode = .memoryless }
            }
            return device.makeTexture(descriptor: d)
        }

        let w = max(Int(Float(output.width) * renderScale), 1)
        let h = max(Int(Float(output.height) * renderScale), 1)
        var upscaler: MTLFXSpatialScaler?
        var upscaled: MTLTexture?
        var sceneUsage: MTLTextureUsage = [.renderTarget, .shaderRead]
        if renderScale < 1 {
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = w
            d.inputHeight = h
            d.outputWidth = output.width
            d.outputHeight = output.height
            d.colorTextureFormat = RenderResources.sceneFormat
            d.outputTextureFormat = RenderResources.sceneFormat
            d.colorProcessingMode = .hdr
            guard let scaler = d.makeSpatialScaler(device: device) else { return nil }
            sceneUsage.formUnion(scaler.colorTextureUsage)
            upscaled = texture(output.width, output.height, scaler.outputTextureUsage.union(.shaderRead))
            upscaler = scaler
        }
        guard let multisampled = texture(w, h, .renderTarget, samples: RenderResources.sampleCount),
              let scene = texture(w, h, sceneUsage) else { return nil }

        var down: [MTLTexture] = [], up: [MTLTexture] = [], trails: [MTLTexture] = []
        if glows {
            for _ in 0..<2 {
                guard let t = texture(output.width / 2, output.height / 2, [.shaderRead, .shaderWrite]) else { return nil }
                trails.append(t)
            }
            trailTime = nil     // new textures hold nothing yet
            for level in 1...Self.bloomLevels {
                guard let d = texture(output.width >> level, output.height >> level, [.shaderRead, .shaderWrite]) else { return nil }
                down.append(d)
                guard level < Self.bloomLevels else { break }
                guard let u = texture(output.width >> level, output.height >> level, [.shaderRead, .shaderWrite]) else { return nil }
                up.append(u)
            }
        }
        targets = Targets(width: output.width, height: output.height, scale: renderScale, glows: glows,
                          multisampled: multisampled, scene: scene, upscaler: upscaler, upscaled: upscaled,
                          down: down, up: up, trails: trails)
        return targets
    }

    private static func projection(for v: Viewport) -> simd_float4x4 {
        // The original asks for a 300 degree field of view, which comes out as 60
        // degrees and the picture turned half round; Strand does the turning.
        let f = Strand.focalLength, near: Float = 0.01
        let p = simd_float4x4(rows: [
            [f / v.aspect, 0, 0, 0],
            [0, f, 0, 0],
            [0, 0, 0, near],        // reversed, infinite depth: nothing is cut off
            [0, 0, -1, 0],
        ])
        // Enlarge the wanted part to fill the view.
        let centre = (v.origin + v.size / 2) * 2 - 1
        let crop = simd_float4x4(rows: [
            [1 / v.size.x, 0, 0, -centre.x / v.size.x],
            [0, 1 / v.size.y, 0, -centre.y / v.size.y],
            [0, 0, 1, 0],
            [0, 0, 0, 1],
        ])
        return crop * p
    }
}

/// The original's matrix stack, worked out per tile.
enum Strand {
    static let halfSize: Float = 0.1
    static let focalLength = Float(3).squareRoot()     // 60 degrees
    private static let distance: Float = 4

    static func matrices(for tiles: [Tile], wheel: Float) -> [(Tile, simd_float4x4)] {
        var strand = rotation(180, [0, 0, 1]) * translation(0, 0, -distance) * rotation(wheel, [1, 0, 0])
        strand *= translation(0, 0, tiles.reduce(0) { $0 - $1.zoom / 2 })   // centre it

        return tiles.map { tile in
            let matrix = strand
                * rotation(tile.spin, [0, 0, 1]) * translation(0, tile.arm, 0)
                * rotation(tile.flip, [0, 1, 0]) * translation(tile.wrist, 0, 0)
            // The half turn is all that is left of the original's mirrored copies.
            strand *= rotation(180 + tile.twist, [0, 0, 1]) * translation(0, 0, tile.zoom)
            return (tile, matrix)
        }
    }

    private static func translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = [x, y, z, 1]
        return m
    }

    private static func rotation(_ degrees: Float, _ axis: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(simd_quatf(angle: degrees * .pi / 180, axis: axis))
    }
}

enum Color {
    /// Fill and outline for the new styles. The hues are ElectroPaint's, read as
    /// P3 to stretch them over the wider gamut. Its lightness swings from black
    /// to white, which would drain the colour from anything that glows, so here
    /// it covers a narrower range.
    static func vivid(_ tile: Tile) -> (fill: SIMD3<Float>, line: SIMD3<Float>) {
        let opposite = tile.hue > 1 ? tile.hue - 0.5 : tile.hue + 0.5
        // The original interpolates lightness as a value that wraps at 1.
        let light = min(max(tile.lightness, 0), 1)
        return (linear(Engine.rgb(hue: tile.hue, lightness: 0.10 + 0.55 * light)),
                linear(Engine.rgb(hue: opposite, lightness: 0.66 - 0.24 * light)))
    }

    /// Decodes the sRGB curve, which Display P3 shares.
    static func linear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func decode(_ v: Float) -> Float {
            v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4)
        }
        return [decode(c.x), decode(c.y), decode(c.z)]
    }

    /// The colour an sRGB monitor would show, expressed in P3.
    static func linearP3(fromSRGB c: SIMD3<Float>) -> SIMD3<Float> {
        let m = simd_float3x3(rows: [
            [0.8224620, 0.1775380, 0],
            [0.0331942, 0.9668058, 0],
            [0.0170827, 0.0723974, 0.9105199],
        ])
        return m * linear(c)
    }
}
