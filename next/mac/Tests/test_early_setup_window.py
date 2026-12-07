#!/usr/bin/env python3
"""try-wizard#341: the Mac window shows the setup page it carries as soon as a first install starts, answers it while
WizardOS installs, and hands the answers to WizardOS's setup once it is up. Source checks of the window wiring (the
logic itself is tested in Tests/EarlySetup, which runs on macOS CI)."""
from pathlib import Path
import re
import unittest

MAC = Path(__file__).resolve().parents[1]
MAIN = (MAC / "App/main.swift").read_text()
PAGE = (MAC / "App/WizardEarlySetupPage.swift").read_text()
BUILD = (MAC / "build.sh").read_text()
PACKAGE = (MAC / "Package.swift").read_text()


def body(src, signature):
    start = src.index(signature)
    depth, i = 0, src.index("{", start)
    while True:
        depth += {"{": 1, "}": -1}.get(src[i], 0)
        if depth == 0:
            return src[start:i + 1]
        i += 1


class EarlySetupWindow(unittest.TestCase):
    def test_built_into_the_app_and_tested(self):
        app_line = next(l for l in BUILD.splitlines() if "App/main.swift" in l and "-o \"$APP/Contents/MacOS/Wizard\"" in l)
        self.assertIn("Shared/EarlySetup.swift", app_line)
        self.assertIn("App/WizardEarlySetupPage.swift", app_line)
        self.assertIn('sources: ["EarlySetup.swift"]', PACKAGE)
        self.assertIn('path: "Tests/EarlySetup"', PACKAGE)

    def test_the_window_answers_its_own_setup_address(self):
        init = body(MAIN, "    init() {\n        let cfg = WKWebViewConfiguration()")
        self.assertIn("cfg.setURLSchemeHandler(WizardSetupSchemeHandler.shared, forURLScheme: WizardEarlySetup.scheme)", init)
        self.assertLess(init.index("setURLSchemeHandler"), init.index("web = WKWebView("))

    def test_install_starts_with_name_and_brain(self):
        install = body(MAIN, "    func installOnThisMac()")
        self.assertLess(install.index("beginFirstInstall()"), install.index("beginEarlySetup()"))
        self.assertLess(install.index("beginEarlySetup()"), install.index("installer.install()"))
        picked = body(MAIN, "    @objc func chooseOSFile()")
        self.assertIn("self.beginEarlySetup()", picked)

    def test_the_bar_becomes_the_pages_install_line(self):
        show = body(MAIN, "    func showFirstInstall(")
        self.assertIn("if earlySetup != nil { overlay.isHidden = true; pushEarlyInstall() }", show)
        tick = body(MAIN, "    private func tickFirstInstall()")
        self.assertIn("if earlySetup != nil, overlay.isHidden { pushEarlyInstall(); return }", tick)
        push = body(MAIN, "    func pushEarlyInstall()")
        self.assertIn("window.wizardInstall && window.wizardInstall(", push)
        self.assertIn(".fragmentsAllowed", push, "the line goes to the page as a JSON string")

    def test_answers_reach_wizardos_before_its_setup_opens(self):
        connect = body(MAIN, "    func connectLocal()")
        self.assertIn("self.openSetupAfterInstall()", connect)
        self.assertNotIn("self.load(WizardPrivateFirstSetup.setupURL)", connect)
        after = body(MAIN, "    func openSetupAfterInstall()")
        self.assertIn("early.handOver(to: WizardPrivateFirstSetup.setupURL)", after)
        self.assertIn("load(WizardPrivateFirstSetup.setupURL)", after, "no answers: setup opens as before")
        hand = body(PAGE, "    func handOver(to setup: URL")
        self.assertIn("applySteps(guestState:", hand)
        self.assertIn("forgetSecrets()", hand)

    def test_the_install_ends_on_wizardos_setup_not_on_the_apps_page(self):
        self.assertIn("if firstInstall?.stage == .start, Store.active?.kind == .thisMac, !showingEarlySetup { endFirstInstall(reachedSetup: true) }", MAIN)

    def test_wizardos_ready_first_waits_for_the_owners_brain(self):
        after = body(MAIN, "    func openSetupAfterInstall()")
        self.assertIn("if let early = earlySetup, showingEarlySetup, early.brain == nil {", after)
        self.assertIn("early.onAnswered = {", after)
        self.assertLess(after.index("early.brain == nil"), after.index("early.handOver("))

    def test_the_page_stays_up_through_the_fresh_install_guest_update(self):
        self.assertIn("controller.web.isHidden = frozen && !controller.showingEarlySetup", MAIN)

    def test_a_stopped_request_is_never_answered(self):
        self.assertIn("guard live.remove(id) != nil", PAGE)


if __name__ == "__main__":
    unittest.main()
