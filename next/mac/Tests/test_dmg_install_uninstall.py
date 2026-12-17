#!/usr/bin/env python3
"""A DMG install and uninstall work like the two aiwizards.com/mac commands (Miguel, 17 Dec 2026).

- Install: a plain DMG install (Install WizardOS.pkg) follows the same tester disk feed and For testers channel as
  `curl -fsSL https://aiwizards.com/mac | bash`; the rule and its one switch are Shared/InstallChannel.swift
  (XCTest Tests/InstallChannel). The package installs into ~/Applications, where mac.sh's reset/uninstall look.
- Uninstall: WizardOS › Uninstall WizardOS… removes what `… | bash -s uninstall` removes (XCTest Tests/ResetPlan).
  MAC_SH_UNINSTALL below mirrors aiwizards.com public/mac.sh; change both together.
"""
import re
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
ROOT = MAC.parents[1]

# aiwizards.com public/mac.sh, `reset`/`uninstall` (17 Dec 2026).
MAC_SH_UNINSTALL = {
    'support': ['Wizard MVP', 'Wizard'],
    'apps': ['WizardOS.app', 'Wizard MVP.app'],          # in ~/Applications and /Applications
    'library': ['Caches', 'WebKit', 'HTTPStorages', 'Saved Application State'],
    'domains': ['org.humanitylabs.wizard.mvp', 'org.humanitylabs.wizard.mvp.host'],
}


class DMGInstallUsesTheCurlChannel(unittest.TestCase):
    app = (MAC / 'App/main.swift').read_text()
    channel = (MAC / 'Shared/InstallChannel.swift').read_text()

    def test_one_switch(self):
        self.assertEqual(len(re.findall(r'static let testersByDefault = (true|false)', self.channel)), 1)
        self.assertIn('static let testersByDefault = true', self.channel)
        self.assertIn('"os-beta/latest.json"', self.channel)

    def test_feed_reads_the_override_first(self):
        feed = self.app.split('static var osFeedURL: URL {', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('WizardInstallChannel.feed(override: d.string(forKey: WizardInstallChannel.feedKey))', feed)

    def test_seeded_once_at_launch_before_anything_reads_the_feed(self):
        launch = self.app[self.app.index('func applicationDidFinishLaunching'):]
        launch = launch[:launch.index('\n    }\n')]
        self.assertIn('Store.seedInstallChannel()', launch)
        self.assertLess(launch.index('Store.seedInstallChannel()'), launch.index('buildMenus()'))
        self.assertEqual(self.app.count('Store.seedInstallChannel()'), 1)
        seed = self.app.split('static func seedInstallChannel() {', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('!WizardShared.osInstalled && backends.isEmpty', seed)
        self.assertIn('d.object(forKey: WizardInstallChannel.feedKey) != nil', seed)
        self.assertIn('d.object(forKey: WizardInstallChannel.testersKey) != nil', seed)

    def test_same_keys_the_host_and_mac_sh_use(self):
        host = (MAC / 'Host/OSUpdates.swift').read_text()
        self.assertIn('bool(forKey: "testersChannel")', host)
        self.assertIn('static let testersKey = "testersChannel"', self.channel)
        self.assertIn('static let feedKey = "osFeedURL"', self.channel)

    def test_compiled_into_the_app(self):
        line = next(l for l in (MAC / 'build.sh').read_text().splitlines() if '"$APP/Contents/MacOS/Wizard"' in l and 'App/main.swift' in l)
        self.assertIn('Shared/InstallChannel.swift', line)


class DMGPackageMatchesTheCurlPath(unittest.TestCase):
    build = (MAC / 'build.sh').read_text()

    def test_installs_into_home_applications_and_opens_it(self):
        dist = (MAC / 'install/distribution.xml').read_text()
        self.assertIn('enable_currentUserHome="true" enable_localSystem="false"', dist)   # ~/Applications, like mac.sh
        post = (MAC / 'install/postinstall').read_text()
        self.assertIn('$HOME/Applications/WizardOS.app', post)
        self.assertIn('/usr/bin/open "$app"', post)

    def test_txt_is_one_line_and_no_longer_mentions_gatekeeper(self):
        dmg = self.build[self.build.index('if [[ "${DMG:-1}" == 1 ]]'):]
        txt = dmg.split('"$STAGE/How to install WizardOS.txt" <<\'TXT\'\n', 1)[1].split('\nTXT\n', 1)[0]
        self.assertEqual(len(txt.splitlines()), 1)
        self.assertNotIn("can't check", txt)
        self.assertNotIn('Open Anyway', txt)
        self.assertIn('~/Applications', txt)


class UninstallMatchesMacSh(unittest.TestCase):
    plan = (MAC / 'Shared/ResetPlan.swift').read_text()
    flow = (MAC / 'Shared/ResetFlow.swift').read_text()
    app = (MAC / 'App/main.swift').read_text()

    def test_same_list_as_mac_sh(self):
        self.assertIn('static let legacySupportName = "Wizard"', self.plan)
        self.assertIn('static let appNames = ["WizardOS.app", "Wizard MVP.app"]', self.plan)
        self.assertIn('static let libraryFolders = ["Caches", "WebKit", "HTTPStorages", "Saved Application State"]', self.plan)
        self.assertIn('static let domains = [appBundleID, hostBundleID]', self.plan)
        self.assertEqual(MAC_SH_UNINSTALL['apps'], ['WizardOS.app', 'Wizard MVP.app'])

    def test_menu_item_in_the_app_menu(self):
        self.assertIn('NSMenuItem(title: "Uninstall \\(WizardOSName.text)…", action: action, keyEquivalent: "")', self.flow)
        menus = self.app.split('@MainActor func buildMenus() {', 1)[1].split('appItem.submenu = appMenu', 1)[0]
        self.assertIn('WizardReset.addUninstallMenuItem(to: appMenu, target: self, action: #selector(uninstallWizardOS(_:)))', menus)

    def test_one_confirmation_cancel_is_default(self):
        c = self.flow.split('static func confirmUninstall(', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('cancel.keyEquivalent = "\\r"', c)
        self.assertIn('let go = a.addButton(withTitle: "Uninstall")\n        go.hasDestructiveAction = true\n        go.keyEquivalent = ""', c)
        self.assertIn('done(r == .alertSecondButtonReturn)', c)

    def test_stops_everything_erases_trashes_and_quits(self):
        u = self.app.split('@objc func uninstallWizardOS(_ sender: Any?) {', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('resetRefusal()', u)
        self.assertIn('self.runReset(trash: true, uninstall: true)', u)
        r = self.app.split('@MainActor func runReset(trash: Bool, uninstall: Bool = false) {', 1)[1].split('\n    // MARK: Uninstall', 1)[0]
        order = ['stopHostForReset', 'login.unregister()', 'removeAllFromDock()', 'WizardReset.currentUninstallPlan()',
                 'WizardReset.launchEraser(plan, waitFor: [getpid()])', 'WizardReset.trashForUninstall(running: Bundle.main.bundleURL)', 'exit(0)']
        pos = [r.index(x) for x in order]
        self.assertEqual(pos, sorted(pos))


if __name__ == '__main__':
    unittest.main()
