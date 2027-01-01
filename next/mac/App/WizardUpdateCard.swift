import AppKit

/// Wizard for Mac's own update notice (try-wizard#482): a small card over the top right of the window, like the
/// notifications the Wizard page draws. It floats above the page and the app's own screens and never moves them.
/// `WizardUpdater` owns its words, its two buttons and their guards; this view owns where it sits and when it shows.
@MainActor final class WizardUpdateCard: NSView {
    static let maxWidth: CGFloat = 340
    static let gap: CGFloat = 10
    /// Just under Wizard's own top bar (34 pt), and clear of the window buttons on a screen without one.
    static let topBar: CGFloat = 34
    /// How long a page that comes after one showing the notice gets to say it shows it too.
    static let graceSeconds: TimeInterval = 3
    private static let padding: CGFloat = 12

    let label = NSTextField(wrappingLabelWithString: "")
    let action = NSButton(title: "Update and restart", target: nil, action: nil)
    let later = NSButton(title: "Later", target: nil, action: nil)
    private let row = NSStackView()
    private var top: NSLayoutConstraint?

    /// There is a notice to show.
    var noticeOn = false { didSet { refresh() } }
    /// The page shows the notice itself (`updates.notices`), so the card stays away.
    var pageNotices = false {
        didSet {
            if pageNotices { endGrace() }
            refresh()
        }
    }
    /// One of the app's own screens (setup, an error, can't reach) lies over the page and hides the page's notice.
    var pageCovered = false {
        didSet {
            guard pageCovered != oldValue else { return }
            if pageCovered, pageNotices { beginGrace() }
            refresh()
        }
    }
    /// Wizard's top bar as the page reports it, in window points (0 when it has none): the card sits below it.
    var pageBarHeight: CGFloat = 0 { didSet { refresh() } }
    /// The card's lower edge measured from the window's top, 0 while it is hidden: the app's own screens start their
    /// text below it when they would otherwise reach under it.
    var onExtent: (CGFloat) -> Void = { _ in }
    var bottomEdge: CGFloat { isHidden ? 0 : (top?.constant ?? 0) + fittingSize.height }

    /// A new page replaced the last one and has claimed nothing yet.
    func pageLoadStarted() {
        guard pageNotices else { return }   // a grace period that already runs keeps its end
        beginGrace()
        pageNotices = false
    }

    private var grace: Timer?
    private func beginGrace() {
        endGrace()
        let timer = Timer(timeInterval: Self.graceSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.endGrace(); self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        grace = timer
    }
    private func endGrace() { grace?.invalidate(); grace = nil }

    func attach(to root: NSView, describedAs name: String = "Wizard for Mac update") {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35); shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        self.shadow = shadow
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel(name)

        label.font = .systemFont(ofSize: 12); label.textColor = .labelColor
        label.maximumNumberOfLines = 0
        label.preferredMaxLayoutWidth = Self.maxWidth - 2 * Self.padding
        row.orientation = .horizontal; row.spacing = 8
        row.setViews([later, action], in: .trailing)
        let column = NSStackView(views: [label, row])
        column.orientation = .vertical; column.alignment = .trailing; column.spacing = 10
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        root.addSubview(self)
        let top = topAnchor.constraint(equalTo: root.topAnchor, constant: Self.topBar + Self.gap)
        self.top = top
        NSLayoutConstraint.activate([
            top,
            trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.gap),
            widthAnchor.constraint(equalToConstant: Self.maxWidth),
            label.widthAnchor.constraint(equalTo: column.widthAnchor),
            column.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.padding),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.padding),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.padding)])
        followSystemAppearance()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(followSystemAppearance),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
        refresh()
    }

    /// Everything the card shows is set: place it, and show or hide it.
    func refresh() {
        row.isHidden = action.isHidden && later.isHidden
        top?.constant = max(Self.topBar, pageBarHeight) + Self.gap
        isHidden = !noticeOn || grace != nil || (pageNotices && !pageCovered)
        onExtent(bottomEdge)
    }

    /// The app pins its windows to dark, so the card reads the Mac's own Light/Dark setting, like a notification.
    @objc private func followSystemAppearance() {
        let dark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        // Resolved on every draw, under the card's own appearance: a CGColor kept from before would stay light or dark.
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.borderWidth = 1; layer?.cornerRadius = 12
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    /// For the QA hooks: where the card is, from the window's top left, and what it offers.
    var qaState: [String: Any] {
        guard let root = superview else { return [:] }
        root.layoutSubtreeIfNeeded()
        return ["visible": !isHidden, "right": root.bounds.maxX - frame.maxX, "top": root.bounds.maxY - frame.maxY,
                "width": frame.width, "height": frame.height, "text": label.stringValue,
                "buttons": [later, action].filter { !$0.isHidden && !row.isHidden }.map { ["title": $0.title, "enabled": $0.isEnabled] }]
    }
}

/// The app's own full-window screens (setup, errors, can't reach). It says when it covers the page.
final class WizardScreenOverlay: NSView {
    var onCover: (Bool) -> Void = { _ in }
    override var isHidden: Bool { didSet { if isHidden != oldValue { onCover(!isHidden) } } }
}
