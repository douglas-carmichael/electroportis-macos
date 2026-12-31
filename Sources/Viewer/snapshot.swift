// Renders offscreen, for thumbnails, testing and timing.
// Usage: ep-snapshot <metallib> <out.png> [style=luminous] [seed=1] [step=3000]
//                    [size=1920x1080] [glow=0.6] [trails=0.5]
//                    [headroom=1] [frames=1] [part=0,0,1,1]
// budget=0.1 (ms) makes Mirror believe the GPU is too slow, to try its upscaling.
// fill=0 frames the picture as the original did.
// part is the piece of the whole picture to draw, as x,y,width,height.
// Give frames=60 or more for full trails; above 1, it reports the mean GPU time.
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

@main
enum Snapshot {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 3 else { print("usage: ep-snapshot <metallib> <out.png> [key=value ...]"); exit(2) }
        var options: [String: String] = [:]
        for arg in args.dropFirst(3) {
            let pair = arg.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { fatalError("expected key=value, got \(arg)") }
            options[pair[0]] = pair[1]
        }
        let size = (options["size"] ?? "1920x1080").split(separator: "x").map { Int($0)! }
        let frames = Int(options["frames"] ?? "1")!
        var settings = RenderSettings()
        settings.style = Style(rawValue: options["style"] ?? "luminous")!
        settings.glow = Float(options["glow"] ?? "0.6")!
        settings.trails = Float(options["trails"] ?? "0.5")!

        let part = (options["part"] ?? "0,0,1,1").split(separator: ",").map { Float($0)! }
        let viewport = Viewport(origin: [part[0], part[1]], size: [part[2], part[3]],
                                aspect: Float(size[0]) / part[2] / (Float(size[1]) / part[3]))

        let device = MTLCreateSystemDefaultDevice()!
        let resources = try RenderResources(device: device, library: device.makeLibrary(URL: URL(fileURLWithPath: args[1])))
        let renderer = try Renderer(resources: resources)

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: RenderResources.outputFormat,
                                                         width: size[0], height: size[1], mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let output = device.makeTexture(descriptor: d)!

        var engine = Engine(seed: UInt32(options["seed"] ?? "1")!)
        let first = Int(options["step"] ?? "3000")!
        var framing = Framing()
        for _ in 0..<first { engine.step(); framing.step(engine) }

        for i in 0..<frames {
            if i > 0 { engine.step(); framing.step(engine) }
            let frame = Renderer.Frame(tiles: engine.tiles(), wheel: engine.wheelAngle(),
                                       framing: options["fill"] == "0" ? nil : framing,
                                       time: Double(first + i) / 60, headroom: Float(options["headroom"] ?? "1")!,
                                       budget: Double(options["budget"] ?? "16.7")! / 1000)
            let commands = renderer.encode(frame, settings: settings,
                                           viewport: viewport, to: output, wait: true)!
            commands.commit()
            commands.waitUntilCompleted()
            if let error = commands.error { throw error }
        }
        if frames > 1 {
            print(String(format: "%@ %dx%d: %.2f ms GPU, scale %.2f", settings.style.rawValue, size[0], size[1],
                         renderer.averageGPUTime * 1000, renderer.renderScale))
        }
        try write(output, to: URL(fileURLWithPath: args[2]))
    }

    static func write(_ texture: MTLTexture, to url: URL) throws {
        let (w, h) = (texture.width, texture.height)
        var pixels = [UInt16](repeating: 0, count: w * h * 4)
        texture.getBytes(&pixels, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let source = CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8,
                             space: space, bitmapInfo: info,
                             provider: CGDataProvider(data: Data(bytes: pixels, count: pixels.count * 2) as CFData)!,
                             decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(file, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(file) else { throw CocoaError(.fileWriteUnknown) }
    }
}
