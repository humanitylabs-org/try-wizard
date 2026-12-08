import AppKit
import WebKit

/// The brain sign-in round trip on the Connect brain step (Miguel, sprint mode): Claude's and ChatGPT's sign-in open in
/// a window of this app, on top of setup, instead of a browser tab the owner then has to leave for the app again.
/// Claude: the code its callback page carries is taken from the address and filled into setup's code box. ChatGPT: the
/// device page gets the one-time code typed in, and setup closes the window once its poll sees the sign-in.
/// Google (and so "Continue with Google") refuses embedded sign-in, so that path (and "Open in browser instead") hands the
/// same sign-in to the default browser; while it is pending the app watches the clipboard for this attempt's Claude
/// code and, when it is copied, comes to the front and fills it in. ChatGPT in the browser needs nothing pasted back:
/// the app comes to the front when setup sees the sign-in. The paste box stays as the last resort.
/// Codes are never logged or kept: they go to the page once, and a captured code is cleared from the clipboard.
///
/// Page → app: NativeBridge `signin.open` {provider, url, userCode?} and `signin.close` {activate?}; the page knows the
/// app has this window by `window.wizardSignInWindow` (set in App/main.swift). App → page: `window.wizardSignInEvent({provider, kind, value?, via?})` with kind
/// `code` (Claude's code), `browser` (moved to the default browser), `closed` (the owner closed the window).
final class WizardSignIn: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = WizardSignIn()
    weak var owner: WizardWindowController?

    private var provider: WizardSignInRules.Provider?
    private var startURL: URL?
    private var state: String?
    private var userCode: String?
    private weak var page: WKWebView?
    private var sheet: NSWindow?
    private var sheetWeb: WKWebView?
    private var popups: [WKWebView] = []
    private var clipboardTimer: Timer?
    private var clipboardSeen = 0
    private var clipboardUntil = Date.distantPast
    private var filledDevice = false

    // MARK: Page messages (NativeBridge "signin.", App/main.swift)

    /// `signin.open` {provider, url, userCode?} and `signin.close` {activate?}, from the setup page in `owner.web`.
    func handle(_ method: String, _ params: [String: Any]) {
        guard let web = owner?.web else { return }
        switch method {
        case "signin.open":
            guard let start = WizardSignInRules.start(provider: params["provider"] as? String ?? "", url: params["url"] as? String ?? "") else { return }
            var code: String? = nil
            if let c = params["userCode"] as? String, c.count <= 32, c.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) { code = c }
            present(start.0, start.1, userCode: code, page: web)
        case "signin.close":
            end(activate: params["activate"] as? Bool == true)
        default: break
        }
    }

    // MARK: The window

    private func present(_ p: WizardSignInRules.Provider, _ url: URL, userCode: String?, page: WKWebView) {
        end(activate: false)
        provider = p; startURL = url; self.page = page; self.userCode = userCode; filledDevice = false
        state = p == .claude ? WizardSignInRules.state(of: url) : nil
        if p == .claude { watchClipboard() }   // a "Copy code" inside the window is taken too

        guard let parent = owner?.window else { toBrowser(); return }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()            // the sign-in's cookies end with the window
        cfg.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self; web.uiDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false

        let size = NSSize(width: min(560, max(380, parent.frame.width - 60)), height: min(720, max(480, parent.frame.height - 60)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let content = NSView()
        window.contentView = content

        let title = NSTextField(labelWithString: p == .claude ? "Sign in with Claude" : "Sign in with ChatGPT")
        title.font = .boldSystemFont(ofSize: 13)
        let hint = NSTextField(labelWithString: p == .claude
                               ? "WizardOS fills in Claude's code for you."
                               : (userCode.map { "Your code: \($0)" } ?? "Sign in, then approve WizardOS."))
        hint.font = .systemFont(ofSize: 12); hint.textColor = .secondaryLabelColor
        hint.isSelectable = userCode != nil
        let browser = NSButton(title: "Open in browser instead", target: self, action: #selector(openInBrowser))
        browser.bezelStyle = .rounded
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelled))
        cancel.bezelStyle = .rounded; cancel.keyEquivalent = "\u{1b}"
        let labels = NSStackView(views: [title, hint]); labels.orientation = .vertical; labels.alignment = .leading; labels.spacing = 2
        let bar = NSStackView(views: [labels, NSView(), browser, cancel])
        bar.orientation = .horizontal; bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 12)
        bar.translatesAutoresizingMaskIntoConstraints = false
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        content.addSubview(bar); content.addSubview(web)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor), bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            web.topAnchor.constraint(equalTo: bar.bottomAnchor), web.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: content.trailingAnchor), web.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        sheet = window; sheetWeb = web
        web.load(URLRequest(url: url))
        NSApp.activate(ignoringOtherApps: true)
        parent.makeKeyAndOrderFront(nil)
        parent.beginSheet(window, completionHandler: nil)
    }

    private func closeSheet() {
        clipboardTimer?.invalidate(); clipboardTimer = nil
        popups.forEach { $0.stopLoading(); $0.removeFromSuperview() }; popups = []
        sheetWeb?.stopLoading(); sheetWeb?.navigationDelegate = nil; sheetWeb?.uiDelegate = nil; sheetWeb = nil
        if let sheet { sheet.sheetParent?.endSheet(sheet); sheet.orderOut(nil) }
        sheet = nil
    }

    /// Stops the pending sign-in (the page succeeded, changed brains or left the step).
    private func end(activate: Bool) {
        closeSheet()
        provider = nil; startURL = nil; state = nil; userCode = nil
        if activate { bringFront() }
    }

    private func bringFront() {
        NSApp.activate(ignoringOtherApps: true)
        owner?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func openInBrowser() { toBrowser() }
    @objc private func cancelled() {
        guard let p = provider else { closeSheet(); return }
        end(activate: true)
        send(["provider": p.rawValue, "kind": "closed"])
    }

    /// The same sign-in in the default browser; Claude's code is then watched for on the clipboard.
    private func toBrowser() {
        guard let p = provider, let url = startURL else { return }
        closeSheet()
        NSWorkspace.shared.open(url)
        if p == .claude { watchClipboard() }
        send(["provider": p.rawValue, "kind": "browser"])
    }

    // MARK: Codes

    private func deliver(_ code: String, via: String) {
        guard let p = provider else { return }
        end(activate: true)
        send(["provider": p.rawValue, "kind": "code", "value": code, "via": via])
    }

    private func watchClipboard() {
        clipboardTimer?.invalidate()
        clipboardSeen = NSPasteboard.general.changeCount   // only what is copied from now on
        clipboardUntil = Date().addingTimeInterval(20 * 60)
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkClipboard() }
    }

    private func checkClipboard() {
        guard provider == .claude, Date() < clipboardUntil else { clipboardTimer?.invalidate(); clipboardTimer = nil; return }
        let pb = NSPasteboard.general
        guard pb.changeCount != clipboardSeen else { return }
        clipboardSeen = pb.changeCount
        guard let text = pb.string(forType: .string), let code = WizardSignInRules.claudeClipboard(text, state: state) else { return }
        // The code works once and is now in setup's box: don't leave it on the clipboard.
        pb.clearContents()
        clipboardSeen = pb.changeCount
        deliver(code, via: "clipboard")
    }

    private func send(_ event: [String: Any]) {
        guard let page, let data = try? JSONSerialization.data(withJSONObject: event),
              let json = String(data: data, encoding: .utf8) else { return }
        page.evaluateJavaScript("window.wizardSignInEvent && window.wizardSignInEvent(\(json))")
    }

    // MARK: Navigation in the window

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if provider == .claude, let code = WizardSignInRules.claudeCode(from: url, state: state) {
            decisionHandler(.cancel); deliver(code, via: "window"); return
        }
        if WizardSignInRules.needsBrowser(url) { decisionHandler(.cancel); toBrowser(); return }
        // Mail links and the like leave the window; web pages stay in it.
        if !["https", "about", "blob", "data"].contains(url.scheme ?? "") {
            decisionHandler(.cancel)
            if ["http", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard provider == .claude, let url = webView.url, let code = WizardSignInRules.claudeCode(from: url, state: state) else { return }
        webView.stopLoading(); deliver(code, via: "window")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard provider == .chatgpt, !filledDevice, let code = userCode, let url = webView.url,
              WizardSignInRules.isDevicePage(url),
              let data = try? JSONSerialization.data(withJSONObject: [code]), let arg = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript(Self.fillDeviceCode + "(\(arg)[0])") { [weak self] result, _ in
            if result as? Bool == true { self?.filledDevice = true }
        }
    }

    /// Types the one-time code into ChatGPT's device page: one box, or one box per character.
    static let fillDeviceCode = #"""
    ((code) => {
      const set = (el, v) => {
        const d = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
        d.set.call(el, v);
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      };
      const boxes = [...document.querySelectorAll('input')].filter((i) => !i.disabled && !i.readOnly &&
        ['text', 'tel', ''].includes(i.type) && i.offsetParent !== null);
      if (!boxes.length) return false;
      const raw = code.replace(/[^A-Za-z0-9]/g, '');
      if (boxes.length > 1 && boxes.length >= raw.length) { boxes.slice(0, raw.length).forEach((b, k) => set(b, raw[k])); }
      else { set(boxes[0], code); }
      boxes[0].focus();
      return true;
    })
    """#

    /// Sign-in pop-ups (e.g. "Continue with Apple") open over the page in the same window; Google's go to the browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, WizardSignInRules.needsBrowser(url) { toBrowser(); return nil }
        guard let host = sheetWeb else { return nil }
        let popup = WKWebView(frame: host.frame, configuration: configuration)
        popup.navigationDelegate = self; popup.uiDelegate = self
        popup.autoresizingMask = [.width, .height]
        host.superview?.addSubview(popup, positioned: .above, relativeTo: host)
        popup.frame = host.frame
        popups.append(popup)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let i = popups.firstIndex(where: { $0 === webView }) else { return }
        popups.remove(at: i).removeFromSuperview()
    }
}
