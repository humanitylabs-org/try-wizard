import AppKit

/// Centres the red, yellow and green buttons in Wizard's own top bar (try-wizard#483). macOS places them for its thin
/// title bar, so over the taller bar they sat high in the corner. Moving them is not an official AppKit API: when the
/// title bar isn't built the way this expects, or there is no top bar, macOS's own places stay.
@MainActor final class WizardWindowButtons {
    /// A loading page draws a shorter bar before its real one: a new height counts once it has held this long.
    static let settle: TimeInterval = 0.6

    /// The page's top bar in CSS px; 0 when it has none.
    private(set) var barHeight: CGFloat = 0
    private var next: (height: CGFloat, timer: Timer)?
    /// macOS's own title bar height and button places, read before the first move so they can be put back.
    private var system: (height: CGFloat, origins: [CGPoint])?
    /// From the start of entering full screen until it is left, the buttons are AppKit's.
    private var fullScreen = false

    /// The page reported its bar's height, nil when it has none. `changed` runs once a new height counts.
    func report(_ bar: CGFloat?, changed: @escaping @MainActor () -> Void) {
        let height = bar ?? 0
        if height == next?.height { return }
        next?.timer.invalidate(); next = nil
        guard height != barHeight else { return }
        let timer = Timer(timeInterval: Self.settle, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.barHeight = height; self.next = nil
                changed()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        next = (height, timer)
    }

    /// The page with the bar is gone (setup and other pages that report nothing).
    func forget() {
        next?.timer.invalidate(); next = nil
        barHeight = 0
    }

    func willEnterFullScreen(_ window: NSWindow) {
        place(in: window, bar: 0)
        fullScreen = true
    }
    func didLeaveFullScreen() { fullScreen = false }

    /// The bar's height in window points as it stands in `window`: 0 while something else is at the window's top.
    func bar(of page: NSView, zoom: CGFloat, in window: NSWindow) -> CGFloat {
        guard let content = window.contentView else { return 0 }
        let atTop = page.convert(page.bounds, to: nil).maxY >= content.convert(content.bounds, to: nil).maxY - 1
        return atTop ? barHeight * zoom : 0
    }

    /// Centres the buttons in a bar this high (window points), with the left margin matching the top one. 0 puts back
    /// macOS's places.
    func place(in window: NSWindow, bar: CGFloat) {
        guard !fullScreen, !window.styleMask.contains(.fullScreen) else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        guard buttons.count == 3, let titleBar = buttons[0].superview, let container = titleBar.superview,
              let frameView = container.superview, frameView === window.contentView?.superview else { return }
        let size = buttons[0].frame.height
        let centred = bar >= size
        if system == nil, centred { system = (container.frame.height, buttons.map(\.frame.origin)) }
        guard let system else { return }   // never moved: they are where macOS put them
        let height = centred ? bar.rounded() : system.height
        container.frame = NSRect(x: container.frame.minX, y: frameView.bounds.height - height, width: container.frame.width, height: height)
        titleBar.frame = container.bounds
        let top = ((height - size) / 2).rounded()
        // A zoomed-out bar can be thinner than macOS's: the buttons then keep macOS's left margin, clear of the round corner.
        let left = max(top, system.origins[0].x)
        for (button, origin) in zip(buttons, system.origins) {
            button.setFrameOrigin(centred ? NSPoint(x: left + origin.x - system.origins[0].x, y: height - size - top) : origin)
        }
    }
}
