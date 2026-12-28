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
    /// 14.5 pt: SF Pro at 14 drew Robert's links 6 % narrower than his mockup (measured on a real Mac).
    static let linkFont = NSFont.systemFont(ofSize: 14.5)

    static func body(_ text: String, color: NSColor = body) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.minimumLineHeight = bodyLineHeight; p.maximumLineHeight = bodyLineHeight
        p.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [.font: bodyFont, .foregroundColor: color, .paragraphStyle: p])
    }
}

/// The gradient behind the onboarding screens, measured from the mockups: #0d0a19 with a purple glow (#160f2a) from the
/// top right that fades out over about 500 pt, and a faint blue one (#0f1124) from the bottom left. Drawn with
/// CGGradient in sRGB so it fades smoothly (an NSGradient mixing colour spaces drew hard-edged rings on a real Mac).
final class WizardOnboardingBackdrop: NSView {
    override var isFlipped: Bool { true }
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static func c(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(Self.c(0x0d0a19))
        ctx.fill(bounds)
        let w = bounds.width, h = bounds.height
        if let g = CGGradient(colorsSpace: Self.srgb, colors: [Self.c(0x160f2a), Self.c(0x160f2a, 0)] as CFArray, locations: [0, 1]) {
            let c = CGPoint(x: w * 0.76, y: 0)
            ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: max(w * 0.45, 420), options: [])
        }
        if let g = CGGradient(colorsSpace: Self.srgb, colors: [Self.c(0x0f1124), Self.c(0x0f1124), Self.c(0x0f1124, 0)] as CFArray,
                              locations: [0, 0.3, 1]) {
            let c = CGPoint(x: 0, y: h)
            ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: max(w * 0.41, 380), options: [])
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
