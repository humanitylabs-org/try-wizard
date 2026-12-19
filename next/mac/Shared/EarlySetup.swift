import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Name your Wizard and Connect brain while WizardOS still downloads, unpacks and boots (try-wizard#341).
///
/// Both steps are pages of WizardOS's own setup (humanitylabs-org/wizard-setup, pinned in each WizardOS release as
/// `components.wizard-setup`), so on a fresh Mac they could only show once the guest was up. The Mac app does not carry
/// that page: when a first install starts it fetches the page at the commit the current WizardOS release pins
/// (`WizardSetupPageSource`), the window shows it at `wizard-setup://setup/` in its early ("preboot") mode, and this
/// object answers the page's name and brain calls itself, keeping the answers in memory only. Once WizardOS answers,
/// `applySteps()` are posted to its setup server and the window opens the real setup page, which goes straight on to
/// waking the Wizard. Offline (the page can't be fetched) the window keeps the plain install bar.
///
/// The Claude sign-in is finished here as soon as the code is pasted (Anthropic's code would not wait for the unpack).
/// ChatGPT's sign-in runs here too (James, 15 Dec 2026: it used to wait for WizardOS): the same OpenAI device login
/// Hermes runs (hermes_cli/auth_codex.py, same client and endpoints), answered through the same
/// /api/brain/chatgpt/start + GET /api/brain/chatgpt?attempt= calls the page makes to WizardOS's setup, and the tokens
/// are handed over to /api/brain/chatgpt/token (hermes_brain.py `codextoken`). A page that still asks for
/// /api/brain/chatgpt/later (an older setup page) keeps the old deferred sign-in.
public final class WizardEarlySetup {
    public static let scheme = "wizard-setup"
    public static let home = URL(string: "wizard-setup://setup/")!

    public enum Brain: Equatable {
        case apikey(provider: String, key: String)
        case claude(token: String)
        case tinfoil(key: String)
        /// ChatGPT chosen, its sign-in left to WizardOS (an older setup page).
        case chatgpt
        /// ChatGPT signed in here: Hermes's device login finished on the Mac.
        case chatgptSignedIn(access: String, refresh: String)
        public var kind: String {
            switch self {
            case .apikey: return "apikey"
            case .claude: return "claude"
            case .tinfoil: return "private"
            case .chatgpt, .chatgptSignedIn: return "chatgpt"
            }
        }
        var label: String {
            switch self {
            case .apikey(let provider, _): return (provider == "openrouter" ? "OpenRouter" : "Anthropic") + " key"
            case .claude: return "Claude account"
            case .tinfoil: return "Tinfoil (private)"
            case .chatgpt, .chatgptSignedIn: return "ChatGPT account"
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

    // Hermes's own ChatGPT (OpenAI Codex) device login, pinned Hermes v0.23.6 hermes_cli/auth_constants.py +
    // auth_codex.py (_codex_request_device_code, _codex_poll_authorization_code, _codex_exchange_authorization_code).
    static let codexIssuer = "https://auth.openai.com"
    static let codexClient = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let codexTokenURL = "https://auth.openai.com/oauth/token"
    static let codexDeviceURL = "https://auth.openai.com/codex/device"
    static let codexMaxWait: TimeInterval = 15 * 60
    static let codexMaxBlips = 6
    // ChatGPT's browser sign-in (Miguel, 17 Dec 2026: "click, OpenAI's login opens, approve, done"): Hermes's own
    // authorization-code + PKCE login (pinned Hermes hermes_cli/auth_codex_browser.py), same client. OpenAI accepts
    // only this loopback callback for the client (checked live 17 Dec 2026: :1455 and :1457 redirect to log-in,
    // :1456, other paths and other hosts answer 400), so the Mac listens on 127.0.0.1:1455 and the address says localhost.
    static let codexAuthorizeURL = "https://auth.openai.com/oauth/authorize"
    static let codexBrowserPort: UInt16 = 1455
    static let codexBrowserRedirect = "http://localhost:1455/auth/callback"

    public private(set) var name = ""
    public private(set) var portrait: Data?
    public private(set) var brain: Brain?
    /// The install line the page shows (fraction 0...1 and what happens now).
    public var install: (fraction: Double, line: String) = (0, "")
    /// Set while the Mac hands the answers to WizardOS (the page says so instead of the install line).
    public var applying: String?
    /// The owner tapped "I've done this" on the optional Tailscale card (try-wizard#428); handed to WizardOS last.
    public private(set) var tailscaleReady = false
    /// Called once the owner has chosen a brain (the Mac hands the answers over then if WizardOS is already up).
    public var onAnswered: (() -> Void)?
    private var claude: (attempt: String, verifier: String, state: String, url: URL)?
    private var claudeBusy = false
    /// The ChatGPT device login running now (the page's attempt), as WizardOS's setup reports it.
    struct Codex {
        var attempt: String
        var status = "starting"
        var userCode: String?
        var deviceAuthID: String?
        var interval: TimeInterval = 5
        var started = Date()
        var blips = 0
        var openedOnMac: Bool?
        var error: String?
        /// "browser": the browser sign-in (no user code); nil: the device login.
        var flow: String?
        var verifier: String?
        var oauthState: String?
        var authURL: URL?
    }
    /// A browser sign-in's listener lives only while its attempt waits: another attempt, a cancel, an error or the
    /// callback itself closes it.
    private(set) var codex: Codex? {
        didSet { if codex?.attempt != oldValue?.attempt || !["starting", "waiting"].contains(codex?.status ?? "") { stopCallback() } }
    }
    /// Stops the browser sign-in's loopback listener (nil when none runs).
    private var codexStop: (() -> Void)?
    private func stopCallback() { codexStop?(); codexStop = nil }
    /// The ChatGPT sign-in is told to the Mac (onAnswered) once the page has seen it, so the page closes the sign-in
    /// window before the hand-over moves the window on (or after `codexToldAfter` seconds if the page never asks).
    private var codexTold = true
    static let codexToldAfter: TimeInterval = 5

    /// The owner has finished Connect brain here (a ChatGPT sign-in counts once the page has seen it).
    public var answered: Bool { brain != nil && codexTold }

    let pageRoot: URL
    let open: (URL) -> Bool
    let sha256: (Data) -> Data
    let random: (Int) -> Data
    let post: (_ url: URL, _ body: Data, _ done: @escaping (Int, Data?) -> Void) -> Void
    /// OpenAI's device login: a POST with this content type (JSON or a form), status 0 = not reachable.
    let openaiPost: (_ url: URL, _ body: Data, _ contentType: String, _ done: @escaping (Int, Data?) -> Void) -> Void
    /// Runs the block after that many seconds (the device login's poll), on the main queue.
    let after: (_ seconds: TimeInterval, _ block: @escaping () -> Void) -> Void
    let now: () -> Date
    /// Listens on 127.0.0.1:`port` for the browser sign-in's callback and calls `got` (main queue) with each callback
    /// request's target (`/auth/callback?code=…`). Gives the stop call, or nil when the port is taken.
    let callback: (_ port: UInt16, _ got: @escaping (String) -> Void) -> (() -> Void)?

    public init(pageRoot: URL, open: @escaping (URL) -> Bool, sha256: @escaping (Data) -> Data,
                random: @escaping (Int) -> Data = WizardEarlySetup.secureRandom,
                post: @escaping (_ url: URL, _ body: Data, _ done: @escaping (Int, Data?) -> Void) -> Void = WizardEarlySetup.httpPost,
                openaiPost: @escaping (_ url: URL, _ body: Data, _ contentType: String, _ done: @escaping (Int, Data?) -> Void) -> Void = WizardEarlySetup.openaiHTTPPost,
                after: @escaping (_ seconds: TimeInterval, _ block: @escaping () -> Void) -> Void = { s, b in DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: b) },
                now: @escaping () -> Date = Date.init,
                callback: @escaping (_ port: UInt16, _ got: @escaping (String) -> Void) -> (() -> Void)? = WizardEarlySetup.loopbackCallback) {
        self.pageRoot = pageRoot; self.open = open; self.sha256 = sha256; self.random = random; self.post = post
        self.openaiPost = openaiPost; self.after = after; self.now = now; self.callback = callback
    }

    /// Something to hand over: a name at least (the page asks for it first).
    public var hasAnswers: Bool { !name.isEmpty }

    public func state() -> [String: Any] {
        var s: [String: Any] = ["name": name, "hasPortrait": portrait != nil, "verified": false, "done": false,
                                "preboot": true, "bringOffered": false,
                                "privateFirst": ["on": false, "offered": true, "supported": false],
                                // The page signs in to ChatGPT right here (an older Mac app leaves this out: deferred).
                                "chatgptEarly": true,
                                // …and in the browser, with OpenAI's own login page (the page asks with flow: browser).
                                "chatgptBrowser": true,
                                "tailscaleReady": tailscaleReady,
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
            if path == "/api/brain/chatgpt" {
                let attempt = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "attempt" }?.value
                reply(codexView(attempt)); return
            }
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
        case "/api/tailscale-ready":
            // The Tailscale card's "I've done this" (wizard-setup#12): kept here, handed to WizardOS after the brain.
            tailscaleReady = true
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
        case "/api/brain/chatgpt/start":
            startCodex(json, reply: reply)
        case "/api/brain/chatgpt/open":
            guard let attempt = Self.attempt(json["attempt"]), let c = codex, c.attempt == attempt, c.status == "waiting" else {
                reply(.error("This sign-in attempt is no longer waiting.", status: 409)); return
            }
            reply(.json(["opened": open(c.authURL ?? URL(string: Self.codexDeviceURL)!), "attempt": attempt]))
        case "/api/brain/chatgpt/cancel":
            if let attempt = Self.attempt(json["attempt"]), codex?.attempt == attempt { codex = nil }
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

    private func choose(_ b: Brain) { brain = b; claude = nil; codex = nil; codexTold = true }

    // MARK: ChatGPT: Hermes's device login, run on the Mac

    private func startCodex(_ json: [String: Any], reply: @escaping (Reply) -> Void) {
        guard let attempt = Self.attempt(json["attempt"]) else { reply(.error("A valid sign-in attempt ID is required.")); return }
        if let c = codex {
            if c.attempt == attempt { reply(.json(["status": c.status, "attempt": attempt])); return }
            if c.status == "starting" || c.status == "waiting" {
                reply(.error("Cancel the previous sign-in before starting another.", status: 409)); return
            }
        }
        claude = nil
        if case .chatgptSignedIn? = brain { brain = nil }   // a new sign-in replaces the last one
        codexTold = true
        codex = Codex(attempt: attempt, started: now())
        // `open: false`: the page opens the device page in the app's own sign-in window with the code typed in.
        let openHere = json["open"] as? Bool != false
        if json["flow"] as? String == "browser", startBrowserCodex(attempt, openHere: openHere) {
            reply(.json(["status": "waiting", "attempt": attempt, "flow": "browser"])); return
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["client_id": Self.codexClient])) ?? Data()
        reply(.json(["status": "starting", "attempt": attempt]))
        requestDeviceCode(attempt, body: body, openHere: openHere, tries: 1)
    }

    private func codexFail(_ attempt: String, _ text: String) {
        guard codex?.attempt == attempt else { return }
        codex?.status = "error"; codex?.error = text
    }

    // MARK: ChatGPT in the browser: Hermes's authorization-code + PKCE login, its callback on this Mac

    /// Starts the browser sign-in; false when the callback port is taken (a Codex CLI sign-in running), so the caller
    /// goes on with the device login, as Hermes does.
    private func startBrowserCodex(_ attempt: String, openHere: Bool) -> Bool {
        let verifier = Self.base64url(random(32)), state = Self.base64url(random(32))
        let url = Self.codexBrowserLink(challenge: Self.base64url(sha256(Data(verifier.utf8))), state: state)
        guard let stop = callback(Self.codexBrowserPort, { [weak self] target in self?.codexCallback(attempt, target) }) else {
            NSLog("Wizard: ChatGPT's sign-in port %d is taken; using the sign-in code instead", Int(Self.codexBrowserPort))
            return false
        }
        codex?.flow = "browser"; codex?.verifier = verifier; codex?.oauthState = state; codex?.authURL = url
        codex?.status = "waiting"
        codexStop = stop
        if openHere { codex?.openedOnMac = open(url) }
        after(Self.codexMaxWait) { [weak self] in
            guard let self, let c = self.codex, c.attempt == attempt, c.status == "waiting" else { return }
            self.codexFail(attempt, "ChatGPT's sign-in timed out. Try again.")
        }
        return true
    }

    /// OpenAI sent the browser back: this attempt's code is swapped for tokens; another attempt's callback is ignored.
    func codexCallback(_ attempt: String, _ target: String) {
        guard let c = codex, c.attempt == attempt, c.flow == "browser", c.status == "waiting", let verifier = c.verifier,
              let items = URLComponents(string: "http://localhost" + target)?.queryItems else { return }
        let value = { (name: String) in items.first { $0.name == name }?.value ?? "" }
        guard value("state") == c.oauthState else { return }
        if !value("error").isEmpty {
            codexFail(attempt, value("error") == "access_denied" ? "ChatGPT's sign-in was cancelled. Try again."
                                                                 : "ChatGPT's sign-in didn't finish. Try again.")
            return
        }
        let code = value("code")
        guard !code.isEmpty, code.count <= 4096, !code.contains(where: \.isWhitespace) else {
            codexFail(attempt, "ChatGPT's sign-in finished without a usable sign-in. Try again."); return
        }
        stopCallback()
        exchangeCodex(attempt, ["authorization_code": code, "code_verifier": verifier], tries: 1, redirect: Self.codexBrowserRedirect)
    }

    /// Hermes `_codex_browser_authorize_url`, the same parameters in the same order.
    static func codexBrowserLink(challenge: String, state: String) -> URL {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let q: [(String, String)] = [("response_type", "code"), ("client_id", codexClient), ("redirect_uri", codexBrowserRedirect),
                                     ("scope", "openid profile email offline_access"), ("code_challenge", challenge),
                                     ("code_challenge_method", "S256"), ("id_token_add_organizations", "true"), ("state", state)]
        let query = q.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
        return URL(string: codexAuthorizeURL + "?" + query)!
    }

    /// Step 1 (hermes `_codex_request_device_code`): a user code, retried on 429 like Hermes (2 s, 4 s, 8 s).
    private func requestDeviceCode(_ attempt: String, body: Data, openHere: Bool, tries: Int) {
        openaiPost(URL(string: Self.codexIssuer + "/api/accounts/deviceauth/usercode")!, body, "application/json") { [weak self] status, data in
            guard let self, self.codex?.attempt == attempt, self.codex?.status == "starting" else { return }
            if status == 429 && tries < 4 {
                self.after(TimeInterval(1 << tries)) { self.requestDeviceCode(attempt, body: body, openHere: openHere, tries: tries + 1) }
                return
            }
            if status == 429 { self.codexFail(attempt, "OpenAI is busy with sign-ins right now. Wait a minute, then try again."); return }
            guard status == 200, let d = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
                  let code = d["user_code"] as? String, !code.isEmpty, let device = d["device_auth_id"] as? String, !device.isEmpty else {
                self.codexFail(attempt, status == 0 ? "ChatGPT's sign-in service couldn't be reached. Check the internet, then try again."
                                                     : "ChatGPT's sign-in didn't start. Try again.")
                return
            }
            // Hermes: interval = max(3, int(interval or 5)); OpenAI sends it as a string.
            let raw = (d["interval"] as? NSNumber)?.doubleValue ?? Double(d["interval"] as? String ?? "") ?? 5
            self.codex?.userCode = code; self.codex?.deviceAuthID = device; self.codex?.interval = max(3, raw.rounded(.down))
            self.codex?.status = "waiting"
            if openHere { self.codex?.openedOnMac = self.open(URL(string: Self.codexDeviceURL)!) }
            self.pollCodex(attempt)
        }
    }

    /// Step 3 (hermes `_codex_poll_authorization_code`): every interval until signed in; 403/404 = not yet.
    private func pollCodex(_ attempt: String) {
        guard let c = codex, c.attempt == attempt, c.status == "waiting" else { return }
        after(c.interval) { [weak self] in
            guard let self, let c = self.codex, c.attempt == attempt, c.status == "waiting",
                  let device = c.deviceAuthID, let code = c.userCode else { return }
            if self.now().timeIntervalSince(c.started) > Self.codexMaxWait {
                self.codexFail(attempt, "ChatGPT's sign-in timed out. Try again."); return
            }
            let body = (try? JSONSerialization.data(withJSONObject: ["device_auth_id": device, "user_code": code])) ?? Data()
            self.openaiPost(URL(string: Self.codexIssuer + "/api/accounts/deviceauth/token")!, body, "application/json") { [weak self] status, data in
                guard let self, self.codex?.attempt == attempt, self.codex?.status == "waiting" else { return }
                if status == 0 {
                    self.codex?.blips += 1
                    if (self.codex?.blips ?? 0) >= Self.codexMaxBlips {
                        self.codexFail(attempt, "ChatGPT's sign-in service couldn't be reached. Check the internet, then try again.")
                    } else { self.pollCodex(attempt) }
                    return
                }
                self.codex?.blips = 0
                if status == 403 || status == 404 { self.pollCodex(attempt); return }
                guard status == 200, let d = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else {
                    self.codexFail(attempt, "ChatGPT's sign-in stopped. Try again."); return
                }
                self.exchangeCodex(attempt, d, tries: 1, redirect: Self.codexIssuer + "/deviceauth/callback")
            }
        }
    }

    /// Step 4 (hermes `_codex_exchange_authorization_code`): the code and verifier for the tokens; a dropped
    /// connection is tried twice more (a sign-in the owner already approved is not thrown away).
    private func exchangeCodex(_ attempt: String, _ d: [String: Any], tries: Int, redirect: String) {
        let code = d["authorization_code"] as? String ?? "", verifier = d["code_verifier"] as? String ?? ""
        guard !code.isEmpty, !verifier.isEmpty else { codexFail(attempt, "ChatGPT's sign-in finished without a usable sign-in. Try again."); return }
        let form = Self.form([("grant_type", "authorization_code"), ("code", code),
                              ("redirect_uri", redirect), ("client_id", Self.codexClient),
                              ("code_verifier", verifier)])
        codex?.status = "exchanging"   // still "waiting" to the page; no second poll
        openaiPost(URL(string: Self.codexTokenURL)!, form, "application/x-www-form-urlencoded") { [weak self] status, data in
            guard let self, self.codex?.attempt == attempt, self.codex?.status == "exchanging" else { return }
            if status == 0 && tries < 3 {
                self.after(TimeInterval(tries)) { self.exchangeCodex(attempt, d, tries: tries + 1, redirect: redirect) }
                return
            }
            let t = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
            let access = t["access_token"] as? String ?? "", refresh = t["refresh_token"] as? String ?? ""
            guard status == 200, !access.isEmpty, !access.contains(where: \.isWhitespace), !refresh.contains(where: \.isWhitespace) else {
                self.codexFail(attempt, status == 429 ? "OpenAI is busy with sign-ins right now. Wait a minute, then try again."
                                                      : "ChatGPT's sign-in didn't finish. Try again.")
                return
            }
            self.brain = .chatgptSignedIn(access: access, refresh: refresh)
            self.claude = nil
            self.codex?.status = "signed-in"; self.codex?.deviceAuthID = nil; self.codex?.verifier = nil
            self.codexTold = false
            self.after(Self.codexToldAfter) { [weak self] in self?.tellCodexSignedIn() }
        }
    }

    private func tellCodexSignedIn() {
        guard !codexTold, case .chatgptSignedIn? = brain else { return }
        codexTold = true
        onAnswered?()
    }

    /// What WizardOS's setup answers to GET /api/brain/chatgpt?attempt= (server.py get_codex), never a token.
    func codexView(_ attempt: String?) -> Reply {
        defer { if codex?.attempt == attempt, codex?.status == "signed-in" { after(0) { [weak self] in self?.tellCodexSignedIn() } } }
        guard let attempt, let c = codex, c.attempt == attempt else { return .error("This sign-in attempt is no longer current.", status: 409) }
        var v: [String: Any] = ["status": c.status == "exchanging" ? "waiting" : c.status, "attempt": attempt]
        if let code = c.userCode { v["userCode"] = code; v["url"] = Self.codexDeviceURL }
        if c.flow == "browser", let u = c.authURL { v["flow"] = "browser"; v["url"] = u.absoluteString }
        if let o = c.openedOnMac { v["openedOnMac"] = o }
        if let e = c.error { v["error"] = e }
        if c.status == "signed-in", let b = brain { v["brain"] = ["kind": b.kind, "provider": "openai-codex", "label": b.label] }
        return .json(v)
    }

    /// application/x-www-form-urlencoded, every reserved character escaped.
    static func form(_ pairs: [(String, String)]) -> Data {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return Data(pairs.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
    }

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
        case .chatgptSignedIn(let access, let refresh)?:
            steps.append(json("/api/brain/chatgpt/token", ["access_token": access, "refresh_token": refresh], timeout: 180, brain: true))
        case .chatgpt?, nil: break
        }
        // Last, after the brain (the hand-over stops at the first refused step), and only when WizardOS's setup says it
        // takes the call: its state carries `tailscaleReady` as true/false (wizard-setup#12); an older one would answer 404.
        if tailscaleReady, guestState?["tailscaleReady"] is Bool { steps.append(json("/api/tailscale-ready", [:])) }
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
    public func forgetSecrets() { brain = brain == .chatgpt ? .chatgpt : nil; claude = nil; codex = nil }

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

    /// The browser sign-in's callback listener: 127.0.0.1 (and ::1 when it can, since a browser may try localhost
    /// over IPv6 first) on `port`. Each `GET /auth/callback?…` is handed to `got` on the main queue and answered with
    /// a short page; anything else gets 404. Nil when 127.0.0.1:`port` can't be bound.
    public static func loopbackCallback(port: UInt16, got: @escaping (String) -> Void) -> (() -> Void)? {
        func listen6() -> Int32 {
            #if canImport(Darwin)
            let fd = socket(AF_INET6, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET6, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            guard fd >= 0 else { return -1 }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
            var a = sockaddr_in6(); a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = port.bigEndian; a.sin6_addr = in6addr_loopback
            let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            guard ok == 0, listen(fd, 16) == 0 else { close(fd); return -1 }
            return fd
        }
        func listen4() -> Int32 {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            guard fd >= 0 else { return -1 }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard ok == 0, listen(fd, 16) == 0 else { close(fd); return -1 }
            return fd
        }
        let v4 = listen4()
        guard v4 >= 0 else { return nil }
        let fds = [v4, listen6()].filter { $0 >= 0 }
        let lock = NSLock(); var stopped = false
        let isStopped = { lock.lock(); defer { lock.unlock() }; return stopped }
        let thread = Thread {
            var polls = fds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            while !isStopped() {
                guard poll(&polls, nfds_t(polls.count), 250) > 0 else { continue }
                for i in polls.indices where polls[i].revents & Int16(POLLIN) != 0 {
                    let c = accept(polls[i].fd, nil, nil)
                    if c >= 0 { serveCallback(c, got: got) }
                }
            }
            fds.forEach { close($0) }
        }
        thread.name = "Wizard ChatGPT sign-in callback"
        thread.start()
        return { lock.lock(); stopped = true; lock.unlock() }
    }

    /// One callback connection: read the request head (8 KB, 5 s at most), answer, close.
    static func serveCallback(_ c: Int32, got: @escaping (String) -> Void) {
        defer { close(c) }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var head = Data(), buf = [UInt8](repeating: 0, count: 2048)
        while head.count < 8192, !head.contains(Data("\r\n\r\n".utf8)) {
            let n = read(c, &buf, buf.count)
            if n <= 0 { break }
            head.append(contentsOf: buf[0..<n])
        }
        let line = String(decoding: head.prefix { $0 != 0x0d && $0 != 0x0a }, as: UTF8.self).split(separator: " ")
        let target = line.count >= 2 && line[0] == "GET" ? String(line[1]) : ""
        let ours = target.hasPrefix("/auth/callback?") || target == "/auth/callback"
        let page = ours ? callbackPage : "Not found."
        let body = Data(page.utf8)
        let reply = Data(("HTTP/1.1 \(ours ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\n"
                          + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n").utf8) + body
        _ = reply.withUnsafeBytes { write(c, $0.baseAddress, reply.count) }
        if ours { DispatchQueue.main.async { got(target) } }
    }

    static let callbackPage = "<!doctype html><meta charset=utf-8><meta name=viewport content=\"width=device-width\"><title>Signed in</title>"
        + "<body style=\"font:16px -apple-system,system-ui,sans-serif;background:#111;color:#eee;display:grid;place-items:center;height:90vh\">"
        + "<div style=\"text-align:center\"><h2>Signed in to ChatGPT</h2><p>You can close this tab and go back to Wizard.</p></div>"
        + "<script>setTimeout(()=>window.close(),1500)</script>"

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

    /// A POST to OpenAI's device login (15 s, like Hermes). An explicit User-Agent: a request without one was turned
    /// away at OpenAI's edge (HTTP 530) when this was built. Status 0 = not reachable.
    public static func openaiHTTPPost(_ url: URL, _ body: Data, _ contentType: String, _ done: @escaping (Int, Data?) -> Void) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "POST"; req.httpBody = body
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Wizard-Mac-early-setup", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async { done(status, data) }
        }.resume()
    }
}

/// Where the early window's setup page comes from: WizardOS's own setup page (humanitylabs-org/wizard-setup) at the
/// commit the installed WizardOS release pins, never a copy built into the Mac app. The release is the OS feed's
/// `wizardosRelease` (the disk being installed; `releases/stable` only when the feed doesn't say) ->
/// humanitylabs-org/wizard-os `releases/<version>.json` `components.wizard-setup.commit`; the page
/// is that commit's `static/` folder from GitHub's archive, kept under `<cache>/<commit>/static` so a retried install
/// does not fetch it again. Any failure (offline, a manifest without the pin) gives nil: the window keeps the bar.
public enum WizardSetupPageSource {
    public static let releases = URL(string: "https://raw.githubusercontent.com/humanitylabs-org/wizard-os/main/releases/")!
    public static let repo = "humanitylabs-org/wizard-setup"

    /// `releases/stable`'s version (\d+.\d+.\d+), or nil.
    public static func stableVersion(_ data: Data?) -> String? {
        guard let data else { return nil }
        let v = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = v.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        return v
    }

    /// The wizard-setup commit a release manifest pins (40 hex, this repo only), or nil.
    public static func pinnedCommit(_ manifest: Data?) -> String? {
        guard let manifest, let json = (try? JSONSerialization.jsonObject(with: manifest)) as? [String: Any],
              let components = json["components"] as? [String: Any], let pin = components["wizard-setup"] as? [String: Any],
              pin["repo"] as? String == repo, let commit = (pin["commit"] as? String)?.lowercased(),
              commit.count == 40, commit.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return commit
    }

    public static func manifestURL(_ version: String) -> URL { releases.appendingPathComponent("\(version).json") }
    public static func archiveURL(_ commit: String) -> URL {
        URL(string: "https://codeload.github.com/\(repo)/tar.gz/\(commit)")!
    }

    /// The page of `commit` already in the cache, or nil.
    public static func cached(_ cache: URL, commit: String) -> URL? {
        let page = cache.appendingPathComponent(commit, isDirectory: true).appendingPathComponent("static", isDirectory: true)
        return FileManager.default.fileExists(atPath: page.appendingPathComponent("index.html").path) ? page : nil
    }

    /// The WizardOS release the disk this install downloads carries: the OS feed's `wizardosRelease` (os/ or
    /// os-beta/latest.json), or nil.
    public static func diskRelease(_ feed: Data?) -> String? {
        guard let feed, let json = (try? JSONSerialization.jsonObject(with: feed)) as? [String: Any],
              let v = json["wizardosRelease"] as? String else { return nil }
        return stableVersion(Data(v.utf8))
    }

    /// Which release's page to show: the release on the disk this install downloads (`feed`), else `releases/stable`.
    /// Miguel's tester Mac, 16 Dec 2026: the disk was 0.3.844 (os-beta) but the page came from stable 0.3.815, whose
    /// setup page predates ChatGPT's early sign-in, so "Sign in with ChatGPT" still said "You sign in once setup
    /// finishes". The page must match the WizardOS that boots.
    public static func resolveVersion(feed: URL?, get: @escaping (URL, @escaping (Data?) -> Void) -> Void,
                                      done: @escaping (String?) -> Void) {
        let stable = { get(releases.appendingPathComponent("stable")) { done(stableVersion($0)) } }
        guard let feed else { stable(); return }
        get(feed) { data in
            if let v = diskRelease(data) { done(v) } else { stable() }
        }
    }

    /// Resolves the pin, fetches the page if it isn't cached and gives its `static` folder (or nil). `feed`: the OS feed
    /// this install downloads from (its `wizardosRelease` picks the release). `get` answers nil for anything but a 200;
    /// `untar` unpacks a .tar.gz into a folder dropping the archive's top folder.
    public static func fetch(cache: URL, feed: URL? = nil,
                             get: @escaping (URL, @escaping (Data?) -> Void) -> Void = WizardSetupPageSource.httpGet,
                             untar: @escaping (URL, URL) -> Bool = WizardSetupPageSource.untar,
                             done: @escaping (URL?) -> Void) {
        resolveVersion(feed: feed, get: get) { version in
            guard let version else { done(nil); return }
            get(manifestURL(version)) { manifest in
                guard let commit = pinnedCommit(manifest) else { done(nil); return }
                recordShown(cache, version: version, commit: commit)
                if let page = cached(cache, commit: commit) { done(page); return }
                get(archiveURL(commit)) { archive in
                    guard let archive, !archive.isEmpty else { done(nil); return }
                    done(install(archive, commit: commit, cache: cache, untar: untar))
                }
            }
        }
    }

    /// The WizardOS release whose setup page this install showed (Miguel, 8 Dec 2026: a fresh Mac ended on its disk's
    /// 0.3.707 while the page it showed was 0.3.710's). Resolved once, here; the first-setup update installs this
    /// release or the channel's newer one (Host/OSUpdates.swift firstSetupUpdateOnce via first-setup-update.json
    /// `release`; wizard-os#1746).
    static let shownFile = ".shown-release.json"
    public static func recordShown(_ cache: URL, version: String, commit: String) {
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let doc: [String: Any] = ["version": version, "commit": commit, "at": Date().timeIntervalSince1970]
        if let d = try? JSONSerialization.data(withJSONObject: doc) {
            try? d.write(to: cache.appendingPathComponent(shownFile), options: .atomic)
        }
    }
    /// The release recorded by `recordShown` within `maxAge` seconds, or nil.
    public static func shownRelease(_ cache: URL, maxAge: TimeInterval = 12 * 3600, now: Date = Date()) -> String? {
        guard let d = try? Data(contentsOf: cache.appendingPathComponent(shownFile)),
              let doc = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let v = doc["version"] as? String, let at = doc["at"] as? Double,
              now.timeIntervalSince1970 - at < maxAge, stableVersion(Data(v.utf8)) == v else { return nil }
        return v
    }

    /// Unpacks the archive next to the cache and swaps it in as `<cache>/<commit>`; older commits are removed.
    static func install(_ archive: Data, commit: String, cache: URL, untar: (URL, URL) -> Bool) -> URL? {
        let fm = FileManager.default
        let work = cache.appendingPathComponent(".fetch-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let file = work.appendingPathComponent("page.tar.gz"), tree = work.appendingPathComponent("tree", isDirectory: true)
        do {
            try fm.createDirectory(at: tree, withIntermediateDirectories: true)
            try archive.write(to: file)
        } catch { return nil }
        guard untar(file, tree), fm.fileExists(atPath: tree.appendingPathComponent("static/index.html").path) else { return nil }
        let target = cache.appendingPathComponent(commit, isDirectory: true)
        try? fm.removeItem(at: target)
        guard (try? fm.moveItem(at: tree, to: target)) != nil else { return nil }
        for old in (try? fm.contentsOfDirectory(atPath: cache.path)) ?? [] where old != commit && !old.hasPrefix(".") {
            try? fm.removeItem(at: cache.appendingPathComponent(old))
        }
        return cached(cache, commit: commit)
    }

    public static func httpGet(_ url: URL, _ done: @escaping (Data?) -> Void) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("Wizard-Mac-early-setup", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            done(ok ? data : nil)
        }.resume()
    }

    public static func untar(_ archive: URL, _ into: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-xzf", archive.path, "-C", into.path, "--strip-components", "1"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
