#!/usr/bin/env python3
"""try-wizard#241: nothing that waits on a system service runs on the main thread at launch, and a stall is recorded.

The rules themselves (time-limited tool runs, the hang watch) are Shared/LaunchSafety.swift with XCTest
Tests/LaunchSafety; this checks they are wired into the app."""
import pathlib
import re
import unittest

MAC = pathlib.Path(__file__).resolve().parents[1]


def body(text, start):
    """The brace-balanced body that follows the first occurrence of `start`."""
    i = text.index(start)
    j = text.index('{', i)
    depth = 0
    for k in range(j, len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[j:k + 1]
    raise AssertionError('unbalanced ' + start)


class LaunchSafetyWiring(unittest.TestCase):
    def setUp(self):
        self.main = (MAC / 'App/main.swift').read_text()
        self.keys = (MAC / 'App/WizardKeys.swift').read_text()
        self.meetings = (MAC / 'App/MeetingUI.swift').read_text()
        self.launch = body(self.main, 'func applicationDidFinishLaunching')

    def test_hidutil_is_time_limited_and_never_waited_on(self):
        caps = body(self.keys, 'enum CapsLockRemap')
        self.assertNotIn('waitUntilExit', caps)
        self.assertIn('WizardBoundedProcess.run(tool, args, timeout: toolTimeout)', caps)
        self.assertRegex(caps, r'static let toolTimeout: TimeInterval = [1-5]\b')

    def test_launch_installs_the_wizard_key_in_the_background(self):
        key = body(self.main, 'func installWizardKey()')
        self.assertIn('CapsLockRemap.installInBackground()', key)
        self.assertNotRegex(key, r'CapsLockRemap\.install\(\)')
        setter = body(self.keys, 'static var enabled: Bool')
        self.assertNotRegex(setter, r'\binstall\(\)|\bremove\(\)')

    def test_quit_restores_the_keyboard_with_a_limit(self):
        quit = body(self.main, 'func applicationWillTerminate')
        self.assertIn('CapsLockRemap.removeBeforeQuit()', quit)
        self.assertNotIn('CapsLockRemap.active', quit)

    def test_call_detector_asks_core_audio_off_the_main_thread(self):
        check = body(self.meetings, '    func check()')
        self.assertIn('scanQueue.async', check)
        self.assertIn('Self.inputUsers()', check)
        self.assertIn('DispatchQueue.main.async', check)
        # inputUsers() is only ever called from that background scan.
        self.assertEqual(len(re.findall(r'inputUsers\(\)', self.meetings)), 2)

    def test_hang_recorder_starts_right_after_the_rename_check_and_names_launch_steps(self):
        first = self.launch.split('\n')[1:5]
        self.assertTrue(any('WizardHangRecorder.start()' in line for line in first), first)
        for step in ('launch: window', 'launch: Wizard key', 'launch: meetings and voice keys', 'launch: updater',
                     'launch: first screen', 'running'):
            self.assertIn('WizardHangRecorder.step("%s")' % step, self.launch)
        rec = body(self.main, 'enum WizardHangRecorder')
        self.assertIn('app-hang.log', rec)
        self.assertIn('WizardBoundedProcess.run("/usr/bin/sample"', rec)

    def test_built_and_tested(self):
        build = (MAC / 'build.sh').read_text()
        app_line = next(line for line in build.splitlines() if 'App/main.swift' in line and 'SWIFTC' in line)
        self.assertIn('Shared/LaunchSafety.swift', app_line)
        package = (MAC / 'Package.swift').read_text()
        self.assertRegex(package, r'name: "WizardLaunchSafety".*sources: \["LaunchSafety.swift"\]')
        self.assertTrue((MAC / 'Tests/LaunchSafety/LaunchSafetyTests.swift').exists())


if __name__ == '__main__':
    unittest.main()
