// The launch test's control (launch-smoke.sh --self-test): a tiny app that opens a window like WizardOS, then blocks
// its main thread for good, the way try-wizard#241 looked to its owner. The launch test must call it "not responding";
// if it ever doesn't (a macOS update, a broken probe), the detector is broken and the release gate must not pass.
import AppKit

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 420),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Launch test control"
        w.makeKeyAndOrderFront(nil)
        window = w
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            NSLog("launch-smoke-hang: blocking the main thread")
            while true { sleep(60) }
        }
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
