// The window buttons (try-wizard#483) in a real window. Run by test_window_buttons.py on macOS, compiled with
// App/WizardWindowButtons.swift.
import AppKit

@MainActor func check(_ ok: Bool, _ what: String, _ detail: Any = "") {
    print(ok ? "ok" : "FAIL", what, ok ? "" : "\(detail)")
    if !ok { exit(1) }
}
@MainActor func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

@MainActor func main() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    let root = NSView(), page = NSView()
    window.contentView = root
    page.frame = root.bounds; root.addSubview(page)
    window.orderFront(nil)
    let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map { window.standardWindowButton($0)! }
    /// The three buttons from the window's top left.
    func boxes() -> [NSRect] {
        buttons.map { b in
            let r = b.convert(b.bounds, to: nil)
            return NSRect(x: r.minX, y: window.frame.height - r.maxY, width: r.width, height: r.height)
        }
    }
    let system = boxes(), placed = WizardWindowButtons()
    var changes = 0
    func report(_ bar: CGFloat?) { placed.report(bar) { changes += 1 } }
    func place(_ zoom: CGFloat = 1) { placed.place(in: window, bar: placed.bar(of: page, zoom: zoom, in: window)) }

    place()
    check(boxes() == system, "no bar reported: macOS's places")

    // A loading page: its first, shorter bar never counts.
    report(34); run(0.2); report(44); run(0.3); report(44)
    check(changes == 0 && placed.barHeight == 0, "a bar that just appeared moves nothing yet")
    run(0.5)
    check(changes == 1 && placed.barHeight == 44, "the real bar counts once", [changes, placed.barHeight] as [Any])

    for zoom in [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2] as [CGFloat] {
        place(zoom)
        let b = boxes(), bar = 44 * zoom
        check(b.allSatisfy { abs($0.midY - bar / 2) <= 1 }, "zoom \(zoom): centred in a \(bar) pt bar", b)
        check(b[0].minX == max(b[0].minY, system[0].minX), "zoom \(zoom): the left margin matches the top one", b)
        check(b[1].minX - b[0].minX == system[1].minX - system[0].minX && b[2].minX - b[1].minX == system[2].minX - system[1].minX,
              "zoom \(zoom): macOS's own spacing", b)
        for button in buttons {
            let p = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            check(root.superview?.hitTest(p) === button, "zoom \(zoom): a click reaches the button")
        }
    }
    place()
    let centred = boxes()
    window.setContentSize(NSSize(width: 700, height: 500)); page.frame = root.bounds; place()
    check(boxes() == centred, "centred after a resize", boxes())

    page.frame.size.height -= 36; place()
    check(boxes() == system, "something native above the page: macOS's places", boxes())
    page.frame = root.bounds; place()
    check(boxes() == centred, "centred again without it", boxes())
    placed.place(in: window, bar: 0)
    check(boxes() == system, "one of the app's own screens: macOS's places", boxes())
    place()

    placed.willEnterFullScreen(window)
    check(boxes() == system, "full screen starts from macOS's places", boxes())
    place()
    check(boxes() == system, "nothing moves them on the way in", boxes())
    placed.didLeaveFullScreen(); place()
    check(boxes() == centred, "centred again on leaving", boxes())

    report(nil); run(0.8); place()
    check(changes == 2 && boxes() == system, "a page without a bar: macOS's places", boxes())
    report(44); run(0.8); report(34); placed.forget(); run(0.8); place()
    check(placed.barHeight == 0 && changes == 3 && boxes() == system, "a page that is gone counts no more", boxes())
    print("WINDOW_BUTTONS_OK")
}

NSApplication.shared.setActivationPolicy(.accessory)
MainActor.assumeIsolated { main() }
