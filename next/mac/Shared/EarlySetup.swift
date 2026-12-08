import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Name your Wizard and Connect brain while WizardOS still downloads, unpacks and boots (try-wizard#341).
///
/// Both steps are pages of the setup server inside WizardOS (next/guest/overlay/opt/wizard/setup), so on a fresh Mac
/// they could only show once the guest was up: the owner watched the install bar for minutes first. The Mac app
/// carries that same page (Contents/Resources/GuestUpdate/overlay/opt/wizard/setup), so during a first install the
/// window shows it from the app (`wizard-setup://setup/`) and this object answers the page's name and brain calls
/// itself, keeping the answers in memory only. Once WizardOS answers, `applySteps()` are posted to its setup server
/// and the window opens the real setup page, which goes straight on to waking the Wizard.
///
/// The Claude sign-in is finished here as soon as the code is pasted (Anthropic's code would not wait for the unpack);
/// ChatGPT's sign-in runs inside WizardOS, so choosing it is kept and its sign-in starts once WizardOS is ready.
public final class WizardEarlySetup {
    public static let scheme = "wizard-setup"
    public static let home = URL(string: "wizard-setup://setup/")!

    public enum Brain: Equatable {
        case apikey(provider: String, key: String)
        case claude(token: String)
        case tinfoil(key: String)
        case chatgpt
        public var kind: String {
            switch self {
            case .apikey: return "apikey"
            case .claude: return "claude"
            case .tinfoil: return "private"
            case .chatgpt: return "chatgpt"
            }
        }
        var label: String {
            switch self {
            case .apikey(let provider, _): return (provider == "openrouter" ? "OpenRouter" : "Anthropic") + " key"
            case .claude: return "Claude account"
            case .tinfoil: return "Tinfoil (private)"
            case .chatgpt: return "ChatGPT account"
            }
        }
    }

    public struct Reply: Equatable {
        public var status: Int
        public var body: Data
        public var contentType: String
        static func json(_ value: Any, status: Int = 200) -> Reply {
            Reply(status: status, body: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8),
                  contentType: "application/json")
        }
        static func error(_ text: String, status: Int = 400) -> Reply { json(["error": text], status: status) }
    }

    /// One call the Mac makes to WizardOS's setup server once it answers.
    public struct Step: Equatable {
        public var path: String
        public var body: Data
        public var contentType: String
        public var timeout: TimeInterval
        public var isBrain: Bool
    }

    // Claude Code's own sign-in, the same link and exchange the setup server and hermes_brain.py `claude` use.
    static let claudeAuthorize = "https://claude.com/cai/oauth/authorize"
    static let claudeClient = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let claudeRedirect = "https://platform.claude.com/oauth/code/callback"
    static let claudeTokenURLs = ["https://platform.claude.com/v1/oauth/token", "https://console.anthropic.com/v1/oauth/token"]

    public private(set) var name = ""
    public private(set) var portrait: Data?
    public private(set) var brain: Brain?
    /// The install line the page shows (fraction 0...1 and what happens now).
    public var install: (fraction: Double, line: String) = (0, "")
    /// Set while the Mac hands the answers to WizardOS (the page says so instead of the install line).
    public var applying: String?
    /// Called once the owner has chosen a brain (the Mac hands the answers over then if WizardOS is already up).
    public var onAnswered: (() -> Void)?
    private var claude: (attempt: String, verifier: String, state: String, url: URL)?
    private var claudeBusy = false

    let pageRoot: URL
    let open: (URL) -> Bool
    let sha256: (Data) -> Data
    let random: (Int) -> Data
    let post: (_ url: URL, _ body: Data, _ done: @escaping (Int, Data?) -> Void) -> Void

    public init(pageRoot: URL, open: @escaping (URL) -> Bool, sha256: @escaping (Data) -> Data,
                random: @escaping (Int) -> Data = WizardEarlySetup.secureRandom,
                post: @escaping (_ url: URL, _ body: Data, _ done: @escaping (Int, Data?) -> Void) -> Void = WizardEarlySetup.httpPost) {
        self.pageRoot = pageRoot; self.open = open; self.sha256 = sha256; self.random = random; self.post = post
    }

    /// The setup page this app carries, or nil (a developer build without the guest update has none).
    public static func bundledPage(resources: URL?) -> URL? {
        guard let root = resources?.appendingPathComponent("GuestUpdate/overlay/opt/wizard/setup/static", isDirectory: true),
              FileManager.default.fileExists(atPath: root.appendingPathComponent("index.html").path) else { return nil }
        return root
    }

    /// Something to hand over: a name at least (the page asks for it first).
    public var hasAnswers: Bool { !name.isEmpty }

    public func state() -> [String: Any] {
        var s: [String: Any] = ["name": name, "hasPortrait": portrait != nil, "verified": false, "done": false,
                                "preboot": true, "bringOffered": false,
                                "privateFirst": ["on": false, "offered": true, "supported": false],
                                "install": ["fraction": install.fraction, "line": applying ?? install.line]]
        if let brain { s["brain"] = ["kind": brain.kind, "label": brain.label, "later": brain == .chatgpt] }
        else { s["brain"] = NSNull() }
        return s
    }

    // MARK: The page's calls

    public func handle(method: String, url: URL, body: Data?, reply: @escaping (Reply) -> Void) {
        let path = url.path.isEmpty ? "/" : url.path
        if method == "GET" || method == "HEAD" {
            if path == "/api/state" { reply(.json(state())); return }
            if path == "/api/portrait" {
                guard let portrait else { reply(.error("No portrait yet.", status: 404)); return }
                reply(Reply(status: 200, body: portrait, contentType: Self.imageType(portrait))); return
            }
            if path.hasPrefix("/api/") { reply(.error(Self.notYet, status: 404)); return }
            reply(file(path)); return
        }
        guard method == "POST" else { reply(.error("Not allowed.", status: 405)); return }
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        switch path {
        case "/api/name":
            let clean = String(String(describing: json["name"] ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
            guard json["name"] is String, !clean.isEmpty else { reply(.error("Give your Wizard a name.")); return }
            name = clean
            reply(.json(state()))
        case "/api/portrait":
            // The page sends the picture as base64 here (a custom-scheme request may lose a raw file body).
            let data = (json["base64"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
            if data.isEmpty { portrait = nil; reply(.json(state())); return }
            guard data.count <= 6 * 1024 * 1024 else { reply(.error("Pick an image under 6 MB.")); return }
            guard Self.isImage(data) else { reply(.error("Use a PNG, JPEG, WebP, or GIF image.")); return }
            portrait = data
            reply(.json(state()))
        case "/api/brain":
            let provider = json["provider"] as? String ?? ""
            let key = (json["key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard json["kind"] as? String == "apikey" else { reply(.error("Unknown brain.")); return }
            guard provider == "anthropic" || provider == "openrouter" else { reply(.error("Choose Anthropic or OpenRouter.")); return }
            guard key.count >= 20, !key.contains(where: \.isWhitespace) else { reply(.error("That key doesn't look right. Paste the whole key.")); return }
            choose(.apikey(provider: provider, key: key)); reply(.json(state())); onAnswered?()
        case "/api/brain/private":
            let key = (json["key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { reply(.error("Paste your Tinfoil API key. You make one at dash.tinfoil.sh, under API Keys.")); return }
            guard (20...512).contains(key.count), key.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) }) else {
                reply(.error("That key doesn't look right. Paste the whole Tinfoil API key.")); return
            }
            choose(.tinfoil(key: key)); reply(.json(state())); onAnswered?()
        case "/api/brain/chatgpt/later":
            choose(.chatgpt); reply(.json(state())); onAnswered?()
        case "/api/brain/chatgpt/cancel":
            reply(.json(["status": "idle", "attempt": json["attempt"] ?? NSNull()]))
        case "/api/brain/claude/start":
            guard let attempt = Self.attempt(json["attempt"]) else { reply(.error("A valid sign-in attempt ID is required.")); return }
            let verifier = Self.base64url(random(32))
            let state = Self.base64url(random(32))
            let challenge = Self.base64url(sha256(Data(verifier.utf8)))
            let link = Self.claudeLink(challenge: challenge, state: state)
            claude = (attempt, verifier, state, link)
            // `open: false`: the page opens it in the app's own sign-in window (App/WizardSignIn.swift), not the browser.
            let opened = json["open"] as? Bool == false ? false : open(link)
            reply(.json(["status": "waiting", "attempt": attempt, "url": link.absoluteString, "openedOnMac": opened]))
        case "/api/brain/claude/open":
            guard let attempt = Self.attempt(json["attempt"]), let c = claude, c.attempt == attempt else {
                reply(.error("This sign-in is no longer current. Sign in with Claude again.", status: 409)); return
            }
            reply(.json(["opened": open(c.url), "attempt": attempt]))
        case "/api/brain/claude":
            finishClaude(json, reply: reply)
        default:
            reply(.error(Self.notYet, status: 404))
        }
    }

    static let notYet = "That works once setup finishes."

    private func choose(_ b: Brain) { brain = b; claude = nil }

    private func finishClaude(_ json: [String: Any], reply: @escaping (Reply) -> Void) {
        guard let attempt = Self.attempt(json["attempt"]), let c = claude, c.attempt == attempt, !claudeBusy else {
            reply(.error("This sign-in is no longer current. Sign in with Claude again.", status: 409)); return
        }
        let (code, state) = Self.claudePasted(json["code"] as? String ?? "")
        guard !code.isEmpty else { reply(.error("Paste the code Claude showed you after you signed in.")); return }
        if !state.isEmpty && state != c.state {
            reply(.error("That code is from another sign-in. Use the code from the page that just opened, or sign in with Claude again."))
            return
        }
        let payload: [String: Any] = ["grant_type": "authorization_code", "code": code, "redirect_uri": Self.claudeRedirect,
                                      "client_id": Self.claudeClient, "code_verifier": c.verifier, "state": c.state,
                                      "expires_in": 31_536_000]
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        claudeBusy = true
        exchange(body, urls: Self.claudeTokenURLs) { [weak self] result in
            guard let self else { return }
            self.claudeBusy = false
            switch result {
            case .success(let token):
                self.claude = nil   // a code works once
                self.brain = .claude(token: token)
                reply(.json(self.state()))
                self.onAnswered?()
            case .failure(let error):
                // A refused code can't be used again: the page starts a fresh sign-in on 409.
                if error.refused { self.claude = nil }
                reply(.error(error.text, status: error.refused ? 409 : 502))
            }
        }
    }

    struct ExchangeError: Error { var text: String; var refused: Bool }

    /// hermes_brain.py `claude_exchange`: the live host first, the old one as a fallback (404/405/5xx/unreachable).
    func exchange(_ body: Data, urls: [String], done: @escaping (Result<String, ExchangeError>) -> Void) {
        guard let first = urls.first, let url = URL(string: first) else {
            done(.failure(ExchangeError(text: "Claude's sign-in service couldn't be reached. Try again in a moment.", refused: false)))
            return
        }
        post(url, body) { [weak self] status, data in
            let said = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
            if status == 0 || status == 404 || status == 405 || status >= 500 {
                self?.exchange(body, urls: Array(urls.dropFirst()), done: done); return
            }
            if status == 200 {
                let token = said["access_token"] as? String ?? ""
                if token.isEmpty || token.contains(where: \.isWhitespace) {
                    done(.failure(ExchangeError(text: "Claude's sign-in finished without a usable sign-in. Sign in again.", refused: true)))
                } else { done(.success(token)) }
                return
            }
            if status == 429 {
                done(.failure(ExchangeError(text: "Claude's sign-in is busy right now. Wait a minute, then sign in again.", refused: true)))
                return
            }
            var detail = (said["error_description"] as? String) ?? ""
            if detail.isEmpty, let e = said["error"] as? String { detail = e }
            if detail.isEmpty, let e = said["error"] as? [String: Any] { detail = (e["message"] as? String) ?? (e["type"] as? String) ?? "" }
            done(.failure(ExchangeError(text: "Claude didn't accept that code" + (detail.isEmpty ? "" : " (\(detail.prefix(120)))")
                                        + ". Sign in again and paste the new code.", refused: true)))
        }
    }

    // MARK: Handing the answers to WizardOS

    /// The calls that make WizardOS's setup hold these answers, in order. `guestState` is its /api/state: a setup
    /// that already has a brain or is finished is never overwritten (then nothing is posted).
    public func applySteps(guestState: [String: Any]?) -> [Step] {
        guard hasAnswers else { return [] }
        if let g = guestState, g["done"] as? Bool == true || (g["brain"].map { !($0 is NSNull) } ?? false) { return [] }
        func json(_ path: String, _ value: [String: Any], timeout: TimeInterval = 60, brain: Bool = false) -> Step {
            Step(path: path, body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data(), contentType: "application/json",
                 timeout: timeout, isBrain: brain)
        }
        var steps = [json("/api/name", ["name": name])]
        if let portrait { steps.append(Step(path: "/api/portrait", body: portrait, contentType: Self.imageType(portrait), timeout: 60, isBrain: false)) }
        switch brain {
        case .apikey(let provider, let key)?: steps.append(json("/api/brain", ["kind": "apikey", "provider": provider, "key": key], timeout: 180, brain: true))
        case .claude(let token)?: steps.append(json("/api/brain/claude/token", ["token": token], timeout: 180, brain: true))
        // Tinfoil: setup waits for the private agent (up to 5 minutes on a first start).
        case .tinfoil(let key)?: steps.append(json("/api/brain/private", ["key": key], timeout: 420, brain: true))
        case .chatgpt?, nil: break
        }
        return steps
    }

    /// Where the window goes after the hand-over: setup itself; with `?brain=` it opens that brain's sign-in (ChatGPT,
    /// or a brain WizardOS refused, with `setup_error` saying why).
    public func landing(_ setup: URL, refused: String? = nil) -> URL {
        var c = URLComponents(url: setup, resolvingAgainstBaseURL: false) ?? URLComponents()
        var q: [URLQueryItem] = []
        if let brain, refused != nil || brain == .chatgpt { q.append(URLQueryItem(name: "brain", value: brain.kind)) }
        if let refused { q.append(URLQueryItem(name: "setup_error", value: String(refused.prefix(300)))) }
        c.queryItems = q.isEmpty ? nil : q
        return c.url ?? setup
    }

    /// After the hand-over nothing secret stays in the Mac app.
    public func forgetSecrets() { brain = brain == .chatgpt ? .chatgpt : nil; claude = nil }

    // MARK: Files of the page

    func file(_ path: String) -> Reply {
        var rel = path == "/" || path == "/index.html" ? "index.html" : path
        if rel.hasPrefix("/static/") { rel = String(rel.dropFirst("/static/".count)) }
        let parts = rel.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0 == ".." || $0 == "." || $0.hasPrefix(".") }) else {
            return .error("Not found.", status: 404)
        }
        let url = parts.reduce(pageRoot) { $0.appendingPathComponent($1) }
        guard url.standardizedFileURL.path.hasPrefix(pageRoot.standardizedFileURL.path + "/"),
              let data = try? Data(contentsOf: url) else { return .error("Not found.", status: 404) }
        let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8",
                     "png": "image/png", "svg": "image/svg+xml", "json": "application/json"]
        return Reply(status: 200, body: data, contentType: types[url.pathExtension.lowercased()] ?? "application/octet-stream")
    }

    // MARK: Helpers

    static func attempt(_ value: Any?) -> String? {
        guard let s = value as? String, s.count == 32, s.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return s
    }

    /// (code, state) from what the owner pasted: Anthropic's `code#state`, or the whole callback address.
    static func claudePasted(_ text: String) -> (String, String) {
        let t = text.filter { !$0.isWhitespace }
        if t.contains("?") && t.contains("code="), let items = URLComponents(string: t)?.queryItems {
            return (items.first { $0.name == "code" }?.value ?? "", items.first { $0.name == "state" }?.value ?? "")
        }
        guard let hash = t.firstIndex(of: "#") else { return (t, "") }
        return (String(t[..<hash]), String(t[t.index(after: hash)...]))
    }

    static func claudeLink(challenge: String, state: String) -> URL {
        var c = URLComponents(string: claudeAuthorize)!
        c.queryItems = [URLQueryItem(name: "code", value: "true"), URLQueryItem(name: "client_id", value: claudeClient),
                        URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "redirect_uri", value: claudeRedirect),
                        URLQueryItem(name: "scope", value: "user:inference"), URLQueryItem(name: "code_challenge", value: challenge),
                        URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state)]
        // URLComponents leaves ':' in a query value; the setup server's urlencode escapes it. Match it.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: ":", with: "%3A").replacingOccurrences(of: "/", with: "%2F")
        return c.url!
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func isImage(_ d: Data) -> Bool {
        let b = [UInt8](d.prefix(12))
        if b.starts(with: [0xff, 0xd8, 0xff]) || b.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return true }
        if b.count >= 12, b[8...11].elementsEqual(Array("WEBP".utf8)) { return true }
        return b.starts(with: Array("GIF87a".utf8)) || b.starts(with: Array("GIF89a".utf8))
    }

    static func imageType(_ d: Data) -> String {
        let b = [UInt8](d.prefix(12))
        if b.starts(with: [0xff, 0xd8, 0xff]) { return "image/jpeg" }
        if b.starts(with: [0x89, 0x50]) { return "image/png" }
        if b.starts(with: Array("GIF".utf8)) { return "image/gif" }
        return "image/webp"
    }

    public static func secureRandom(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    /// A JSON POST with the headers Anthropic's token endpoint wants (it refuses browser-looking requests). Status 0 =
    /// not reachable.
    public static func httpPost(_ url: URL, _ body: Data, _ done: @escaping (Int, Data?) -> Void) {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"; req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("axios/1.7.9", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async { done(status, data) }
        }.resume()
    }
}
