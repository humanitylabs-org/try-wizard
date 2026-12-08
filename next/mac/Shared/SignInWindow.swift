import Foundation

/// The rules of the brain sign-in round trip (App/WizardSignIn.swift is the window): which provider pages the setup
/// page may open in the app's sign-in window, when a page has to go to the default browser instead, and what counts as
/// the provider's code — on the callback address in the window, or on the clipboard while the browser has the sign-in.
/// Codes are only matched here, never stored or logged.
public enum WizardSignInRules {
    public enum Provider: String { case claude, chatgpt }

    /// The pages each provider's sign-in starts on (the setup server's and EarlySetup's links).
    static let startHosts: [Provider: Set<String>] = [
        .claude: ["claude.com", "claude.ai", "platform.claude.com", "console.anthropic.com"],
        .chatgpt: ["auth.openai.com"],
    ]

    /// A sign-in the setup page may open: a known provider and an https page of its own.
    public static func start(provider: String, url: String) -> (Provider, URL)? {
        guard let p = Provider(rawValue: provider), let u = URL(string: url), u.scheme == "https",
              let host = u.host?.lowercased(), startHosts[p]?.contains(host) == true else { return nil }
        return (p, u)
    }

    /// The `state` of a Claude authorize link, so only this attempt's code is taken.
    public static func state(of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
    }

    /// Google (and Google-backed "Continue with Google") refuses sign-in inside an embedded web view
    /// (disallowed_useragent), so those pages go to the default browser.
    public static func needsBrowser(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "accounts.google.com" || host.hasSuffix(".accounts.google.com") || host == "accounts.youtube.com"
    }

    /// Claude's code from its callback address (`…/oauth/code/callback?code=…&state=…`), as the `code#state` the setup
    /// page's paste box takes. With `state` given, another attempt's callback is ignored.
    public static func claudeCode(from url: URL, state: String?) -> String? {
        guard url.scheme == "https", let host = url.host?.lowercased(),
              ["platform.claude.com", "console.anthropic.com", "claude.ai", "claude.com"].contains(host),
              url.path.hasSuffix("/oauth/code/callback"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let code = items.first(where: { $0.name == "code" })?.value, isToken(code, min: 8),
              let got = items.first(where: { $0.name == "state" })?.value, isToken(got, min: 8) else { return nil }
        if let state, got != state { return nil }
        return "\(code)#\(got)"
    }

    /// Claude's code on the clipboard: the `code#state` its page copies (or the whole callback address). Only this
    /// attempt's state counts when it is known, so unrelated clipboard text is never taken.
    public static func claudeClipboard(_ text: String, state: String?) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 4096, !t.contains(where: { $0.isWhitespace }) else { return nil }
        if t.hasPrefix("https://"), let u = URL(string: t) { return claudeCode(from: u, state: state) }
        let parts = t.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2, isToken(String(parts[0]), min: 8), isToken(String(parts[1]), min: 8) else { return nil }
        if let state, String(parts[1]) != state { return nil }
        return t
    }

    /// ChatGPT's device page: where the one-time code is typed.
    public static func isDevicePage(_ url: URL) -> Bool {
        url.host?.lowercased() == "auth.openai.com" && url.path.contains("/device")
    }

    static func isToken(_ s: String, min: Int) -> Bool {
        s.count >= min && s.count <= 2048 && s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || "-_.~%".unicodeScalars.contains($0)
        }
    }
}
