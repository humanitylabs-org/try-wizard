import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import WizardEarlySetup

/// try-wizard#341: Name your Wizard and Connect brain answered while WizardOS still installs, handed over when ready.
final class EarlySetupTests: XCTestCase {
    var opened: [URL] = []
    var posts: [(URL, [String: Any])] = []
    var answers: [(Int, Data?)] = []
    var page: URL!

    override func setUp() {
        page = FileManager.default.temporaryDirectory.appendingPathComponent("early-\(UUID().uuidString)/static")
        try? FileManager.default.createDirectory(at: page.appendingPathComponent("vendor"), withIntermediateDirectories: true)
        try? Data("<h1>Name your Wizard</h1>".utf8).write(to: page.appendingPathComponent("index.html"))
        try? Data("qr()".utf8).write(to: page.appendingPathComponent("vendor/qrcode.js"))
        try? Data("secret".utf8).write(to: page.deletingLastPathComponent().appendingPathComponent("server.py"))
    }

    func make() -> WizardEarlySetup {
        var n: UInt8 = 0
        return WizardEarlySetup(pageRoot: page, open: { [unowned self] in self.opened.append($0); return true },
                                sha256: { Data(repeating: 7, count: 32) + $0.prefix(0) },
                                random: { count in n &+= 1; return Data(repeating: n, count: count) },
                                post: { [unowned self] url, body, done in
                                    self.posts.append((url, (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]))
                                    let a = self.answers.isEmpty ? (0, nil) : self.answers.removeFirst()
                                    done(a.0, a.1)
                                })
    }

    func call(_ s: WizardEarlySetup, _ method: String, _ path: String, _ body: [String: Any]? = nil) -> (Int, [String: Any], Data) {
        var out: WizardEarlySetup.Reply?
        s.handle(method: method, url: URL(string: "wizard-setup://setup" + path)!,
                 body: body.map { try! JSONSerialization.data(withJSONObject: $0) }) { out = $0 }
        let r = out!
        return (r.status, (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:], r.body)
    }

    func testThePageAndItsFilesComeFromTheApp() {
        let s = make()
        XCTAssertEqual(String(decoding: call(s, "GET", "/").2, as: UTF8.self), "<h1>Name your Wizard</h1>")
        XCTAssertEqual(String(decoding: call(s, "GET", "/static/vendor/qrcode.js").2, as: UTF8.self), "qr()")
        XCTAssertEqual(call(s, "GET", "/static/../server.py").0, 404)
        XCTAssertEqual(call(s, "GET", "/api/phone").0, 404)
        let st = call(s, "GET", "/api/state").1
        XCTAssertEqual(st["preboot"] as? Bool, true)
        XCTAssertTrue(st["brain"] is NSNull)
    }

    func testNameIsKeptLikeTheSetupServerKeepsIt() {
        let s = make()
        XCTAssertEqual(call(s, "POST", "/api/name", ["name": "   "]).0, 400)
        XCTAssertFalse(s.hasAnswers)
        let r = call(s, "POST", "/api/name", ["name": "  Merlin   the\tGrey "])
        XCTAssertEqual(r.0, 200)
        XCTAssertEqual(r.1["name"] as? String, "Merlin the Grey")
        XCTAssertTrue(s.hasAnswers)
    }

    func testKeysAreCheckedAndKept() {
        let s = make()
        XCTAssertEqual(call(s, "POST", "/api/brain", ["kind": "apikey", "provider": "anthropic", "key": "short"]).0, 400)
        XCTAssertEqual(call(s, "POST", "/api/brain", ["kind": "apikey", "provider": "x", "key": String(repeating: "k", count: 30)]).0, 400)
        let r = call(s, "POST", "/api/brain", ["kind": "apikey", "provider": "openrouter", "key": "sk-or-" + String(repeating: "k", count: 30)])
        XCTAssertEqual(r.0, 200)
        XCTAssertEqual((r.1["brain"] as? [String: Any])?["kind"] as? String, "apikey")
        XCTAssertNil((r.1["brain"] as? [String: Any])?["key"], "the key never goes back to the page")
        XCTAssertEqual(call(s, "POST", "/api/brain/private", ["key": "bad key"]).0, 400)
        XCTAssertEqual(call(s, "POST", "/api/brain/private", ["key": "tk_" + String(repeating: "a", count: 40)]).0, 200)
        XCTAssertEqual(s.brain, .tinfoil(key: "tk_" + String(repeating: "a", count: 40)))
    }

    func testClaudeSignInFinishesOnTheMacAtOnce() {
        let s = make()
        let attempt = String(repeating: "a", count: 32)
        XCTAssertEqual(call(s, "POST", "/api/brain/claude/start", ["attempt": "nope"]).0, 400)
        let start = call(s, "POST", "/api/brain/claude/start", ["attempt": attempt])
        XCTAssertEqual(start.1["openedOnMac"] as? Bool, true)
        let link = URLComponents(string: start.1["url"] as! String)!
        XCTAssertEqual(link.host, "claude.com")
        let q = Dictionary(uniqueKeysWithValues: link.queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["client_id"], "9d1c250a-e61b-44d9-88ed-5944d1962f5e")
        XCTAssertEqual(q["redirect_uri"], "https://platform.claude.com/oauth/code/callback")
        XCTAssertEqual(q["scope"], "user:inference")
        XCTAssertEqual(q["code_challenge_method"], "S256")
        XCTAssertTrue((start.1["url"] as! String).contains("redirect_uri=https%3A%2F%2Fplatform.claude.com"))
        XCTAssertEqual(opened.count, 1)
        let state = q["state"]!

        // A code from another sign-in is refused before anything is sent.
        XCTAssertEqual(call(s, "POST", "/api/brain/claude", ["attempt": attempt, "code": "abc#other"]).0, 400)
        XCTAssertTrue(posts.isEmpty)

        // The live host is down (503): the old one answers.
        answers = [(503, nil), (200, try! JSONSerialization.data(withJSONObject: ["access_token": "sk-ant-oat01-xyz"]))]
        let done = call(s, "POST", "/api/brain/claude", ["attempt": attempt, "code": " abc#\(state) "])
        XCTAssertEqual(done.0, 200)
        XCTAssertEqual(posts.map { $0.0.host }, ["platform.claude.com", "console.anthropic.com"])
        XCTAssertEqual(posts[1].1["code"] as? String, "abc")
        XCTAssertEqual(posts[1].1["grant_type"] as? String, "authorization_code")
        XCTAssertEqual(posts[1].1["expires_in"] as? Int, 31_536_000)
        XCTAssertNotNil(posts[1].1["code_verifier"] as? String)
        XCTAssertEqual(s.brain, .claude(token: "sk-ant-oat01-xyz"))
        XCTAssertEqual(call(s, "POST", "/api/brain/claude", ["attempt": attempt, "code": "abc"]).0, 409, "a code works once")
    }

    func testARefusedClaudeCodeSaysSoAndNeedsANewSignIn() {
        let s = make()
        let attempt = String(repeating: "b", count: 32)
        _ = call(s, "POST", "/api/brain/claude/start", ["attempt": attempt])
        answers = [(400, try! JSONSerialization.data(withJSONObject: ["error_description": "Invalid code"]))]
        let r = call(s, "POST", "/api/brain/claude", ["attempt": attempt, "code": "https://platform.claude.com/oauth/code/callback?code=zz&state="])
        XCTAssertEqual(r.0, 409)
        XCTAssertEqual(r.1["error"] as? String, "Claude didn't accept that code (Invalid code). Sign in again and paste the new code.")
        XCTAssertNil(s.brain)
    }

    func testAnswersReachWizardOSSetupInOrder() {
        let s = make()
        XCTAssertEqual(s.applySteps(guestState: nil), [])
        _ = call(s, "POST", "/api/name", ["name": "Merlin"])
        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3])
        XCTAssertEqual(call(s, "POST", "/api/portrait", ["base64": Data("hello".utf8).base64EncodedString()]).0, 400)
        XCTAssertEqual(call(s, "POST", "/api/portrait", ["base64": png.base64EncodedString()]).0, 200)
        XCTAssertEqual(call(s, "GET", "/api/portrait").2, png)
        _ = call(s, "POST", "/api/brain", ["kind": "apikey", "provider": "anthropic", "key": "sk-ant-api03-" + String(repeating: "x", count: 20)])
        let steps = s.applySteps(guestState: ["name": "", "brain": NSNull(), "done": false])
        XCTAssertEqual(steps.map(\.path), ["/api/name", "/api/portrait", "/api/brain"])
        XCTAssertEqual(steps.map(\.isBrain), [false, false, true])
        XCTAssertEqual(steps[1].body, png)
        XCTAssertEqual(steps[1].contentType, "image/png")
        let brain = try! JSONSerialization.jsonObject(with: steps[2].body) as! [String: Any]
        XCTAssertEqual(brain["provider"] as? String, "anthropic")
        // A setup that already has a brain, or is finished, is never overwritten.
        XCTAssertEqual(s.applySteps(guestState: ["brain": ["kind": "claude"]]), [])
        XCTAssertEqual(s.applySteps(guestState: ["done": true, "brain": NSNull()]), [])
        let setup = URL(string: "http://127.0.0.1:48030/")!
        XCTAssertEqual(s.landing(setup), setup)
        XCTAssertEqual(s.landing(setup, refused: "That key doesn't look right.").absoluteString,
                       "http://127.0.0.1:48030/?brain=apikey&setup_error=That%20key%20doesn't%20look%20right.")
        s.forgetSecrets()
        XCTAssertNil(s.brain)
    }

    /// try-wizard#428: the Tailscale card's "I've done this" on the early page reaches WizardOS's setup, last.
    func testTailscaleReadyIsAnsweredHereAndHandedOverLast() {
        let s = make()
        XCTAssertEqual(call(s, "GET", "/api/state").1["tailscaleReady"] as? Bool, false)
        let r = call(s, "POST", "/api/tailscale-ready", [:])
        XCTAssertEqual(r.0, 200)
        XCTAssertEqual(r.1["tailscaleReady"] as? Bool, true)
        XCTAssertEqual(r.1["preboot"] as? Bool, true)
        XCTAssertEqual(call(s, "POST", "/api/tailscale-ready", [:]).0, 200, "tapping again is fine")
        XCTAssertEqual(call(s, "GET", "/api/state").1["tailscaleReady"] as? Bool, true)

        _ = call(s, "POST", "/api/name", ["name": "Merlin"])
        _ = call(s, "POST", "/api/brain", ["kind": "apikey", "provider": "openrouter", "key": "sk-or-" + String(repeating: "x", count: 20)])
        let supported: [String: Any] = ["brain": NSNull(), "done": false, "tailscaleReady": false]
        let steps = s.applySteps(guestState: supported)
        XCTAssertEqual(steps.map(\.path), ["/api/name", "/api/brain", "/api/tailscale-ready"], "after the brain, never before it")
        XCTAssertEqual(steps.last?.isBrain, false)
        XCTAssertEqual(steps.last?.contentType, "application/json")
        XCTAssertEqual(String(decoding: steps.last!.body, as: UTF8.self), "{}")
        // An older WizardOS setup (no `tailscaleReady` in its state, or no state) would answer 404: left out.
        XCTAssertEqual(s.applySteps(guestState: ["brain": NSNull(), "done": false]).map(\.path), ["/api/name", "/api/brain"])
        XCTAssertEqual(s.applySteps(guestState: ["brain": NSNull(), "tailscaleReady": NSNull()]).map(\.path), ["/api/name", "/api/brain"])
        XCTAssertEqual(s.applySteps(guestState: nil).map(\.path), ["/api/name", "/api/brain"])
        // A setup that already has a brain or is finished still gets nothing.
        XCTAssertEqual(s.applySteps(guestState: ["brain": ["kind": "claude"], "tailscaleReady": false]), [])
        XCTAssertEqual(s.applySteps(guestState: ["done": true, "brain": NSNull(), "tailscaleReady": false]), [])
    }

    func testTailscaleNotTappedIsNotHandedOver() {
        let s = make()
        _ = call(s, "POST", "/api/name", ["name": "Ada"])
        _ = call(s, "POST", "/api/brain/private", ["key": String(repeating: "t", count: 30)])
        XCTAssertEqual(s.applySteps(guestState: ["brain": NSNull(), "done": false, "tailscaleReady": false]).map(\.path),
                       ["/api/name", "/api/brain/private"])
        // Also with only a deferred ChatGPT (no brain step), the answer would still come last.
        XCTAssertEqual(call(s, "POST", "/api/tailscale-ready", [:]).0, 200)
        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/later").0, 200)
        XCTAssertEqual(s.applySteps(guestState: ["brain": NSNull(), "tailscaleReady": false]).map(\.path),
                       ["/api/name", "/api/tailscale-ready"])
    }

    func testClaudeAndTinfoilAndChatGPTHandOver() {
        let s = make()
        _ = call(s, "POST", "/api/name", ["name": "Ada"])
        let attempt = String(repeating: "c", count: 32)
        _ = call(s, "POST", "/api/brain/claude/start", ["attempt": attempt])
        answers = [(200, try! JSONSerialization.data(withJSONObject: ["access_token": "sk-ant-oat01-tok"]))]
        _ = call(s, "POST", "/api/brain/claude", ["attempt": attempt, "code": "abc"])
        var steps = s.applySteps(guestState: [:])
        XCTAssertEqual(steps.last?.path, "/api/brain/claude/token")
        XCTAssertEqual((try! JSONSerialization.jsonObject(with: steps.last!.body) as! [String: Any])["token"] as? String, "sk-ant-oat01-tok")

        _ = call(s, "POST", "/api/brain/private", ["key": String(repeating: "t", count: 30)])
        steps = s.applySteps(guestState: [:])
        XCTAssertEqual(steps.last?.path, "/api/brain/private")
        XCTAssertGreaterThanOrEqual(steps.last!.timeout, 300, "setup waits for the private agent")

        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/later").0, 200)
        steps = s.applySteps(guestState: [:])
        XCTAssertEqual(steps.map(\.path), ["/api/name"], "an older page's deferred ChatGPT signs in inside WizardOS")
        XCTAssertEqual(s.landing(URL(string: "http://127.0.0.1:48030/")!).query, "brain=chatgpt")
    }

    func testChoosingABrainTellsTheMacOnce() {
        let s = make()
        var told = 0
        s.onAnswered = { told += 1 }
        _ = call(s, "POST", "/api/name", ["name": "Merlin"])
        XCTAssertEqual(told, 0, "a name alone is not a finished answer")
        let r = call(s, "POST", "/api/brain", ["kind": "apikey", "provider": "anthropic", "key": "short"])
        XCTAssertEqual(r.0, 400); XCTAssertEqual(told, 0, "a refused key is not an answer")
        _ = call(s, "POST", "/api/brain", ["kind": "apikey", "provider": "anthropic", "key": String(repeating: "k", count: 40)])
        XCTAssertEqual(told, 1)
        _ = call(s, "POST", "/api/brain/chatgpt/later", [:])
        XCTAssertEqual(told, 2)
    }

    // MARK: ChatGPT: Hermes's device login, run on the Mac during the install (James, 15 Dec 2026)

    var openai: [(URL, Data, String)] = []
    var openaiAnswers: [(Int, Data?)] = []
    var later: [(TimeInterval, () -> Void)] = []
    var clock = Date(timeIntervalSince1970: 1_000_000)

    func makeCodex() -> WizardEarlySetup {
        WizardEarlySetup(pageRoot: page, open: { [unowned self] in self.opened.append($0); return true },
                         sha256: { _ in Data(repeating: 7, count: 32) },
                         post: { _, _, done in done(0, nil) },
                         openaiPost: { [unowned self] url, body, type, done in
                             self.openai.append((url, body, type))
                             let a = self.openaiAnswers.isEmpty ? (0, nil) : self.openaiAnswers.removeFirst()
                             done(a.0, a.1)
                         },
                         after: { [unowned self] s, b in self.later.append((s, b)) },
                         now: { [unowned self] in self.clock })
    }
    func tick() -> TimeInterval? {
        guard !later.isEmpty else { return nil }
        let (s, b) = later.removeFirst(); clock += s; b(); return s
    }
    static func j(_ v: Any) -> Data { try! JSONSerialization.data(withJSONObject: v) }
    func poll(_ s: WizardEarlySetup, _ attempt: String) -> [String: Any] { call(s, "GET", "/api/brain/chatgpt?attempt=\(attempt)").1 }

    func testChatGPTSignsInOnTheMacWithHermessDeviceLogin() {
        let s = makeCodex()
        var told = 0
        s.onAnswered = { told += 1 }
        _ = call(s, "POST", "/api/name", ["name": "Ada"])
        XCTAssertEqual(call(s, "GET", "/api/state").1["chatgptEarly"] as? Bool, true, "the page signs in here, not later")
        let attempt = String(repeating: "d", count: 32)
        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/start", ["attempt": "x"]).0, 400)
        openaiAnswers = [(429, nil),
                         (200, Self.j(["device_auth_id": "dev_123", "user_code": "ABCD-1234", "interval": "5"])),
                         (403, nil), (0, nil),
                         (200, Self.j(["authorization_code": "code_1", "code_verifier": "ver/+1", "code_challenge": "x"])),
                         (200, Self.j(["access_token": "eyJaccess", "refresh_token": "rt_refresh", "id_token": "eyJid"]))]
        let start = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": attempt, "open": false])
        XCTAssertEqual(start.0, 200); XCTAssertEqual(start.1["status"] as? String, "starting")
        // 1. A user code from Hermes's client, retried after a 429 (2 s, like Hermes).
        XCTAssertEqual(openai.count, 1)
        XCTAssertEqual(openai[0].0.absoluteString, "https://auth.openai.com/api/accounts/deviceauth/usercode")
        XCTAssertEqual(openai[0].2, "application/json")
        XCTAssertEqual(try! JSONSerialization.jsonObject(with: openai[0].1) as! [String: String], ["client_id": "app_EMoamEEZ73f0CkXaXp7hrann"])
        XCTAssertEqual(poll(s, attempt)["status"] as? String, "starting")
        XCTAssertEqual(tick(), 2)
        var view = poll(s, attempt)
        XCTAssertEqual(view["status"] as? String, "waiting")
        XCTAssertEqual(view["userCode"] as? String, "ABCD-1234")
        XCTAssertEqual(view["url"] as? String, "https://auth.openai.com/codex/device")
        XCTAssertTrue(opened.isEmpty, "open: false — the page opens the app's sign-in window with the code")
        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/start", ["attempt": String(repeating: "e", count: 32)]).0, 409)
        // 3. Polled every interval: 403 = not yet, a dropped connection is retried.
        XCTAssertEqual(tick(), 5); XCTAssertEqual(tick(), 5)
        XCTAssertEqual(openai[2].0.absoluteString, "https://auth.openai.com/api/accounts/deviceauth/token")
        XCTAssertEqual(try! JSONSerialization.jsonObject(with: openai[2].1) as! [String: String], ["device_auth_id": "dev_123", "user_code": "ABCD-1234"])
        XCTAssertNil(s.brain)
        // 4. Signed in: the code and verifier are swapped for tokens at OpenAI's token endpoint (a form, like Hermes).
        XCTAssertEqual(tick(), 5)
        XCTAssertEqual(openai.count, 6)
        XCTAssertEqual(openai[5].0.absoluteString, "https://auth.openai.com/oauth/token")
        XCTAssertEqual(openai[5].2, "application/x-www-form-urlencoded")
        XCTAssertEqual(String(decoding: openai[5].1, as: UTF8.self),
                       "grant_type=authorization_code&code=code_1&redirect_uri=https%3A%2F%2Fauth.openai.com%2Fdeviceauth%2Fcallback"
                       + "&client_id=app_EMoamEEZ73f0CkXaXp7hrann&code_verifier=ver%2F%2B1")
        XCTAssertEqual(s.brain, .chatgptSignedIn(access: "eyJaccess", refresh: "rt_refresh"))
        XCTAssertFalse(s.answered, "the Mac waits until the page has seen the sign-in")
        XCTAssertEqual(told, 0)
        view = poll(s, attempt)
        XCTAssertEqual(view["status"] as? String, "signed-in")
        XCTAssertEqual((view["brain"] as? [String: Any])?["kind"] as? String, "chatgpt")
        XCTAssertFalse(String(decoding: call(s, "GET", "/api/brain/chatgpt?attempt=\(attempt)").2, as: UTF8.self).contains("eyJ"),
                       "no token goes back to the page")
        while tick() != nil {}
        XCTAssertTrue(s.answered); XCTAssertEqual(told, 1, "told once")
        // The hand-over: the tokens go to WizardOS's setup, which saves them through hermes_brain.py `codextoken`.
        let steps = s.applySteps(guestState: [:])
        XCTAssertEqual(steps.map(\.path), ["/api/name", "/api/brain/chatgpt/token"])
        XCTAssertTrue(steps[1].isBrain)
        XCTAssertEqual(try! JSONSerialization.jsonObject(with: steps[1].body) as! [String: String],
                       ["access_token": "eyJaccess", "refresh_token": "rt_refresh"])
        let setup = URL(string: "http://127.0.0.1:48030/")!
        XCTAssertEqual(s.landing(setup), setup, "signed in already: setup goes straight on to waking the Wizard")
        XCTAssertEqual(s.landing(setup, refused: "no").query, "brain=chatgpt&setup_error=no")
        s.forgetSecrets()
        XCTAssertNil(s.brain)
    }

    func testAChatGPTSignInThatFailsOrIsCancelledSaysSo() {
        let s = makeCodex()
        let attempt = String(repeating: "f", count: 32)
        XCTAssertEqual(call(s, "GET", "/api/brain/chatgpt?attempt=\(attempt)").0, 409)
        openaiAnswers = [(0, nil)]
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": attempt])
        var view = poll(s, attempt)
        XCTAssertEqual(view["status"] as? String, "error")
        XCTAssertTrue((view["error"] as? String ?? "").contains("couldn't be reached"))
        // A new attempt after an error starts fresh; open: true opens the device page in the browser.
        let again = String(repeating: "0", count: 32)
        openaiAnswers = [(200, Self.j(["device_auth_id": "d", "user_code": "WXYZ-0000", "interval": 1])), (500, nil)]
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": again])
        XCTAssertEqual(opened.map(\.absoluteString), ["https://auth.openai.com/codex/device"])
        XCTAssertEqual(later.first?.0, 3, "Hermes polls at least every 3 s")
        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/open", ["attempt": again]).0, 200)
        _ = tick()
        view = poll(s, again)
        XCTAssertEqual(view["status"] as? String, "error")
        XCTAssertNil(s.brain)
        // Cancel: the attempt is gone and a late answer changes nothing.
        let third = String(repeating: "1", count: 32)
        openaiAnswers = [(200, Self.j(["device_auth_id": "d", "user_code": "Q", "interval": "5"]))]
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": third])
        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/cancel", ["attempt": third]).0, 200)
        XCTAssertEqual(call(s, "GET", "/api/brain/chatgpt?attempt=\(third)").0, 409)
        openaiAnswers = [(200, Self.j(["authorization_code": "c", "code_verifier": "v"]))]
        while tick() != nil {}
        XCTAssertNil(s.brain)
        // Choosing another brain drops a running sign-in.
        let fourth = String(repeating: "2", count: 32)
        openaiAnswers = [(200, Self.j(["device_auth_id": "d", "user_code": "Q", "interval": "5"]))]
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": fourth])
        _ = call(s, "POST", "/api/brain/private", ["key": String(repeating: "t", count: 30)])
        XCTAssertEqual(call(s, "GET", "/api/brain/chatgpt?attempt=\(fourth)").0, 409)
    }

    // MARK: ChatGPT in the browser (Miguel, 17 Dec 2026): OpenAI's login page, approve, done; the callback lands on the Mac

    var listening: [UInt16] = []
    var stops = 0
    var deliver: ((String) -> Void)?
    var portTaken = false
    func makeBrowser() -> WizardEarlySetup {
        var n: UInt8 = 0
        return WizardEarlySetup(pageRoot: page, open: { [unowned self] in self.opened.append($0); return true },
                                sha256: { Data(repeating: 7, count: 32) + $0.prefix(0) },
                                random: { count in n &+= 1; return Data(repeating: n, count: count) },
                                post: { _, _, done in done(0, nil) },
                                openaiPost: { [unowned self] url, body, type, done in
                                    self.openai.append((url, body, type))
                                    let a = self.openaiAnswers.isEmpty ? (0, nil) : self.openaiAnswers.removeFirst()
                                    done(a.0, a.1)
                                },
                                after: { [unowned self] s, b in self.later.append((s, b)) },
                                now: { [unowned self] in self.clock },
                                callback: { [unowned self] port, got in
                                    if self.portTaken { return nil }
                                    self.listening.append(port); self.deliver = got
                                    return { [unowned self] in self.stops += 1 }
                                })
    }

    func testChatGPTSignsInInTheBrowserWithACallbackOnTheMac() {
        let s = makeBrowser()
        var told = 0
        s.onAnswered = { told += 1 }
        _ = call(s, "POST", "/api/name", ["name": "Ada"])
        XCTAssertEqual(call(s, "GET", "/api/state").1["chatgptBrowser"] as? Bool, true, "the page may ask for the browser sign-in")
        let attempt = String(repeating: "a", count: 32)
        let start = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": attempt, "flow": "browser"])
        XCTAssertEqual(start.1["status"] as? String, "waiting"); XCTAssertEqual(start.1["flow"] as? String, "browser")
        XCTAssertEqual(listening, [1455], "OpenAI only redirects this client to localhost:1455")
        XCTAssertTrue(openai.isEmpty, "no device code")
        // OpenAI's authorize page opened in the browser, exactly the link Hermes builds (S256 of the verifier, state).
        XCTAssertEqual(opened.count, 1)
        let link = opened[0]
        let verifier = WizardEarlySetup.base64url(Data(repeating: 1, count: 32)), state = WizardEarlySetup.base64url(Data(repeating: 2, count: 32))
        XCTAssertEqual(link.absoluteString, "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann"
                       + "&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&scope=openid%20profile%20email%20offline_access"
                       + "&code_challenge=\(WizardEarlySetup.base64url(Data(repeating: 7, count: 32)))&code_challenge_method=S256"
                       + "&id_token_add_organizations=true&state=\(state)")
        var view = poll(s, attempt)
        XCTAssertEqual(view["status"] as? String, "waiting"); XCTAssertEqual(view["flow"] as? String, "browser")
        XCTAssertEqual(view["url"] as? String, link.absoluteString); XCTAssertNil(view["userCode"])
        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/open", ["attempt": attempt]).0, 200)
        XCTAssertEqual(opened.last, link, "Open again reopens OpenAI's page")
        // A callback for another sign-in (wrong state) is ignored; this one's code is swapped like Hermes swaps it.
        deliver?("/auth/callback?code=nope&state=other")
        XCTAssertTrue(openai.isEmpty)
        openaiAnswers = [(200, Self.j(["access_token": "eyJaccess", "refresh_token": "rt_refresh", "id_token": "eyJid"]))]
        deliver?("/auth/callback?code=ac_123-x&scope=openid&state=\(state)")
        XCTAssertEqual(openai.count, 1)
        XCTAssertEqual(openai[0].0.absoluteString, "https://auth.openai.com/oauth/token")
        XCTAssertEqual(openai[0].2, "application/x-www-form-urlencoded")
        XCTAssertEqual(String(decoding: openai[0].1, as: UTF8.self),
                       "grant_type=authorization_code&code=ac_123-x&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback"
                       + "&client_id=app_EMoamEEZ73f0CkXaXp7hrann&code_verifier=\(verifier)")
        XCTAssertEqual(stops, 1, "the listener closes once the code is in")
        XCTAssertEqual(s.brain, .chatgptSignedIn(access: "eyJaccess", refresh: "rt_refresh"))
        view = poll(s, attempt)
        XCTAssertEqual(view["status"] as? String, "signed-in")
        XCTAssertFalse(String(decoding: call(s, "GET", "/api/brain/chatgpt?attempt=\(attempt)").2, as: UTF8.self).contains("eyJ"))
        while tick() != nil {}
        XCTAssertEqual(told, 1)
        // The same hand-over as the device login: WizardOS's setup saves the tokens through hermes_brain.py codextoken.
        XCTAssertEqual(s.applySteps(guestState: [:]).map(\.path), ["/api/name", "/api/brain/chatgpt/token"])
    }

    func testABrowserSignInThatIsDeniedCancelledOrBlockedSaysSoOrFallsBack() {
        let s = makeBrowser()
        let attempt = String(repeating: "b", count: 32)
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": attempt, "flow": "browser", "open": false])
        XCTAssertTrue(opened.isEmpty, "open: false leaves opening to the page")
        let state = WizardEarlySetup.base64url(Data(repeating: 2, count: 32))
        deliver?("/auth/callback?error=access_denied&state=\(state)")
        XCTAssertEqual(poll(s, attempt)["status"] as? String, "error")
        XCTAssertTrue((poll(s, attempt)["error"] as? String ?? "").contains("cancelled"))
        XCTAssertEqual(stops, 1)
        // Cancel closes the listener.
        let again = String(repeating: "c", count: 32)
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": again, "flow": "browser"])
        XCTAssertEqual(call(s, "POST", "/api/brain/chatgpt/cancel", ["attempt": again]).0, 200)
        XCTAssertEqual(stops, 2)
        // Timed out after 15 minutes like the device login.
        let third = String(repeating: "e", count: 32)
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": third, "flow": "browser"])
        while tick() != nil {}
        XCTAssertEqual(poll(s, third)["status"] as? String, "error")
        XCTAssertEqual(stops, 3)
        // Port 1455 taken (a Codex CLI sign-in running): the device login, as Hermes falls back.
        portTaken = true
        let fourth = String(repeating: "f", count: 32)
        openaiAnswers = [(200, Self.j(["device_auth_id": "d", "user_code": "WXYZ-0000", "interval": "5"]))]
        let start = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": fourth, "flow": "browser", "open": false])
        XCTAssertEqual(start.1["status"] as? String, "starting")
        XCTAssertEqual(openai.last?.0.absoluteString, "https://auth.openai.com/api/accounts/deviceauth/usercode")
        XCTAssertEqual(poll(s, fourth)["userCode"] as? String, "WXYZ-0000")
    }

    func testTheCallbackListenerAnswersOnLoopback() throws {
        // The real listener, on a free port: the callback target reaches `got` and the browser gets a page.
        var got: [String] = []
        let port: UInt16 = 41455
        guard let stop = WizardEarlySetup.loopbackCallback(port: port, got: { got.append($0) }) else { throw XCTSkip("port busy") }
        defer { stop() }
        XCTAssertNil(WizardEarlySetup.loopbackCallback(port: port, got: { _ in }), "a second listener on the same port is refused")
        let done = expectation(description: "callback page")
        var status = 0, body = ""
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(port)/auth/callback?code=abc&state=xyz")!) { d, r, _ in
            status = (r as? HTTPURLResponse)?.statusCode ?? 0; body = String(decoding: d ?? Data(), as: UTF8.self); done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(status, 200); XCTAssertTrue(body.contains("Signed in to ChatGPT"))
        let deadline = Date().addingTimeInterval(3)
        while got.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(got, ["/auth/callback?code=abc&state=xyz"])
    }

    func testAChatGPTSignInTimesOutAfterFifteenMinutes() {
        let s = makeCodex()
        let attempt = String(repeating: "3", count: 32)
        openaiAnswers = [(200, Self.j(["device_auth_id": "d", "user_code": "Q", "interval": "5"]))]
        _ = call(s, "POST", "/api/brain/chatgpt/start", ["attempt": attempt])
        clock += 15 * 60 + 1
        openaiAnswers = []
        _ = tick()
        XCTAssertEqual(poll(s, attempt)["status"] as? String, "error")
        XCTAssertEqual(openai.count, 1, "no poll after the deadline")
    }

    // MARK: WizardOS's setup page, fetched at the release's pin (never built into the app)

    static let pin = "452556d785d36b39f3b91de2f4256af76ede4c5c"
    static func manifest(repo: String = "humanitylabs-org/wizard-setup", commit: String = pin) -> Data {
        try! JSONSerialization.data(withJSONObject: ["version": "0.3.705", "components": ["wizard-setup": ["repo": repo, "commit": commit]]])
    }

    func testTheReleasePinIsReadStrictly() {
        XCTAssertEqual(WizardSetupPageSource.stableVersion(Data("0.3.705\n".utf8)), "0.3.705")
        XCTAssertNil(WizardSetupPageSource.stableVersion(Data("../x".utf8)))
        XCTAssertNil(WizardSetupPageSource.stableVersion(Data("<html>".utf8)))
        XCTAssertNil(WizardSetupPageSource.stableVersion(nil))
        XCTAssertEqual(WizardSetupPageSource.pinnedCommit(Self.manifest()), Self.pin)
        XCTAssertNil(WizardSetupPageSource.pinnedCommit(Self.manifest(repo: "someone/else")))
        XCTAssertNil(WizardSetupPageSource.pinnedCommit(Self.manifest(commit: "main")))
        XCTAssertNil(WizardSetupPageSource.pinnedCommit(Data("{}".utf8)))
        XCTAssertEqual(WizardSetupPageSource.manifestURL("0.3.705").absoluteString,
                       "https://raw.githubusercontent.com/humanitylabs-org/wizard-os/main/releases/0.3.705.json")
        XCTAssertEqual(WizardSetupPageSource.archiveURL(Self.pin).absoluteString,
                       "https://codeload.github.com/humanitylabs-org/wizard-setup/tar.gz/\(Self.pin)")
    }

    func cacheDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("setup-page-\(UUID().uuidString)", isDirectory: true)
    }

    func testThePinnedPageIsFetchedOnceAndOlderCopiesGo() {
        let cache = cacheDir()
        try? FileManager.default.createDirectory(at: cache.appendingPathComponent("0000000000000000000000000000000000000000/static"), withIntermediateDirectories: true)
        var asked: [String] = []
        let get: (URL, @escaping (Data?) -> Void) -> Void = { url, done in
            asked.append(url.absoluteString)
            if url.lastPathComponent == "stable" { done(Data("0.3.705".utf8)) }
            else if url.pathExtension == "json" { done(Self.manifest()) }
            else { done(Data("archive".utf8)) }
        }
        let untar: (URL, URL) -> Bool = { archive, into in
            XCTAssertEqual(try? Data(contentsOf: archive), Data("archive".utf8))
            try? FileManager.default.createDirectory(at: into.appendingPathComponent("static"), withIntermediateDirectories: true)
            return (try? Data("<h1>Name your Wizard</h1>".utf8).write(to: into.appendingPathComponent("static/index.html"))) != nil
        }
        var got: URL?
        WizardSetupPageSource.fetch(cache: cache, get: get, untar: untar) { got = $0 }
        XCTAssertEqual(got?.path, cache.appendingPathComponent("\(Self.pin)/static").path)
        XCTAssertEqual(asked.count, 3)
        XCTAssertTrue(asked.last!.hasPrefix("https://codeload.github.com/humanitylabs-org/wizard-setup/tar.gz/"))
        // Only the pinned copy is left; the shown-release note (.shown-release.json, #380) is not a page copy.
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cache.path))?.filter { !$0.hasPrefix(".") }, [Self.pin])
        // A retried install uses the copy it has: no archive is fetched again.
        asked = []; got = nil
        WizardSetupPageSource.fetch(cache: cache, get: get, untar: { _, _ in XCTFail("fetched again"); return false }) { got = $0 }
        XCTAssertNotNil(got)
        XCTAssertEqual(asked.count, 2)
        // The page it gives is what the early window serves.
        page = got
        XCTAssertEqual(String(decoding: call(make(), "GET", "/").2, as: UTF8.self), "<h1>Name your Wizard</h1>")
    }

    /// Miguel's tester Mac, 16 Dec 2026: disk 0.3.844 from os-beta, stable 0.3.815. The page must be 0.3.844's (it has
    /// ChatGPT's early sign-in), not stable's, and the shown release must be the disk's so first setup doesn't go back.
    func testThePageFollowsTheDisksReleaseNotStable() {
        let cache = cacheDir()
        let feed = URL(string: "https://downloads.aiwizards.com/os-beta/latest.json")!
        let diskPin = "5d742112bbf4582a33d3f43a6f9f15d522b2371c", stablePin = "b4917d508dca228eddd300db7f65fdbda6461467"
        var asked: [String] = []
        let get: (URL, @escaping (Data?) -> Void) -> Void = { url, done in
            asked.append(url.absoluteString)
            if url == feed { done(try! JSONSerialization.data(withJSONObject: ["version": "0.6.36", "wizardosRelease": "0.3.844"])) }
            else if url.lastPathComponent == "stable" { done(Data("0.3.815".utf8)) }
            else if url.lastPathComponent == "0.3.844.json" { done(Self.manifest(commit: diskPin)) }
            else if url.lastPathComponent == "0.3.815.json" { done(Self.manifest(commit: stablePin)) }
            else { done(Data("archive".utf8)) }
        }
        let untar: (URL, URL) -> Bool = { _, into in
            try? FileManager.default.createDirectory(at: into.appendingPathComponent("static"), withIntermediateDirectories: true)
            return (try? Data("page".utf8).write(to: into.appendingPathComponent("static/index.html"))) != nil
        }
        var got: URL?
        WizardSetupPageSource.fetch(cache: cache, feed: feed, get: get, untar: untar) { got = $0 }
        XCTAssertEqual(got?.path, cache.appendingPathComponent("\(diskPin)/static").path, "the disk's release pins the page")
        XCTAssertFalse(asked.contains { $0.hasSuffix("/stable") || $0.hasSuffix("0.3.815.json") }, "stable is never read")
        XCTAssertEqual(WizardSetupPageSource.shownRelease(cache), "0.3.844")
        // A feed without wizardosRelease (or unreachable) falls back to stable, as before.
        asked = []; got = nil
        let old: (URL, @escaping (Data?) -> Void) -> Void = { url, done in
            if url == feed { done(Data("{\"version\":\"0.6.1\"}".utf8)) } else { get(url, done) }
        }
        WizardSetupPageSource.fetch(cache: cacheDir(), feed: feed, get: old, untar: untar) { got = $0 }
        XCTAssertTrue(got?.path.contains(stablePin) == true)
        XCTAssertNil(WizardSetupPageSource.diskRelease(Data("{\"wizardosRelease\":\"../x\"}".utf8)))
    }

    func testOfflineOrABadArchiveKeepsTheBar() {
        var got: URL? = URL(fileURLWithPath: "/")
        WizardSetupPageSource.fetch(cache: cacheDir(), get: { _, done in done(nil) }, untar: { _, _ in true }) { got = $0 }
        XCTAssertNil(got)
        got = URL(fileURLWithPath: "/")
        let get: (URL, @escaping (Data?) -> Void) -> Void = { url, done in
            done(url.lastPathComponent == "stable" ? Data("0.3.705".utf8) : url.pathExtension == "json" ? Self.manifest() : Data("x".utf8))
        }
        WizardSetupPageSource.fetch(cache: cacheDir(), get: get, untar: { _, _ in true }) { got = $0 }
        XCTAssertNil(got, "an archive without static/index.html is no page")
    }

    func testTheRealTarDropsTheArchivesTopFolder() throws {
        let fm = FileManager.default
        let work = cacheDir()
        let top = work.appendingPathComponent("src/wizard-setup-\(Self.pin)/static")
        try fm.createDirectory(at: top, withIntermediateDirectories: true)
        try Data("page".utf8).write(to: top.appendingPathComponent("index.html"))
        let tgz = work.appendingPathComponent("a.tar.gz")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-czf", tgz.path, "-C", work.appendingPathComponent("src").path, "wizard-setup-\(Self.pin)"]
        try p.run(); p.waitUntilExit()
        let into = work.appendingPathComponent("out")
        try fm.createDirectory(at: into, withIntermediateDirectories: true)
        XCTAssertTrue(WizardSetupPageSource.untar(tgz, into))
        XCTAssertEqual(try Data(contentsOf: into.appendingPathComponent("static/index.html")), Data("page".utf8))
    }
}
