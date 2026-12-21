#!/usr/bin/env python3
"""The Mac window opens WizardOS's setup (the guest's front door) for everyone, and its own screens stay short.

Moved here from the setup page's tests when the page moved to humanitylabs-org/wizard-setup: these check the Mac app."""
from pathlib import Path
import unittest

REPO = Path(__file__).resolve().parents[3]
SWIFT = (REPO / "next/mac/App/main.swift").read_text()
MAC = SWIFT


class MacSetupWindow(unittest.TestCase):
    def test_mac_opens_standard_first_for_everyone(self):
        block = SWIFT[SWIFT.index("enum WizardPrivateFirstSetup"):]
        block = block[:block.index("\n}\n") + 3]
        # try-wizard#171 switch-default: standard first for everyone, no switch, no ?private_first=1.
        self.assertIn('static var setupURL: URL { URL(string: "http://127.0.0.1:\\(WizardShared.setupPort)/")! }', block)
        self.assertNotIn("private_first=1", block)
        self.assertNotIn("UserDefaults", block)
        self.assertNotIn('bool(forKey: "StandardFirstSetup")', SWIFT)
        self.assertNotIn("standardFirstKey", SWIFT)
        self.assertNotIn('UserDefaults.standard.bool(forKey: "PrivateFirstSetup")', SWIFT)
        # The stored values of both old switches are cleared at launch.
        self.assertIn('UserDefaults.standard.removeObject(forKey: "PrivateFirstSetup")', SWIFT)
        self.assertIn('UserDefaults.standard.removeObject(forKey: "StandardFirstSetup")', SWIFT)
        # Both places the window opens the front door on This Mac (ready, and the quiet retry).
        self.assertEqual(SWIFT.count("load(WizardPrivateFirstSetup.setupURL)"), 2)
        self.assertNotIn("self.load(WizardShared.localSetupURL)", SWIFT)
        self.assertNotIn("self?.load(WizardShared.localSetupURL)", SWIFT)


    def test_mac_window_screens_are_short(self) -> None:
        for text in ("Your own AI assistant that lives on your Mac.",
                     "Downloading \\(WizardOSName.text). This happens once.",
                     "Starting \\(WizardOSName.text). If macOS asks about a folder, click Allow."):
            self.assertIn(text, MAC)
        for gone in ("a small Linux computer just for your Wizard", "Open this shared folder in Finder",
                     "Wizard is your own AI with its own computer", "Where should Wizard live?"):
            self.assertNotIn(gone, MAC)

    def test_no_copy_of_the_setup_page_in_the_app(self):
        # Setup is WizardOS's: during the download the window shows WizardOS's own page fetched at the release pin
        # (Tests/test_early_setup_window.py); the app never carries a copy of it.
        self.assertNotIn("GuestUpdate/overlay/opt/wizard/setup", SWIFT)
        self.assertFalse((REPO / "next/guest/overlay/opt/wizard/setup/static").exists())
        body = SWIFT[SWIFT.index("    func openSetupAfterInstall() {"):]
        body = body[:body.index("\n    }\n")]
        self.assertIn("load(WizardPrivateFirstSetup.setupURL)", body)

if __name__ == "__main__":
    unittest.main(verbosity=2)
