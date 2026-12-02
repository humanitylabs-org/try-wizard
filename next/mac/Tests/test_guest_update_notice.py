#!/usr/bin/env python3
"""A guest update that doesn't go in says why in owner words (try-wizard#228).

A fresh 0.8.21 Mac showed "The latest setup couldn't be added (Prior guest restored — Local maintenance deferred: A
Hermes command-line or terminal session is still open. Finish and close it normally, then retry. It has not been
interrupted.); WizardOS starts as downloaded." on a Mac where nobody had opened a terminal, and during the rollback
(minutes) only "Activation failed; stopping safely to restore the prior disk…". The rules live in
Shared/GuestUpdateNotice.swift (XCTest Tests/GuestUpdateNotice); this checks they are wired into every guest update
path of the App and built into it.
"""
import re
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]


def block(src, start, end):
    a = src.index(start)
    return src[a:src.index(end, a)]


class GuestUpdateNoticeWiringTests(unittest.TestCase):
    def setUp(self):
        self.updater = (MAC / 'App/WizardUpdater.swift').read_text()
        self.activation = (MAC / 'App/WizardGuestActivation.swift').read_text()
        self.rule = (MAC / 'Shared/GuestUpdateNotice.swift').read_text()

    def test_fresh_install_failure_uses_owner_words(self):
        fresh = block(self.updater, '    func admitFreshGuestUpdate()', '    @objc func checkForUpdates(')
        self.assertIn('WizardGuestUpdateNotice.freshInstallFailed($0, osName: WizardOSName.text)', fresh)
        self.assertIn('WizardGuestUpdateNotice.progress(raw)', fresh)
        self.assertIn('NSLog("Wizard: fresh-install guest update did not go in: %@", error)', fresh)
        self.assertNotIn("couldn't be added (\\(", fresh)

    def test_finish_updating_and_app_update_failures_use_owner_words(self):
        self.assertIn('WizardGuestUpdateNotice.finishFailed(error, rolledBack: rolledBack, osName: WizardOSName.text)', self.updater)
        self.assertIn('WizardGuestUpdateNotice.appUpdateFailed($0, osName: WizardOSName.text)', self.updater)
        self.assertNotIn("couldn't finish updating (\\(error))", self.updater)
        # Every activation the App starts maps the rollback line.
        starts = self.updater.count('WizardGuestActivation.shared.activate()')
        maps = self.updater.count('WizardGuestUpdateNotice.progress(')
        self.assertGreaterEqual(maps, 3)
        self.assertGreaterEqual(starts, 3)

    def test_rollback_line_still_matches_the_activation(self):
        match = re.search(r'static let activationFailedPrefix = "([^"]+)"', self.rule)
        self.assertIsNotNone(match)
        prefix = match.group(1)
        self.assertIn(f'"{prefix}', self.activation)

    def test_built_into_the_app_and_package(self):
        build = (MAC / 'build.sh').read_text()
        app_line = next(l for l in build.splitlines() if 'App/main.swift' in l and 'App/WizardUpdater.swift' in l)
        self.assertIn('Shared/GuestUpdateNotice.swift', app_line)
        package = (MAC / 'Package.swift').read_text()
        self.assertRegex(package, r'name: "WizardGuestUpdateNotice".*sources: \["GuestUpdateNotice.swift"\]')
        self.assertIn('path: "Tests/GuestUpdateNotice"', package)


if __name__ == '__main__':
    unittest.main()
