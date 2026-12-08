#!/usr/bin/env python3
"""Connect brain's sign-in round trip (Mac app window, code filled in) and the Wizard filling the screen after setup.
Source checks of the wiring; the code-matching rules are tested in Tests/SignInWindow on macOS CI."""
from pathlib import Path
import unittest

MAC = Path(__file__).resolve().parents[1]
MAIN = (MAC / "App/main.swift").read_text()
SIGNIN = (MAC / "App/WizardSignIn.swift").read_text()
BUILD = (MAC / "build.sh").read_text()
PACKAGE = (MAC / "Package.swift").read_text()


class SignInWindow(unittest.TestCase):
    def test_built_and_tested(self):
        line = next(l for l in BUILD.splitlines() if "App/main.swift" in l and '-o "$APP/Contents/MacOS/Wizard"' in l)
        self.assertIn("Shared/SignInWindow.swift", line)
        self.assertIn("App/WizardSignIn.swift", line)
        self.assertIn('sources: ["SignInWindow.swift"]', PACKAGE)
        self.assertIn('path: "Tests/SignInWindow"', PACKAGE)

    def test_reached_through_the_native_bridge_only(self):
        self.assertIn('NativeBridge.shared.register("signin.")', MAIN)
        # Only trusted documents (WizardOS's setup page among them) reach it; the app's own copy of the page is gone.
        self.assertIn('let admitted = owner?.web === web && owner?.allowsNative(message.frameInfo) == true', MAIN)
        self.assertNotIn('allowsSetupSignIn', MAIN)
        self.assertNotIn("WKScriptMessageHandler", SIGNIN)

    def test_window_is_private_and_google_goes_to_the_browser(self):
        self.assertIn("cfg.websiteDataStore = .nonPersistent()", SIGNIN)
        self.assertIn("WizardSignInRules.needsBrowser(url)", SIGNIN)
        self.assertIn("WizardSignInRules.claudeClipboard(text, state: state)", SIGNIN)
        self.assertNotIn("NSLog", SIGNIN, "codes are never logged")
        self.assertNotIn("print(", SIGNIN)

    def test_fills_the_screen_once_after_setup(self):
        self.assertIn("if committedSetup, !onSetup, isTrustedDocument, let window { WizardWindowFill.afterSetup(window) }", MAIN)
        self.assertIn("window.setFrame(screen.visibleFrame, display: true, animate: true)", MAIN)
        self.assertIn('window.setFrameAutosaveName("WizardMainWindow")', MAIN)


if __name__ == "__main__":
    unittest.main()
