import XCTest
@testable import WizardSignInWindow

/// The brain sign-in round trip: the setup page's sign-in opens in the app's window, the code is taken from the
/// callback (or the clipboard when the browser has it) and only for this attempt.
final class SignInWindowTests: XCTestCase {
    typealias R = WizardSignInRules

    func testOnlyProviderPagesOpen() {
        XCTAssertEqual(R.start(provider: "claude", url: "https://claude.com/cai/oauth/authorize?state=abc")?.0, .claude)
        XCTAssertEqual(R.start(provider: "chatgpt", url: "https://auth.openai.com/codex/device")?.0, .chatgpt)
        XCTAssertNil(R.start(provider: "claude", url: "http://claude.com/cai/oauth/authorize"))
        XCTAssertNil(R.start(provider: "claude", url: "https://evil.example/claude.com"))
        XCTAssertNil(R.start(provider: "chatgpt", url: "https://claude.com/"))
        XCTAssertNil(R.start(provider: "gemini", url: "https://auth.openai.com/codex/device"))
    }

    func testGoogleGoesToTheBrowser() {
        XCTAssertTrue(R.needsBrowser(URL(string: "https://accounts.google.com/o/oauth2/v2/auth?x=1")!))
        XCTAssertFalse(R.needsBrowser(URL(string: "https://claude.ai/login")!))
        XCTAssertFalse(R.needsBrowser(URL(string: "https://auth.openai.com/log-in")!))
    }

    func testClaudeCallbackGivesThisAttemptsCode() {
        let state = "StAtE_0123456789abcdef"
        let cb = URL(string: "https://platform.claude.com/oauth/code/callback?code=AbC-123_xyz789&state=\(state)")!
        XCTAssertEqual(R.claudeCode(from: cb, state: state), "AbC-123_xyz789#\(state)")
        XCTAssertNil(R.claudeCode(from: cb, state: "another_state_value"))
        XCTAssertNil(R.claudeCode(from: URL(string: "https://platform.claude.com/oauth/code/callback?state=\(state)")!, state: state))
        XCTAssertNil(R.claudeCode(from: URL(string: "https://evil.example/oauth/code/callback?code=AbC-123_xyz789&state=\(state)")!, state: nil))
        XCTAssertEqual(R.state(of: URL(string: "https://claude.com/cai/oauth/authorize?code=true&state=\(state)")!), state)
    }

    func testClaudeClipboard() {
        let state = "StAtE_0123456789abcdef"
        XCTAssertEqual(R.claudeClipboard("  AbC-123_xyz789#\(state)\n", state: state), "AbC-123_xyz789#\(state)")
        XCTAssertNil(R.claudeClipboard("AbC-123_xyz789#other_state_12345", state: state))
        XCTAssertNil(R.claudeClipboard("hello world", state: nil))
        XCTAssertNil(R.claudeClipboard("#channel", state: nil))
        XCTAssertNil(R.claudeClipboard("some text with a # in it", state: nil))
        XCTAssertEqual(R.claudeClipboard("https://platform.claude.com/oauth/code/callback?code=AbC-123_xyz789&state=\(state)", state: state),
                       "AbC-123_xyz789#\(state)")
    }

    func testDevicePage() {
        XCTAssertTrue(R.isDevicePage(URL(string: "https://auth.openai.com/codex/device")!))
        XCTAssertFalse(R.isDevicePage(URL(string: "https://auth.openai.com/log-in")!))
    }
}
