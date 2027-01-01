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
import subprocess
import tempfile
import textwrap
import threading
import time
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
                       '"com.apple.quarantine"', 'trashItem', 'reopen(dest, after: [me])', 'reopen(installed, after: [me])'):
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
                       'replaceInDock(url, with: bundle)', 'reopen(newer, after: [me])', 'retryKey'):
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


def reopen_script():
    """The shell the app really runs (WizardInstallLocation.reopenScript), as Swift hands it to /bin/sh."""
    src = (MAC / 'Shared/InstallLocation.swift').read_text()
    body = src.split('static let reopenScript = """\n', 1)[1].split('\n    """', 1)[0]
    assert '\\' not in body, 'unexpected Swift escape in reopenScript'
    return textwrap.dedent(body)


class Reopen(unittest.TestCase):
    """try-wizard#488: macOS can refuse the reopen right after a quit (-600, procNotFound), and WizardOS never came back.
    Runs the real script with a stand-in `open`, `ps` and `logger`."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)
        self.app = '/Applications/Wizard OS.app'
        self.script = reopen_script()
        running = self.root / 'running'
        self.stub('/bin/ps', 'cat "%s" 2>/dev/null; echo /sbin/launchd' % running)
        self.stub('/usr/bin/logger', 'echo "$@" >> "%s/log"' % self.root)
        # open-N holds what the Nth open does; without one it starts the app.
        self.stub('/usr/bin/open', 'echo "$@" >> "{0}/opens"; n=$(wc -l < "{0}/opens"); f="{0}/open-$((n))"\n'
                  'if [ -f "$f" ]; then . "$f"; fi\necho "$1/Contents/MacOS/Wizard" > "{1}"'.format(self.root, running))

    def stub(self, tool, body):
        path = self.root / tool.rsplit('/', 1)[1]
        path.write_text('#!/bin/sh\n%s\n' % body)
        path.chmod(0o755)
        self.assertIn(tool, self.script)
        self.script = self.script.replace(tool, str(path))

    def reopen(self, *pids):
        return subprocess.run(['/bin/sh', '-c', self.script, 'wizard-reopen', self.app, *map(str, pids)],
                              capture_output=True, text=True, timeout=60).returncode

    def opens(self):
        f = self.root / 'opens'
        return f.read_text().splitlines() if f.exists() else []

    def test_opens_once_when_it_works(self):
        self.assertEqual(self.reopen(), 0)
        self.assertEqual(self.opens(), [self.app])

    def test_a_refused_open_is_tried_again(self):
        (self.root / 'open-1').write_text('echo "procNotFound -600" >&2; exit 1')
        self.assertEqual(self.reopen(), 0)
        self.assertEqual(self.opens(), [self.app] * 2)   # two tries, and never `-n` (a second copy)
        self.assertIn('came back at open 2', (self.root / 'log').read_text())

    # What GitHub's macOS 15.8.3 runner did: `open` exited 0, macOS logged -600 and nothing ran; the next open worked.
    def test_an_open_that_says_yes_but_starts_nothing_is_tried_again(self):
        for n in (1, 2):
            (self.root / ('open-%d' % n)).write_text('exit 0')
        self.assertEqual(self.reopen(), 0)
        self.assertEqual(len(self.opens()), 3)

    def test_gives_up_in_the_end_and_says_so(self):
        for n in range(1, 40):
            (self.root / ('open-%d' % n)).write_text('exit 1')
        self.assertEqual(self.reopen(), 1)
        self.assertEqual(len(self.opens()), 15)
        self.assertIn('did not come back after 15 opens', (self.root / 'log').read_text())

    def test_a_question_answered_with_cancel_is_not_asked_again(self):
        (self.root / 'open-1').write_text('echo "_LSOpenURLsWithCompletionHandler() failed with error -128." >&2; exit 1')
        self.assertEqual(self.reopen(), 1)
        self.assertEqual(len(self.opens()), 1)

    def test_waits_for_every_old_process(self):
        old = [subprocess.Popen(['sleep', t]) for t in ('0.5', '1.5')]
        for p in old:   # reaped at once: a zombie still answers kill -0
            threading.Thread(target=p.wait).start()
        started = time.time()
        self.assertEqual(self.reopen(*(p.pid for p in old)), 0)
        self.assertGreaterEqual(time.time() - started, 1.3, 'opened while an old copy still ran')
        self.assertEqual(len(self.opens()), 1)

    def test_every_reopen_of_the_app_goes_through_it(self):
        """Rename, install from the disk image, a newer copy, an older copy that had to quit: one way to come back."""
        main = (MAC / 'App/main.swift').read_text()
        self.assertEqual(main.count('WizardInstallLocation.reopenScript, "wizard-reopen"'), 1)
        self.assertNotIn('/usr/bin/open', main)
        for call in ('reopen(target, after: [me])', 'reopen(newer, after: [me])', 'reopen(bundle, after: pids + [me])',
                     'reopen(original, after: [me])', 'reopen(installed, after: [me])', 'reopen(dest, after: [me])'):
            self.assertIn(call, main)


if __name__ == '__main__':
    unittest.main()
