import AppKit

/// Centres the window buttons in Wizard's top bar. macOS places them for its own thin title bar, so over the taller
/// bar they sat high in the corner. The left margin matches the top one.
@MainActor
final class WizardWindowButtons {
    /// What the page reports as its "bar" when it has none (Shared/DragRegions.swift `script`), in CSS px.
    static let noBar: CGFloat = 28
    /// Anything taller is not a title bar.
    static let maxBar: CGFloat = 80

    /// A loading page draws a shorter bar before its real one: a new height counts once it has held this long.
    static let settle = Duration.milliseconds(600)

    /// The page's top bar in CSS px; 0 when it has none.
    private(set) var barHeight: CGFloat = 0
    private var next: (height: CGFloat, task: Task<Void, Never>)?

    /// Takes the header height the page reported. A hidden bar (full screen chat) reports 0: nothing changes.
    func report(_ header: CGFloat, changed: @escaping @MainActor () -> Void) {
        guard header > 0 else { return }
        let height = header == Self.noBar ? 0 : header
        if height == next?.height { return }
        next?.task.cancel()
        next = nil
        guard height != barHeight else { return }
        next = (height, Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settle)
            guard !Task.isCancelled, let self else { return }
            self.barHeight = height
            self.next = nil
            changed()
        })
    }

    /// macOS's own title bar height and button places, read before the first move so they can be put back.
    private var system: (height: CGFloat, origins: [CGPoint])?

    /// `bar` is the page's top bar in view points. 0, or a bar no taller than the system's, restores macOS's places.
    /// Returns true when a button moved.
    @discardableResult
    func place(in window: NSWindow, bar: CGFloat) -> Bool {
        // In full screen AppKit owns the title bar and the buttons.
        guard !window.styleMask.contains(.fullScreen) else { return false }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        guard buttons.count == 3, let titleBar = buttons[0].superview, let container = titleBar.superview,
              let frameView = container.superview else { return false }
        if system == nil { system = (container.frame.height, buttons.map(\.frame.origin)) }
        guard let system else { return false }
        let before = buttons.map { $0.convert($0.bounds, to: nil) }

        let custom = bar > system.height + 1 && bar <= Self.maxBar
        let height = custom ? bar.rounded() : system.height
        var frame = container.frame
        frame.size.height = height
        frame.origin.y = frameView.bounds.height - height
        container.frame = frame
        titleBar.frame = container.bounds
        if custom {
            let size = buttons[0].frame.height
            let margin = ((height - size) / 2).rounded()
            let spacing = system.origins[1].x - system.origins[0].x
            for (i, button) in buttons.enumerated() {
                button.setFrameOrigin(NSPoint(x: margin + CGFloat(i) * spacing, y: margin))
            }
        } else {
            for (button, origin) in zip(buttons, system.origins) { button.setFrameOrigin(origin) }
        }
        return before != buttons.map { $0.convert($0.bounds, to: nil) }
    }
}
