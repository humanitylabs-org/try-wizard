import Foundation
import WebKit

/// The Fresh Mac check's view inside each app pane (try-wizard#468), only while QA hooks are on
/// (`defaults write org.humanitylabs.wizard.mvp QAHooks -bool true`, which only the check sets).
///
/// Robert's fresh Mac (22 Dec 2026) drew the Importer and Messages panes as unstyled, dead HTML: WebKit refused each
/// app's own stylesheet and script in the sandboxed app frames (CSP 'self', WebKit bug 316847). The check's QA hook
/// `eval` runs in the main frame only, and a sandboxed app frame is another origin to it, so it can't see that. This
/// script runs in every frame, in its own content world (pages never see it or its handler), and reports only what a
/// person would see: the frame's address, the CSP refusals it logged, the body's computed font, and which of its own
/// stylesheets loaded (and which the page switched off itself: Wizard UX disables an app's bundled kit copy), and which
/// of its script files ran. The handler carries no native power: it keeps the last reports for `qa frames <file>`.
@MainActor
final class WizardQAFrames: NSObject, WKScriptMessageHandler {
    static let name = "wizardQAFrame"
    static let shared = WizardQAFrames()
    private var reports: [[String: Any]] = []

    /// Nothing is installed unless QA hooks are on: an owner's Mac never runs this script.
    static func install(into controller: WKUserContentController) {
        guard UserDefaults.standard.bool(forKey: "QAHooks") else { return }
        let world = WKContentWorld.world(name: "wizardQAFrames")
        controller.add(shared, contentWorld: world, name: name)
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, text.utf8.count < 64_000,
              let data = text.data(using: .utf8),
              var report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        report["mainFrame"] = message.frameInfo.isMainFrame
        report["frameURL"] = message.frameInfo.request.url?.absoluteString ?? ""
        reports.append(report)
        if reports.count > 400 { reports.removeFirst(reports.count - 400) }
    }

    /// `qa frames <file>`: every report since the last `qa frames-clear`, oldest first.
    func write(to path: String) {
        let doc: [String: Any] = ["version": 1, "reports": reports]
        if let d = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    func clear() { reports.removeAll() }

    /// Reports at DOMContentLoaded, load, 3 s and 12 s after load, at every CSP refusal and at the page's first script
    /// that ran. `scripts` lists the page's script files: `ran` when the file loaded and ran (its load event), false when
    /// it was refused or failed (its error event). That is how the check sees a pane's scripts ran when the pane sends no
    /// ready signal the main frame can see (a shell page such as the phone steps, sandboxed or not).
    static let script = """
    (() => {
      const violations = [], scripts = [];
      const post = why => {
        let font = '', sheets = [], links = [];
        try { if (document.body) font = getComputedStyle(document.body).fontFamily || ''; } catch (e) {}
        try { sheets = Array.from(document.styleSheets).slice(0, 60).map(s => s.href || 'inline'); } catch (e) {}
        try { links = Array.from(document.querySelectorAll('link[rel~="stylesheet"]')).slice(0, 60).map(l => ({ href: l.href, loaded: !!l.sheet, disabled: !!l.disabled })); } catch (e) {}
        try {
          window.webkit.messageHandlers.wizardQAFrame.postMessage(JSON.stringify({ why, href: String(location.href).slice(0, 2048),
            readyState: document.readyState, font: font.slice(0, 200), sheets, links, violations: violations.slice(0, 60),
            scripts: scripts.slice(0, 60), at: Date.now() }));
        } catch (e) {}
      };
      const script = ran => e => {
        const s = e.target;
        if (!s || s.tagName !== 'SCRIPT' || !s.src) return;
        scripts.push({ src: String(s.src).slice(0, 400), ran, at: Date.now() });
        if (ran && scripts.filter(x => x.ran).length === 1) post('script');
      };
      document.addEventListener('load', script(true), true);
      document.addEventListener('error', script(false), true);
      document.addEventListener('securitypolicyviolation', e => {
        violations.push({ blocked: String(e.blockedURI || '').slice(0, 400), directive: String(e.effectiveDirective || e.violatedDirective || '').slice(0, 80) });
        post('violation');
      }, true);
      document.addEventListener('DOMContentLoaded', () => post('domcontentloaded'));
      addEventListener('load', () => { post('load'); setTimeout(() => post('load+3s'), 3000); setTimeout(() => post('load+12s'), 12000); });
    })();
    """
}
