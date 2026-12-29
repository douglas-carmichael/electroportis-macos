// Runs a .saver bundle in a window, loading it the way the system does.
// Usage: ep-viewer <path to .saver> [--fullscreen]
import ScreenSaver

final class Host: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let path: String
    var window: NSWindow!
    var saver: ScreenSaverView!

    init(path: String) { self.path = path }

    func applicationDidFinishLaunching(_ note: Notification) {
        guard let bundle = Bundle(path: path), bundle.load(),
              let type = bundle.principalClass as? ScreenSaverView.Type else {
            fatalError("\(path) is not a screen saver this Mac can load")
        }
        let frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        saver = type.init(frame: frame, isPreview: false)!
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "ElectroPortis"
        window.contentView = saver
        window.collectionBehavior = .fullScreenPrimary
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        saver.startAnimation()
        if CommandLine.arguments.contains("--fullscreen") { window.toggleFullScreen(nil) }
        NSApp.activate()

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            guard window.attachedSheet == nil else { return event }
            switch event.charactersIgnoringModifiers {
            case "f": window.toggleFullScreen(nil)
            case "o": if let sheet = saver.configureSheet { window.beginSheet(sheet) }
            case "q", "\u{1b}": NSApp.terminate(nil)
            default: return event
            }
            return nil
        }
    }

    func windowWillClose(_ note: Notification) { saver.stopAnimation() }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

@main
enum Main {
    static func main() {
        guard CommandLine.arguments.count > 1 else {
            print("usage: ep-viewer <path to .saver> [--fullscreen]\nkeys: f full screen, o options, q quit")
            exit(2)
        }
        let host = Host(path: CommandLine.arguments[1])
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.delegate = host
        NSApplication.shared.run()
    }
}
