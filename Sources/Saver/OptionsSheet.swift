import SwiftUI

struct OptionsSheet: View {
    @State var settings: Settings
    let original: Settings
    let mirrorAvailable: Bool
    let version: String
    let save: (Settings) -> Void
    let close: () -> Void

    static func makeWindow(settings: Settings, mirrorAvailable: Bool, version: String,
                           save: @escaping (Settings) -> Void) -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.title = "ElectroPortis Options"
        let view = OptionsSheet(settings: settings, original: settings, mirrorAvailable: mirrorAvailable,
                                version: version, save: save) { [weak window] in
            guard let window else { return }
            if let parent = window.sheetParent {
                parent.endSheet(window)
            } else {
                window.close()
            }
        }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        return window
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Style", selection: $settings.render.style) {
                        Text("Classic").tag(Style.classic)
                        Text("Luminous").tag(Style.luminous)
                        if mirrorAvailable { Text("Mirror").tag(Style.mirror) }
                    }
                    .pickerStyle(.segmented)
                    Text(styleDescription).font(.callout).foregroundStyle(.secondary)
                }
                Section {
                    Slider(value: $settings.speed, in: Settings.speedRange) {
                        Text("Speed")
                    } minimumValueLabel: { Text("Slow") } maximumValueLabel: { Text("Fast") }
                    if settings.render.style != .classic {
                        Slider(value: $settings.render.glow, in: 0...1) {
                            Text("Glow")
                        } minimumValueLabel: { Text("Off") } maximumValueLabel: { Text("Full") }
                        Slider(value: $settings.render.trails, in: 0...1) {
                            Text("Light trails")
                        } minimumValueLabel: { Text("Off") } maximumValueLabel: { Text("Long") }
                        Toggle("Use high dynamic range", isOn: $settings.hdr)
                    }
                    Toggle("Fill the screen", isOn: $settings.fillsPicture)
                    Picker("Multiple displays", selection: $settings.displays) {
                        Text("Spread across all").tag(DisplayMode.spanned)
                        Text("Same on each").tag(DisplayMode.mirrored)
                        Text("Different on each").tag(DisplayMode.independent)
                    }
                }
                Section {
                    Text("ElectroPaint is a work and US trademark of David Tristram (Tristram Visual). ElectroPortis \(version)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            HStack {
                Button("Restore Defaults") { settings = Settings() }
                Spacer()
                Button("Cancel") { save(original); close() }.keyboardShortcut(.cancelAction)
                Button("OK") { save(settings); close() }.keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        // Show changes in the preview as they are made; Cancel puts them back.
        .onChange(of: settings) { _, new in save(new) }
    }

    private var styleDescription: String {
        switch settings.render.style {
        case .classic: "Flat colour and thin outlines, as on a Silicon Graphics workstation."
        case .luminous: "Tinted glass with outlines that glow."
        case .mirror: "Polished metal. Ray tracing makes the tiles reflect one another."
        }
    }
}
