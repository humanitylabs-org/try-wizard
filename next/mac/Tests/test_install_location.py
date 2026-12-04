#!/usr/bin/env python3
"""try-wizard#250: WizardOS installs into ~/Applications, never asks to live in /Applications.

Some Macs (macOS 26 and 27, seen on 27.2.1) hold an ad-hoc, not yet notarized app in /Applications before its first
instruction (`_dyld_start`, launched-suspended, no window), while the same bytes in ~/Applications start. The rules are
Shared/InstallLocation.swift with XCTest Tests/InstallLocation; this checks they are wired in: the DMG offers no
/Applications shortcut and says how to install, and the app installs itself from the DMG first thing at launch."""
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

    def test_dmg_has_no_applications_shortcut_and_says_how_to_install(self):
        dmg = self.build[self.build.index('if [[ "${DMG:-1}" == 1 ]]'):]
        self.assertNotIn('ln -s /Applications', dmg)
        self.assertIn('"$STAGE/How to install WizardOS.txt"', dmg)
        self.assertIn('double-click Install WizardOS in this window', dmg)
        self.assertIn('~/Applications', dmg)

    def test_dmg_installs_with_apples_installer_into_home_applications(self):
        """Kick-back (4 Dec, macOS 27.2.1): the app opened from the DMG is held at _dyld_start too, before its own
        self-install can run. The DMG's only visible thing to open is a package Apple's Installer runs, for this user
        only (~/Applications, no admin), that installs WizardOS without quarantine and opens it from there."""
        dmg = self.build[self.build.index('if [[ "${DMG:-1}" == 1 ]]'):]
        # Nothing visible to double-click but the package; the app stays under a hidden name for the release checks
        # and the aiwizards.com/mac Terminal installer. Never chflags hidden (FinderInfo breaks codesign --strict).
        self.assertNotIn('"$STAGE/WizardOS.app"', dmg)
        self.assertIn('ditto "$APP" "$STAGE/.WizardOS.app"', dmg)
        self.assertNotIn('chflags hidden "', dmg)
        self.assertIn('productbuild --distribution "$OUT/obj/distribution.xml" --package-path "$PKGS" "$STAGE/Install WizardOS.pkg"', dmg)
        self.assertIn('--install-location /Applications', dmg)
        self.assertIn("b['BundleIsRelocatable'] = False", dmg)          # never installs over a copy elsewhere
        dist = (MAC / 'install/distribution.xml').read_text()
        self.assertIn('<domains enable_anywhere="false" enable_currentUserHome="true" enable_localSystem="false"/>', dist)
        self.assertIn('auth="none"', dist)
        self.assertIn('>WizardOS-app.pkg</pkg-ref>', dist)
        post = MAC / 'install/postinstall'
        self.assertTrue(os.access(post, os.X_OK))
        text = post.read_text()
        self.assertIn('xattr -dr com.apple.quarantine "$app"', text)
        self.assertIn('/usr/bin/open "$app"', text)
        self.assertIn('launchctl asuser "$uid" /usr/bin/sudo -u "$user" /usr/bin/open "$app"', text)   # never as root
        self.assertTrue(text.rstrip().endswith('exit 0'))

    def test_postinstall_opens_the_installed_app(self):
        """Runs the real postinstall with stub xattr/open/logger: it opens ~/Applications/WizardOS.app as the user."""
        import subprocess, tempfile
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            apps = tmp / 'home/Applications'; (apps / 'WizardOS.app').mkdir(parents=True)
            text = (MAC / 'install/postinstall').read_text()
            text = text.replace('/usr/bin/xattr', str(tmp / 'xattr')).replace('/usr/bin/open', str(tmp / 'open'))
            text = text.replace('/usr/bin/logger', str(tmp / 'logger')).replace('sleep 2', 'sleep 0')
            text = text.replace('/usr/bin/id -u)', 'echo 501)')
            script = tmp / 'postinstall'; script.write_text(text)
            for tool in ('xattr', 'open', 'logger'):
                (tmp / tool).write_text(f'#!/bin/sh\necho "{tool} $*" >> "{tmp}/calls"\n'); (tmp / tool).chmod(0o755)
            r = subprocess.run(['sh', str(script), '/Volumes/WizardOS/Install WizardOS.pkg', str(apps), '/'],
                               capture_output=True, text=True, env={'HOME': str(tmp / 'home'), 'PATH': '/usr/bin:/bin'})
            self.assertEqual(r.returncode, 0, r.stderr)
            import time; time.sleep(0.3)
            calls = (tmp / 'calls').read_text()
            self.assertIn(f'xattr -dr com.apple.quarantine {apps}/WizardOS.app', calls)
            self.assertIn(f'open {apps}/WizardOS.app', calls)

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
