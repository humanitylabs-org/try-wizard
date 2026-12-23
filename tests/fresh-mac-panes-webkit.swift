// The Fresh Mac check's pane probe in a real WKWebView (try-wizard#468), driven by tests/test-fresh-mac-panes.py on
// macOS (CI's macos-15 job). Compiled together with next/mac/App/WizardQAFrames.swift (the app's own frame report) as
// main.swift:
//   harness <shell url> <fresh-mac-panes.js> <pane> <out dir>
// It loads the shell page, sends the probe exactly as fresh-mac-check.sh does (`(<probe>)('<cmd>', '<pane>')`, comment
// lines dropped), polls `status` the way the check does, and writes <out>/status.json and <out>/frames.json.
import AppKit
import WebKit

@MainActor
final class PaneRun: NSObject, WKNavigationDelegate {
    let web: WKWebView
    let window: NSWindow
    let probe: String
    let pane: String
    let out: URL
    private var started = false

    init(probe: String, pane: String, out: URL) {
        UserDefaults.standard.register(defaults: ["QAHooks": true])   // WizardQAFrames installs only with QA hooks on
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        WizardQAFrames.install(into: cfg.userContentController)
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1120, height: 780), configuration: cfg)
        window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1120, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = web
        window.orderFrontRegardless()
        self.probe = probe; self.pane = pane; self.out = out
        super.init()
        web.navigationDelegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !started else { return }
        started = true
        Task { @MainActor in await self.drive() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail("load: \(error)") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail("load: \(error)") }

    func fail(_ why: String) { FileHandle.standardError.write(Data((why + "\n").utf8)); exit(2) }

    func eval(_ cmd: String) async -> String {
        await withCheckedContinuation { (c: CheckedContinuation<String, Never>) in
            web.evaluateJavaScript("(\(probe))('\(cmd)', '\(pane)')") { r, e in
                c.resume(returning: e.map { "ERROR \($0)" } ?? String(describing: r ?? "nil"))
            }
        }
    }

    func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }

    func drive() async {
        print("ready:", await eval("ready"))
        let opened = await eval("open")
        print("open:", opened)
        guard opened == "opening" else { fail("open answered \(opened)") ; return }
        var status = ""
        for _ in 0..<12 {   // the check's own loop: up to ~24 s, until a ready signal and at least 4 s
            await nap(2)
            status = await eval("status")
            if let d = try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any],
               d["readyMs"] as? Double != nil || d["readyMs"] as? Int != nil, (d["ms"] as? Double ?? 0) > 4000 { break }
        }
        await nap(3)
        status = await eval("status")
        try? Data(status.utf8).write(to: out.appendingPathComponent("status.json"))
        WizardQAFrames.shared.write(to: out.appendingPathComponent("frames.json").path)
        print("status:", status)
        exit(0)
    }
}

let args = CommandLine.arguments
guard args.count == 5, let url = URL(string: args[1]) else { print("usage: harness <url> <probe.js> <pane> <out dir>"); exit(2) }
let probeSource = (try? String(contentsOfFile: args[2], encoding: .utf8)) ?? ""
let probeSent = probeSource.split(separator: "\n", omittingEmptySubsequences: false)
    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let run = MainActor.assumeIsolated { PaneRun(probe: probeSent, pane: args[3], out: URL(fileURLWithPath: args[4])) }
MainActor.assumeIsolated { _ = run.web.load(URLRequest(url: url)) }
DispatchQueue.main.asyncAfter(deadline: .now() + 90) { FileHandle.standardError.write(Data("timed out\n".utf8)); exit(3) }
app.run()
