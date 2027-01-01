#!/usr/bin/env python3
"""The Mac window's red, yellow and green buttons are centred in Wizard's top bar (try-wizard#483).

On macOS App/WizardWindowButtons.swift runs in a real window (Tests/WindowButtons); everywhere the wiring in
App/main.swift is checked as source, like test_window_titlebar_inset.py.
"""
import platform
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
MAIN = (MAC / "App/main.swift").read_text()


def block(start, end="\n    }\n"):
    i = MAIN.index(start)
    return MAIN[i:MAIN.index(end, i)]


class Wiring(unittest.TestCase):
    def test_built_into_the_app(self):
        self.assertIn("App/WizardWindowButtons.swift", (MAC / "build.sh").read_text())

    def test_placed_whenever_the_bar_or_the_window_changes(self):
        for where in ("func publishTitleBarInset()", "func windowDidResize", "func windowDidFailToEnterFullScreen",
                      "progress p: Double? = nil, spinning"):
            self.assertIn("placeWindowButtons()", block(where), where)
        self.assertIn("self?.placeWindowButtons()", block("overlay.onCover =", "\n"))
        self.assertIn("publishTitleBarInset()", block("func setWizardZoom"))
        self.assertIn("windowButtons.report(regions.hasBar ? regions.header.height : nil)", block("func updateDragRegions("))

    def test_own_screens_and_other_pages_have_no_bar(self):
        self.assertIn("let ownScreen = !overlay.isHidden && progress.isHidden", block("func placeWindowButtons()"))
        self.assertIn("if !isTrustedDocument { windowButtons.forget(); placeWindowButtons() }", block("didCommit navigation"))

    def test_full_screen_is_macos(self):
        self.assertIn("willEnterFullScreen(window)", block("func windowWillEnterFullScreen"))
        self.assertIn("didLeaveFullScreen(); controller.placeWindowButtons()", block("func windowDidExitFullScreen", "\n"))


@unittest.skipUnless(platform.system() == "Darwin" and shutil.which("xcrun"), "a real window needs macOS")
class RealWindow(unittest.TestCase):
    def test_buttons_in_a_window(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "window-buttons"
            build = subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(MAC / "App/WizardWindowButtons.swift"),
                                    str(MAC / "Tests/WindowButtons/main.swift"), "-framework", "AppKit", "-o", str(binary)],
                                   capture_output=True, text=True, timeout=600)
            self.assertEqual(build.returncode, 0, build.stderr[-3000:])
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr[-2000:])
        self.assertIn("WINDOW_BUTTONS_OK", run.stdout)


if __name__ == "__main__":
    unittest.main()
