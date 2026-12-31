import Metal
import QuartzCore
import ScreenSaver
import os

private let log = Logger(subsystem: "ElectroPortis", category: "saver")

@objc(EPSaverView)
final class EPSaverView: ScreenSaverView {
    private static let bundle = Bundle(for: EPSaverView.self)
    /// Compiled pipelines, kept for the life of the process.
    private static let resources: RenderResources? = {
        do {
            guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.noDevice }
            return try RenderResources(device: device, library: device.makeDefaultLibrary(bundle: bundle))
        } catch {
            log.error("Metal setup failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }()
    private static let defaults: UserDefaults =
        ScreenSaverDefaults(forModuleWithName: bundle.bundleIdentifier!) ?? .standard

    private let metalLayer = CAMetalLayer()
    private var settings = Settings(from: EPSaverView.defaults)
    private var renderer: Renderer?
    private var link: CADisplayLink?
    private var engine: Engine?
    private var engineStep = 0
    private var framing = Framing()
    private var previousFraming = Framing()
    private var engineSeed: UInt32 = 0
    private var firstFrame: Double?
    private var sheet: NSWindow?

    // MARK: Life cycle

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        metalLayer.device = Self.resources?.device
        metalLayer.pixelFormat = RenderResources.outputFormat
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = .black
        metalLayer.contentsGravity = .resize
        // Set before wantsLayer, so the view hosts this layer rather than its own.
        layer = metalLayer
        wantsLayer = true
        // The display link paces drawing; keep the framework's own timer quiet.
        animationTimeInterval = 1

        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: Settings.didChange, object: nil)
        // Since macOS 14 the host keeps finished savers alive without calling
        // stopAnimation, so they would go on drawing unseen. This always arrives.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(saverWillStop),
            name: Notification.Name("com.apple.screensaver.willstop"), object: nil)
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    override func startAnimation() {
        super.startAnimation()
        guard link == nil, let resources = Self.resources else { return }
        do {
            renderer = try Renderer(resources: resources)
        } catch {
            log.error("Could not create the renderer: \(String(describing: error), privacy: .public)")
            return
        }
        Clock.shared.retain()
        settings = Settings(from: Self.defaults)
        engine = nil
        firstFrame = nil
        let link = displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    override func stopAnimation() {
        super.stopAnimation()
        stopDrawing()
    }

    /// Also frees the GPU memory. The link retains the view, so this must run.
    private func stopDrawing() {
        guard let link else { return }
        link.invalidate()
        self.link = nil
        renderer = nil
        engine = nil
        // Drops the drawables, some 200 MB at 4K. The last picture stays up.
        metalLayer.drawableSize = CGSize(width: 1, height: 1)
        Clock.shared.release()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopDrawing() }
    }

    @objc private func saverWillStop() {
        // A preview in System Settings goes on after a full-screen test.
        // Stopping fully matters: the framework's timer keeps the view alive too.
        if fillsScreen { stopAnimation() }
    }

    @objc private func settingsChanged() {
        settings = Settings(from: Self.defaults)
    }

    override func draw(_ rect: NSRect) {}
    override func animateOneFrame() {}

    // MARK: Drawing

    private var screen: NSScreen? { window?.screen ?? NSScreen.main }

    private var fillsScreen: Bool {
        guard let screen = window?.screen else { return false }
        return bounds.width >= screen.frame.width && bounds.height >= screen.frame.height
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let renderer, let screen, bounds.width >= 1, bounds.height >= 1 else { return }

        // Up to the display's own rate, 120 Hz with ProMotion.
        let most = Float(screen.maximumFramesPerSecond)
        let rate = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(most, 60) : most
        let range = CAFrameRateRange(minimum: min(30, rate), maximum: rate, preferred: rate)
        if link.preferredFrameRateRange != range { link.preferredFrameRateRange = range }

        let backing = window?.backingScaleFactor ?? 1
        let size = CGSize(width: (bounds.width * backing).rounded(), height: (bounds.height * backing).rounded())
        if metalLayer.drawableSize != size {
            metalLayer.contentsScale = backing
            metalLayer.drawableSize = size
        }
        let hdr = settings.hdr && settings.render.style != .classic
        if metalLayer.wantsExtendedDynamicRangeContent != hdr {
            metalLayer.wantsExtendedDynamicRangeContent = hdr
        }

        let time = link.targetTimestamp
        let position = Clock.shared.position(at: time, speed: settings.speed)
        advance(to: Int(position))
        guard let engine else { return }
        let fraction = Float(position - position.rounded(.down))
        if firstFrame == nil { firstFrame = time }

        guard let drawable = metalLayer.nextDrawable() else { return }
        let frame = Renderer.Frame(
            tiles: engine.tiles(at: fraction),
            wheel: engine.wheelAngle(at: fraction),
            framing: settings.fillsPicture ? .mix(previousFraming, framing, fraction) : nil,
            time: position / 60,
            fade: Float(min(max(time - firstFrame!, 0) / 1.2, 1)),
            headroom: hdr ? Float(screen.maximumExtendedDynamicRangeColorComponentValue) : 1,
            budget: link.targetTimestamp - link.timestamp)
        guard let commands = renderer.encode(frame, settings: settings.render,
                                             viewport: viewport(on: screen), to: drawable.texture) else { return }
        commands.present(drawable)
        commands.commit()
    }

    private func advance(to step: Int) {
        let independent = settings.displays == .independent && fillsScreen
        let index = independent ? screen.flatMap { NSScreen.screens.firstIndex(of: $0) } ?? 0 : 0
        let seed = Clock.shared.seed &+ UInt32(index) &* 0x9E37_79B9
        if engine == nil || seed != engineSeed || step < engineStep {
            engine = Engine(seed: seed)
            engineSeed = seed
            engineStep = 0
            framing = Framing()
        }
        while engineStep < step {
            engine!.step()
            engineStep += 1
            if step - engineStep < Framing.memory {
                previousFraming = framing
                framing.step(engine!)
            }
        }
    }

    private func viewport(on screen: NSScreen) -> Viewport {
        guard settings.displays == .spanned, fillsScreen, NSScreen.screens.count > 1 else {
            return Viewport(aspect: Float(bounds.width / bounds.height))
        }
        let all = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        let part = screen.frame
        return Viewport(
            origin: [Float((part.minX - all.minX) / all.width), Float((part.minY - all.minY) / all.height)],
            size: [Float(part.width / all.width), Float(part.height / all.height)],
            aspect: Float(all.width / all.height))
    }

    // MARK: Options

    override var hasConfigureSheet: Bool { true }

    override var configureSheet: NSWindow? {
        let window = OptionsSheet.makeWindow(
            settings: Settings(from: Self.defaults),
            mirrorAvailable: Self.resources?.supportsMirror ?? false,
            version: Self.bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            save: { $0.save(to: Self.defaults) })
        sheet = window
        return window
    }
}
