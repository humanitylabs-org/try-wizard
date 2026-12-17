import AppKit
import CryptoKit
import WebKit

/// The window side of try-wizard#341 (Shared/EarlySetup.swift holds the logic): during a first install the window
/// shows WizardOS's own setup page (fetched at the release's pinned commit) at `wizard-setup://setup/`, and this handler answers it from the install's
/// `WizardEarlySetup`, so Name your Wizard and Connect brain can be answered while WizardOS downloads, unpacks and boots.
final class WizardSetupSchemeHandler: NSObject, WKURLSchemeHandler {
    static let shared = WizardSetupSchemeHandler()
    /// The answers of the install running now; nil = no install, every request is answered 404.
    var session: WizardEarlySetup?
    private var live = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        live.insert(id)
        let request = task.request
        guard let url = request.url, let session else {
            finish(task, id, WizardEarlySetup.Reply(status: 404, body: Data(#"{"error":"Not found."}"#.utf8), contentType: "application/json"))
            return
        }
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream { body = Self.read(stream) }
        session.handle(method: request.httpMethod ?? "GET", url: url, body: body) { [weak self] reply in
            DispatchQueue.main.async { self?.finish(task, id, reply) }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { live.remove(ObjectIdentifier(task)) }

    private func finish(_ task: WKURLSchemeTask, _ id: ObjectIdentifier, _ reply: WizardEarlySetup.Reply) {
        // WebKit throws if a stopped task is answered.
        guard live.remove(id) != nil, let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": reply.contentType, "Cache-Control": "no-store",
                                                            "Content-Length": String(reply.body.count)]) else { return }
        task.didReceive(response)
        task.didReceive(reply.body)
        task.didFinish()
    }

    private static func read(_ stream: InputStream) -> Data {
        var data = Data()
        stream.open(); defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
            if data.count > 12 * 1024 * 1024 { break }
        }
        return data
    }
}

extension WizardEarlySetup {
    /// The page's local copy: WizardOS's setup page at the commit the current WizardOS release pins (fetched, never
    /// built into the app), under Application Support.
    static var pageCache: URL { WizardShared.supportDir.appendingPathComponent("setup-page", isDirectory: true) }

    /// A session for this install, once WizardOS's setup page is here (nil offline: the window keeps the bar).
    /// Answers on the main queue.
    static func forThisInstall(done: @escaping (WizardEarlySetup?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            WizardSetupPageSource.fetch(cache: pageCache, feed: Store.osFeedURL) { root in
                DispatchQueue.main.async {
                    guard let root else { NSLog("Wizard: WizardOS's setup page couldn't be fetched; showing the install bar"); done(nil); return }
                    NSLog("Wizard: showing WizardOS's setup page from %@ while WizardOS installs", root.deletingLastPathComponent().lastPathComponent)
                    done(WizardEarlySetup(pageRoot: root, open: { NSWorkspace.shared.open($0) },
                                          sha256: { Data(SHA256.hash(data: $0)) }))
                }
            }
        }
    }

    /// Posts the answers to WizardOS's setup server one by one, then says where the window goes: setup itself (it
    /// goes on to waking the Wizard), or the brain step with WizardOS's reason when it refused the brain.
    func handOver(to setup: URL, done: @escaping (URL) -> Void) {
        func call(_ path: String, method: String, body: Data? = nil, type: String = "application/json", timeout: TimeInterval,
                  _ back: @escaping (Int, [String: Any]) -> Void) {
            guard let url = URL(string: path, relativeTo: setup)?.absoluteURL else { back(0, [:]); return }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            req.httpMethod = method; req.httpBody = body
            if body != nil { req.setValue(type, forHTTPHeaderField: "Content-Type") }
            URLSession.shared.dataTask(with: req) { data, resp, _ in
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
                DispatchQueue.main.async { back(status, json) }
            }.resume()
        }
        call("/api/state", method: "GET", timeout: 15) { [self] status, guest in
            var steps = applySteps(guestState: status == 200 ? guest : nil)[...]
            func next() {
                guard let step = steps.popFirst() else {
                    let target = landing(setup); forgetSecrets(); done(target); return
                }
                NSLog("Wizard: handing the early setup answer %@ to WizardOS", step.path)
                call(step.path, method: "POST", body: step.body, type: step.contentType, timeout: step.timeout) { [self] status, said in
                    if (200..<300).contains(status) { next(); return }
                    NSLog("Wizard: WizardOS setup answered %d to %@", status, step.path)
                    let why = said["error"] as? String
                    // The name is asked again by setup itself; a refused brain opens the brain step with the reason.
                    let target = step.isBrain
                        ? landing(setup, refused: why ?? "Your Wizard couldn't connect that brain yet. Connect it again.")
                        : setup
                    forgetSecrets(); done(target)
                }
            }
            next()
        }
    }
}
