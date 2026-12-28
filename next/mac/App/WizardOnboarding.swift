import AppKit

/// The look of Robert's Mac onboarding screens 01 and 02 (James-approved, 27 Dec 2026), measured from his 1120×780
/// mockups: a subtle dark purple gradient, a lavender primary button with dark ink, and underlined lavender links.
/// Only the welcome and "Ready to install WizardOS" screens use it; every other overlay screen keeps its look.
enum WizardOnboardingStyle {
    static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
    static let base = rgb(0x0d0a19)
    static let glowTopRight = rgb(0x160f2a)
    static let glowBottomLeft = rgb(0x0f1124)
    static let title = rgb(0xf2efff)
    static let body = rgb(0xbdb3d7)
    static let lavender = rgb(0xb99bff)
    static let ink = rgb(0x1c1230)

    static let titleFont = NSFont.systemFont(ofSize: 28, weight: .medium)
    static let bodyFont = NSFont.systemFont(ofSize: 17)
    static let bodyLineHeight: CGFloat = 23
    static let buttonFont = NSFont.systemFont(ofSize: 14, weight: .medium)
    static let linkFont = NSFont.systemFont(ofSize: 14)

    static func body(_ text: String, color: NSColor = body) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.minimumLineHeight = bodyLineHeight; p.maximumLineHeight = bodyLineHeight
        p.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [.font: bodyFont, .foregroundColor: color, .paragraphStyle: p])
    }
}

/// The gradient behind the onboarding screens: #0d0a19 with a purple glow from the top right and a faint blue one
/// from the bottom left, as in the mockups.
final class WizardOnboardingBackdrop: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        WizardOnboardingStyle.base.setFill()
        bounds.fill()
        let w = bounds.width, h = bounds.height
        if let g = NSGradient(colorsAndLocations: (WizardOnboardingStyle.glowTopRight, 0),
                              (WizardOnboardingStyle.glowTopRight.blended(withFraction: 0.55, of: WizardOnboardingStyle.base) ?? WizardOnboardingStyle.base, 0.5),
                              (WizardOnboardingStyle.base.withAlphaComponent(0), 1)) {
            let r = max(w * 0.5, h * 0.62)
            let c = NSPoint(x: w * 0.74, y: 0)
            g.draw(fromCenter: c, radius: 0, toCenter: c, radius: r, options: [])
        }
        if let g = NSGradient(colors: [WizardOnboardingStyle.glowBottomLeft, WizardOnboardingStyle.base.withAlphaComponent(0)]) {
            let c = NSPoint(x: 0, y: h)
            g.draw(fromCenter: c, radius: 0, toCenter: c, radius: max(w * 0.36, 300), options: [])
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Robert's primary button: 300×32 pt, lavender, 8 pt corners, dark ink. Still an NSButton (Return, QA clicks, VoiceOver).
final class WizardPillButton: NSButton {
    override init(frame: NSRect) { super.init(frame: frame); setUp() }
    required init?(coder: NSCoder) { super.init(coder: coder); setUp() }
    private func setUp() {
        isBordered = false
        focusRingType = .default
        setButtonType(.momentaryChange)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 300, height: 32) }
    override var title: String { didSet { needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        (isHighlighted ? WizardOnboardingStyle.lavender.blended(withFraction: 0.18, of: .black)! : WizardOnboardingStyle.lavender).setFill()
        path.fill()
        let s = NSAttributedString(string: title, attributes: [.font: WizardOnboardingStyle.buttonFont, .foregroundColor: WizardOnboardingStyle.ink])
        let size = s.size()
        s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// An underlined lavender text link (Robert: "How it works", "Connect to an existing Wizard", "Change location").
/// An NSButton so it is keyboard reachable, clickable by the QA hooks and read by VoiceOver as a button.
final class WizardLinkButton: NSButton {
    var font_: NSFont = WizardOnboardingStyle.linkFont { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    /// Distance from the baseline to the underline's centre, measured from the mockups.
    var underlineOffset: CGFloat = 5.4 { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    convenience init(_ title: String, font: NSFont, underlineOffset: CGFloat, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title; self.target = target; self.action = action
        self.font_ = font; self.underlineOffset = underlineOffset
        isBordered = false
        setButtonType(.momentaryChange)
        setAccessibilityRole(.link)
    }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    private var ascent: CGFloat { ceil(font_.ascender) }
    override var firstBaselineOffsetFromTop: CGFloat { ascent }
    override var lastBaselineOffsetFromBottom: CGFloat { intrinsicContentSize.height - ascent }
    override var intrinsicContentSize: NSSize {
        let s = NSAttributedString(string: title, attributes: [.font: font_]).size()
        return NSSize(width: ceil(s.width), height: ascent + max(ceil(-font_.descender), ceil(underlineOffset + 1)))
    }
    override func draw(_ dirtyRect: NSRect) {
        let color = isHighlighted ? WizardOnboardingStyle.lavender.blended(withFraction: 0.3, of: .white)! : WizardOnboardingStyle.lavender
        let s = NSAttributedString(string: title, attributes: [.font: font_, .foregroundColor: color])
        // Flipped: draw(at:) puts the line's top at y, so the baseline lands at y + ascender.
        s.draw(at: NSPoint(x: 0, y: ascent - font_.ascender))
        color.setFill()
        NSRect(x: 0, y: ascent + underlineOffset - 0.5, width: ceil(s.size().width), height: 1).fill()
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
