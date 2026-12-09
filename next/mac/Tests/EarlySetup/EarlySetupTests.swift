import XCTest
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
        XCTAssertEqual(steps.map(\.path), ["/api/name"], "ChatGPT signs in inside WizardOS")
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
