import Foundation

/// How several displays share the show.
enum DisplayMode: String, CaseIterable {
    case mirrored       // the same show on each, in step
    case spanned        // one picture across all of them
    case independent    // a different show on each
}

struct Settings: Equatable {
    var render = RenderSettings()
    var displays = DisplayMode.spanned
    var speed = 1.0
    var hdr = true
    /// Spread the tiles over the whole picture rather than keep to the middle.
    var fillsPicture = true

    static let speedRange = 0.1...2.0

    static let didChange = Notification.Name("EPSettingsDidChange")

    init() {}

    init(from defaults: UserDefaults) {
        if let s = defaults.string(forKey: "style").flatMap(Style.init) { render.style = s }
        if let d = defaults.string(forKey: "displays").flatMap(DisplayMode.init) { displays = d }
        if let g = defaults.object(forKey: "glow") as? Double, g.isFinite { render.glow = Float(min(max(g, 0), 1)) }
        if let t = defaults.object(forKey: "trails") as? Double, t.isFinite { render.trails = Float(min(max(t, 0), 1)) }
        if let s = defaults.object(forKey: "speed") as? Double, s.isFinite {
            speed = min(max(s, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        }
        if let h = defaults.object(forKey: "hdr") as? Bool { hdr = h }
        if let f = defaults.object(forKey: "fill") as? Bool { fillsPicture = f }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(render.style.rawValue, forKey: "style")
        defaults.set(displays.rawValue, forKey: "displays")
        defaults.set(Double(render.glow), forKey: "glow")
        defaults.set(Double(render.trails), forKey: "trails")
        defaults.set(speed, forKey: "speed")
        defaults.set(hdr, forKey: "hdr")
        defaults.set(fillsPicture, forKey: "fill")
        defaults.synchronize()
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
