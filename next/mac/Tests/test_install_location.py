#!/usr/bin/env python3
"""try-wizard#250: WizardOS installs into ~/Applications, never asks to live in /Applications.

Some Macs (macOS 26 and 27, seen on 27.2.1) hold an ad-hoc, not yet notarized app in /Applications before its first
instruction (`_dyld_start`, launched-suspended, no window), while the same bytes in ~/Applications start. The rules are
Shared/InstallLocation.swift with XCTest Tests/InstallLocation; this checks they are wired in: the DMG offers no
/Applications shortcut and says how to install, and the app installs itself from the DMG first thing at launch."""
import pathlib
import unittest

MAC = pathlib.Path(__file__).resolve().parents[1]


class InstallLocationWiring(unittest.TestCase):
    def setUp(self):
        self.build = (MAC / 'build.sh').read_text()
        self.app = (MAC / 'App/main.swift').read_text()
        self.shared = (MAC / 'Shared/InstallLocation.swift').read_text()

    def test_dmg_has_no_applications_shortcut_and_says_how_to_install(self):
        dmg = self.build[self.build.index('if [[ "${DMG:-1}" == 1 ]]'):]
        self.assertNotIn('ln -s /Applications', dmg)
        self.assertIn('ditto "$APP" "$STAGE/WizardOS.app"', dmg)
        self.assertIn('"$STAGE/How to install WizardOS.txt"', dmg)
        self.assertIn('double-click WizardOS in this window', dmg)
        self.assertIn('~/Applications', dmg)

    def test_app_installs_itself_right_after_the_rename_check(self):
        launch = self.app[self.app.index('func applicationDidFinishLaunching'):]
        launch = launch[:launch.index('\n    }\n')]
        lines = [l.strip() for l in launch.splitlines()[1:] if l.strip()]
        self.assertEqual(lines[1], 'if WizardBundleRelaunch.renameAndRelaunchIfNeeded() { return }')
        self.assertTrue(lines[2].startswith('if WizardBundleRelaunch.installAndRelaunchIfNeeded() { return }'))
        self.assertLess(launch.index('installAndRelaunchIfNeeded'), launch.index('WizardHangRecorder.start()'))
        body = self.app[self.app.index('static func installAndRelaunchIfNeeded'):]
        body = body[:body.index('\n    }\n')]
        for needed in ('WizardInstallLocation.decide(facts)', 'volumeIsReadOnlyKey', '"/usr/bin/ditto"',
                       '"com.apple.quarantine"', 'trashItem', 'reopen(dest, after: me)', 'reopen(installed, after: me)'):
            self.assertIn(needed, body)
        self.assertNotIn('removeItem', body, 'the app never deletes a copy itself; an older one goes to the Trash')

    def test_rules_built_into_the_app_only_and_tested(self):
        app_line = next(l for l in self.build.splitlines() if 'App/main.swift' in l and 'SWIFTC' in l)
        self.assertIn('Shared/InstallLocation.swift', app_line)
        host_line = next(l for l in self.build.splitlines() if 'Host/main.swift' in l and 'SWIFTC' in l)
        self.assertNotIn('InstallLocation', host_line)
        pkg = (MAC / 'Package.swift').read_text()
        self.assertIn('sources: ["InstallLocation.swift"]', pkg)
        self.assertTrue((MAC / 'Tests/InstallLocation/InstallLocationTests.swift').exists())
        for guard in ('"/AppTranslocation/"', 'readOnlyVolume', '!f.otherAppRunning', '!f.hostRunning',
                      'updateInFlightPhases', 'installed >= f.build'):
            self.assertIn(guard, self.shared)


if __name__ == '__main__':
    unittest.main()
