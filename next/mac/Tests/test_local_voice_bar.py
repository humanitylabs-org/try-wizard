#!/usr/bin/env python3
"""try-wizard#267: the Mac's local voice strip is slim, shows real progress and offers Retry only after a failure.

The rule is Shared/LocalVoiceBar.swift (XCTest Tests/LocalVoiceBar, run by `swift test`); this checks the window uses
only that rule and that the file is built into the app.
"""
from pathlib import Path
import re
import unittest

MAC = Path(__file__).resolve().parents[1]


class LocalVoiceBarWiring(unittest.TestCase):
    def setUp(self):
        self.main = (MAC / "App/main.swift").read_text()
        self.shared = (MAC / "Shared/LocalVoiceBar.swift").read_text()

    def test_one_rule_decides_the_strip(self):
        self.assertIn("WizardLocalVoiceBar.view(status, osUpdating: WizardUpdater.osUpdating)", self.main)
        self.assertNotIn("struct LocalVoiceStatus", self.main)
        self.assertNotIn("status?.summary", self.main)
        self.assertNotIn("canRetry ?? true", self.main)

    def test_no_full_height_row_and_no_placeholder(self):
        self.assertIsNone(re.search(r"voiceHeight\.constant\s*=\s*(ready \? 0 : )?64", self.main))
        self.assertNotIn("Checking local voice preparation", self.main)
        self.assertNotIn("Retry to request preparation", self.main)
        self.assertIn("static let quietHeight = 22.0", self.shared)

    def test_retry_only_after_a_failure(self):
        self.assertIn('var failed: Bool { !isReady && state != "preparing" }', self.shared)
        self.assertIn("var canRetry: Bool { failed }", self.shared)
        self.assertIn("voiceRetry.isHidden = !view.showsRetry", self.main)

    def test_built_and_tested(self):
        app_line = next(l for l in (MAC / "build.sh").read_text().splitlines() if "App/main.swift" in l and "SWIFTC" in l)
        self.assertIn("Shared/LocalVoiceBar.swift", app_line)
        pkg = (MAC / "Package.swift").read_text()
        self.assertIn('sources: ["LocalVoiceBar.swift"]', pkg)
        self.assertTrue((MAC / "Tests/LocalVoiceBar/LocalVoiceBarTests.swift").exists())


if __name__ == "__main__":
    unittest.main()
