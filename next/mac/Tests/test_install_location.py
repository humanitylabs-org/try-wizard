#!/usr/bin/env python3
"""Where WizardOS lives: the drag-to-Applications DMG (Miguel, 18 Dec 2026) and the app's own install rules.

try-wizard#250: some Macs held an ad-hoc, not yet notarized app in /Applications at `_dyld_start`, so 0.8.40-0.8.86
installed into ~/Applications with a package. Since 0.8.84 releases are notarized and stapled, so the DMG is the
classic drag to /Applications again. The rules are Shared/InstallLocation.swift with XCTest Tests/InstallLocation:
an app opened straight from the DMG (or translocated) still installs itself into ~/Applications, and the first
launch from /Applications retires an older ~/Applications copy so only one remains."""
import os
import pathlib
from pathlib import Path
import unittest

MAC = pathlib.Path(__file__).resolve().parents[1]


class InstallLocationWiring(unittest.TestCase):
    def setUp(self):
        self.build = (MAC / 'build.sh').read_text()
        self.app = (MAC / 'App/main.swift').read_text()
        self.shared = (MAC / 'Shared/InstallLocation.swift').read_text()

    def dmg(self):
        return self.build[self.build.index('if [[ "${DMG:-1}" == 1 ]]'):]

    def test_dmg_is_drag_to_applications(self):
        """Miguel, 18 Dec 2026: the classic DMG. WizardOS.app beside an Applications shortcut, the app icon on the
        disk, nothing else: no installer package and no read-me (the app is notarized and stapled since 0.8.84)."""
        dmg = self.dmg()
        self.assertIn('ditto "$APP" "$STAGE/WizardOS.app"', dmg)
        self.assertIn('ln -s /Applications "$STAGE/Applications"', dmg)
        self.assertIn('cp "$OUT/obj/Wizard.icns" "$STAGE/.VolumeIcon.icns"', dmg)
        for gone in ('.WizardOS.app', 'pkgbuild', 'productbuild', 'Install WizardOS.pkg', '.txt'):
            self.assertNotIn(gone, dmg)
        self.assertNotIn('chflags hidden "', dmg)   # FinderInfo on the app breaks codesign --strict
        self.assertFalse((MAC / 'install').exists())

    def test_app_installs_itself_right_after_the_rename_check(self):
        launch = self.app[self.app.index('func applicationDidFinishLaunching'):]
        launch = launch[:launch.index('\n    }\n')]
        lines = [l.strip() for l in launch.splitlines()[1:] if l.strip()]
        self.assertEqual(lines[1], 'if WizardBundleRelaunch.renameAndRelaunchIfNeeded() { return }')
        self.assertTrue(lines[2].startswith('if WizardBundleRelaunch.installAndRelaunchIfNeeded() { return }'))
        self.assertTrue(lines[3].startswith('if WizardBundleRelaunch.retireHomeCopiesIfNeeded() { return }'))
        self.assertLess(launch.index('retireHomeCopiesIfNeeded'), launch.index('WizardHangRecorder.start()'))
        body = self.app[self.app.index('static func installAndRelaunchIfNeeded'):]
        body = body[:body.index('\n    }\n')]
        for needed in ('WizardInstallLocation.decide(facts)', 'volumeIsReadOnlyKey', '"/usr/bin/ditto"',
                       '"com.apple.quarantine"', 'trashItem', 'reopen(dest, after: me)', 'reopen(installed, after: me)'):
            self.assertIn(needed, body)
        self.assertNotIn('removeItem', body, 'the app never deletes a copy itself; an older one goes to the Trash')
        # A translocated copy whose original is in /Applications is approved and reopened there (one copy, there).
        self.assertLess(body.index('translocatedFromApplications('), body.index('WizardInstallLocation.decide(facts)'))
        self.assertIn('"SecTranslocateCreateOriginalPathForURL"', self.app)

    def test_first_launch_from_applications_retires_the_home_copy(self):
        """A Mac installed before 0.8.87 has WizardOS in ~/Applications, and one that tried the October MVP may have
        /Applications/Wizard MVP.app (build 1, same bundle id; Jan, 21 Dec 2026). A launch from either Applications
        folder must leave one copy: it finds copies at the known names AND through Launch Services, asks what runs from
        an old copy (or from one already in the Trash) to quit, reopens once it has, then moves the old copies to the
        Trash and points their Dock icons here. A newer copy is opened instead."""
        body = self.app[self.app.index('static func retireHomeCopiesIfNeeded'):]
        body = body[:body.index('\n    }\n')]
        for needed in ('WizardInstallLocation.homeCopies(facts)', 'homeCopyCandidates(home: home)',
                       'urlsForApplications(withBundleIdentifier: WizardShared.appBundleID)',
                       'WizardInstallLocation.applicationsFolder(of: $0, home: home) != nil',
                       'WizardShared.appBundleID', 'WizardShared.hostBundleID', 'WizardInstallLocation.runsFrom(',
                       'WizardInstallLocation.isStaleRunner(', '$0.terminate()', 'trashItem',
                       'replaceInDock(url, with: bundle)', 'reopen(newer, after: me)', 'retryKey'):
            self.assertIn(needed, body)
        self.assertNotIn('removeItem(at', body, 'an older copy goes to the Trash, never deleted')
        self.assertNotIn('forceTerminate', body)
        self.assertIn('static func homeCopies(_ f: HomeCopyFacts) -> HomeCopyDecision', self.shared)
        self.assertIn('static let homeCopyNames = ["WizardOS.app", "Wizard MVP.app"]', self.shared)
        # Both Applications folders, and nothing else, are searched and retired from.
        self.assertIn('[systemApplications, home.appendingPathComponent("Applications", isDirectory: true)]', self.shared)
        rules = self.shared[self.shared.index('static func homeCopies('):]
        rules = rules[:rules.index('\n    }\n')]
        self.assertNotIn('guard runsFromSystemApplications', rules, 'a ~/Applications copy retires older copies too')
        self.assertIn('applicationsFolder(of: f.bundle', rules)
        self.assertIn('applicationsFolder(of: $0.key', rules)

    def test_uninstall_covers_the_same_copies(self):
        """Uninstall (ResetPlan) trashes the same names from the same two folders that a launch retires from."""
        reset = (MAC / 'Shared/ResetPlan.swift').read_text()
        self.assertIn('static let appNames = ["WizardOS.app", "Wizard MVP.app"]', reset)
        self.assertIn('for dir in [userApps, systemApplications]', reset)

    def test_host_opens_its_own_app(self):
        """Open Wizard in the Host's menu opens the app the Host lives in, not Launch Services' pick by bundle id
        (which could be an old Wizard MVP.app)."""
        host = (MAC / 'Host/main.swift').read_text()
        body = host[host.index('@objc func openWizard()'):]
        body = body[:body.index('\n    }\n')]
        self.assertLess(body.index('Self.containingApp(Bundle.main.bundleURL)'), body.index('urlForApplication('))
        self.assertIn('static func containingApp(ofHost host: URL) -> URL?', self.shared)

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
