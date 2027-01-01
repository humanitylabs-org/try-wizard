#!/usr/bin/env python3
"""try-wizard#494: the Mac tells WizardOS whether it is encrypted (`wizard-ctl host-disk`), for the App Manager's disk line.

Runs the real wizard-ctl with the line the Mac sends and reads the file it leaves.
"""
import base64
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

CTL = Path(__file__).resolve().parents[1] / 'overlay/opt/wizard/bin/wizard-ctl'


def volume(**kw):
    return {'name': 'Macintosh HD', 'holds': ['wizard', 'files'], 'startup': True, 'encrypted': True, **kw}


class HostDisk(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.run_dir = Path(tmp.name) / 'wizard-host'
        self.file = self.run_dir / 'disk.json'

    def ctl(self, line):
        r = subprocess.run(['bash', str(CTL)], input=line + '\n', capture_output=True, text=True,
                           env={**os.environ, 'WIZARD_HOST_RUN': str(self.run_dir)})
        return json.loads(r.stdout)

    def send(self, facts):
        return self.ctl('host-disk ' + base64.b64encode(json.dumps(facts).encode()).decode())

    def test_what_the_mac_says_is_kept_readable_for_the_app_manager(self):
        facts = {'filevault': 'on', 'volumes': [volume(holds=['wizard']),
                                                volume(name='T7 “Foto’s” $(id)', holds=['files'], startup=False, encrypted=False)]}
        self.assertEqual(self.send(facts), {'ok': True})
        self.assertEqual(json.loads(self.file.read_text()), facts)
        self.assertEqual(self.file.stat().st_mode & 0o777, 0o644)
        self.assertEqual(os.listdir(self.run_dir), ['disk.json'])

    def test_a_drive_macos_could_not_tell_about_stays_unknown(self):
        self.send({'filevault': 'unknown', 'volumes': [volume(encrypted=None)]})
        self.assertIsNone(json.loads(self.file.read_text())['volumes'][0]['encrypted'])

    def test_only_known_fields_are_kept(self):
        self.send({'filevault': 'off', 'x': 1, 'volumes': [volume(mount='/', holds=['wizard', 'x'], encrypted='yes')]})
        self.assertEqual(json.loads(self.file.read_text()),
                         {'filevault': 'off', 'volumes': [volume(holds=['wizard'], encrypted=None)]})

    def test_anything_else_is_refused_and_the_last_answer_stays(self):
        self.send({'filevault': 'off', 'volumes': []})
        before = self.file.read_text()
        for line in ('host-disk', 'host-disk $(id)', 'host-disk e30= x', 'host-disk e30=', 'host-disk !!!!',
                     'host-disk ' + 'A' * 5000, 'host-disk ' + base64.b64encode(b'{"filevault":"maybe","volumes":[]}').decode()):
            self.assertIn('error', self.ctl(line), line)
            self.assertEqual(self.file.read_text(), before, line)

    def test_a_dash_takes_it_away(self):
        self.send({'filevault': 'off', 'volumes': []})
        self.assertEqual(self.ctl('host-disk -'), {'ok': True})
        self.assertFalse(self.file.exists())
        self.assertEqual(self.ctl('host-disk -'), {'ok': True})


if __name__ == '__main__':
    unittest.main()
