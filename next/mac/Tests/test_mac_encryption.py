#!/usr/bin/env python3
"""try-wizard#494: the FileVault check (switch EncryptionCheck) is wired in both halves of the Mac app, off by default.

The rules are XCTest-covered (Tests/MacEncryption) and the guest's half runs in next/guest/tests/test_host_disk.py; this
pins what neither sees.
"""
import platform
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]


class MacEncryptionWiring(unittest.TestCase):
    def setUp(self):
        read = lambda p: (MAC / p).read_text()
        self.app, self.host, self.shared = read('App/main.swift'), read('Host/main.swift'), read('Shared/Shared.swift')
        self.notice, self.report = read('App/WizardEncryptionNotice.swift'), read('Host/EncryptionReport.swift')
        self.build = read('build.sh')

    def test_both_binaries_compile_the_same_check(self):
        for main, own in (('Host/main.swift', 'Host/EncryptionReport.swift'), ('App/main.swift', 'App/WizardEncryptionNotice.swift')):
            line, = [l for l in self.build.splitlines() if l.startswith('"${SWIFTC[@]}"') and main in l]
            for f in ('Shared/MacEncryption.swift', 'Shared/MacEncryptionReader.swift', 'Shared/LaunchSafety.swift',
                      'Shared/AlwaysOn.swift', own):
                self.assertEqual(line.count(f), 1, f)

    def test_off_by_default_and_off_does_nothing(self):
        self.assertIn('defaults?.bool(forKey: WizardMacEncryption.switchKey) ?? false', self.shared)
        # The switch comes before the one call that looks at the Mac, in both halves.
        for src in (self.notice, self.report):
            self.assertEqual(src.count('WizardMacEncryptionReader.read()'), 1)
            self.assertLess(src.index('WizardShared.encryptionCheckOn'), src.index('WizardMacEncryptionReader.read()'))

    def test_checked_at_launch_at_setup_and_on_coming_back(self):
        attach = self.notice[self.notice.index('    func attach('):self.notice.index('    @objc func check()')]
        self.assertIn('NSApplication.didBecomeActiveNotification', attach)
        self.assertIn('check()', attach.splitlines()[-3])
        self.assertIn('encryption.attach(to: root)', self.app)
        for fn in ('    func begin() {', '    func showInstallReady('):
            body = self.app[self.app.index(fn):]
            self.assertIn('WizardEncryptionNotice.shared.check()', body[:body.index('\n    }\n')])

    def test_macos_is_asked_off_the_main_thread(self):
        self.assertLess(self.notice.index('Task.detached'), self.notice.index('WizardMacEncryptionReader.read()'))
        self.assertLess(self.report.index('DispatchQueue.global'), self.report.index('WizardMacEncryptionReader.read()'))

    def test_each_start_of_wizardos_is_told_again(self):
        self.assertIn('self?.encryption.stateChanged()', self.host)
        self.assertIn('if vm.state != .running { delivered = nil }', self.report)
        self.assertIn('encryption.start()', self.host)


@unittest.skipUnless(platform.system() == 'Darwin' and shutil.which('xcrun'), 'asks a real Mac')
class RealMac(unittest.TestCase):
    def test_the_host_tells_wizardos_about_this_mac(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'encryption-report'
            files = ['Host/EncryptionReport.swift', 'Shared/MacEncryption.swift', 'Shared/MacEncryptionReader.swift',
                     'Shared/LaunchSafety.swift', 'Shared/AlwaysOn.swift', 'Tests/EncryptionReport/main.swift']
            build = subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', *[str(MAC / f) for f in files], '-o', str(binary)],
                                   capture_output=True, text=True, timeout=600)
            self.assertEqual(build.returncode, 0, build.stderr[-3000:])
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=120)
        print(run.stdout)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr[-2000:])
        self.assertIn('ENCRYPTION_REPORT_OK', run.stdout)


if __name__ == '__main__':
    unittest.main()
