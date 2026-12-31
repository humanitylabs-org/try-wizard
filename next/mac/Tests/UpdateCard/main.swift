// The update card (try-wizard#482) in a real window over a real WKWebView. Run by test_update_notice_to_page.py on macOS,
// compiled with App/WizardUpdateCard.swift.
import AppKit
import WebKit

@MainActor func check(_ ok: Bool, _ what: String, _ detail: Any = "") {
    print(ok ? "ok" : "FAIL", what, ok ? "" : "\(detail)")
    if !ok { exit(1) }
}
@MainActor func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

@MainActor func main() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640), styleMask: [.titled, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    let root = NSView(); window.contentView = root
    let web = WKWebView(), overlay = WizardScreenOverlay(), card = WizardUpdateCard()
    for v in [web, overlay] {
        v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v)
        NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: root.leadingAnchor), v.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                     v.topAnchor.constraint(equalTo: root.topAnchor), v.bottomAnchor.constraint(equalTo: root.bottomAnchor)])
    }
    overlay.onCover = { card.pageCovered = $0 }
    var extent: CGFloat = -1
    card.onExtent = { extent = $0 }
    card.attach(to: root)
    overlay.isHidden = true
    func box() -> [String: Any] { card.qaState }
    func num(_ key: String) -> CGFloat { box()[key] as? CGFloat ?? -1 }

    check(card.isHidden && extent == 0, "no notice: no card")
    card.label.stringValue = "Update 406 available — ready to restart"
    card.noticeOn = true
    root.layoutSubtreeIfNeeded()
    check(!card.isHidden, "a notice nobody claimed shows the card")
    check(web.frame == root.bounds, "the page keeps the whole window", web.frame)
    check(num("width") <= 340 && num("right") == 10 && num("top") == 44, "the card is small, top right, below the top bar", box())
    check(num("height") < 120 && extent == num("top") + num("height"), "one line and a row of buttons high", [box(), extent])
    for b in [card.action, card.later] {
        let p = b.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), to: root)
        check(root.hitTest(p)?.isDescendant(of: b) == true, "a click reaches \(b.title), not the page")
        check(card.bounds.contains(b.convert(b.bounds, to: card)), "\(b.title) is inside the card")
        check(b.frame.width <= b.fittingSize.width + 1, "\(b.title) keeps its own size", b.frame)
    }
    check(root.hitTest(NSPoint(x: 400, y: 300))?.isDescendant(of: card) == false, "the rest of the page stays clickable")

    let oneLine = num("height")
    card.label.stringValue = String(repeating: "The update could not be installed and Wizard put the old one back. ", count: 5)
    card.refresh()
    check(num("height") > oneLine && num("width") <= 340, "a long text wraps inside the card", box())
    card.action.isHidden = true; card.later.isHidden = true
    card.label.stringValue = "Checking for updates…"; card.refresh()
    check(num("height") < oneLine && (box()["buttons"] as? [Any])?.isEmpty == true, "no button, no empty button row", box())
    card.action.isHidden = false; card.later.isHidden = false; card.refresh()

    card.pageBarHeight = 68
    check(num("top") == 78, "a zoomed-in top bar pushes the card down", box())
    card.pageBarHeight = 0
    window.setContentSize(NSSize(width: 380, height: 560))
    check(num("right") == 10 && root.bounds.width - num("width") - 10 >= 0 && web.frame == root.bounds, "fits the smallest window", box())

    // The page shows the notice; a reload gives the next page a moment to say so too.
    card.pageNotices = true
    check(card.isHidden, "a page that claims the notice: no card")
    card.pageLoadStarted()
    check(card.isHidden && !card.pageNotices, "a new page: no claim, and no card yet")
    run(1)
    card.pageLoadStarted()
    check(card.isHidden, "still waiting for the new page")
    run(2.4)
    check(!card.isHidden, "no claim came: the card shows")
    card.pageNotices = true; card.pageLoadStarted(); run(0.5); card.pageNotices = true; run(3.2)
    check(card.isHidden, "the new page claims it: the card never shows")

    // The app's own screen covers the page (reload shows Connecting… first; can't reach stays).
    overlay.isHidden = false
    check(card.isHidden, "a screen over a page that had claimed waits first")
    run(3.4)
    check(!card.isHidden, "a screen that stays shows the card")
    overlay.isHidden = true
    check(card.isHidden, "back on the page that shows it")
    card.pageNotices = false
    card.pageLoadStarted()
    check(!card.isHidden, "a page after one that never claimed: the card stays")

    card.noticeOn = false
    check(card.isHidden && extent == 0, "Later: gone")
    print("UPDATE_CARD_OK")
}
MainActor.assumeIsolated { NSApplication.shared.setActivationPolicy(.accessory); main() }
