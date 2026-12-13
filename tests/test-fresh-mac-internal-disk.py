#!/usr/bin/env python3
"""try-wizard#413: the Fresh Mac check keeps its data home and saved installed Mac on the internal disk.

On Thales the runner's HOME is on the media disk, and macOS holds the app's first write to a data home there behind the
"removable volume" prompt nobody can answer (boot BLOCKED every day since 8 Dec, #404). fresh-mac.yml's gate step now
puts FRESH_MAC_DATA_HOME and SNAPSHOT_DIR under the account's own home on the internal disk (one volume, so the saved
Mac stays an APFS clone), stops when that disk has under 40 GB free instead of filling it, and a last step removes the
run's data home so the space comes back. These tests run the workflow's own step scripts on Linux with stand-ins for
dscl, df, diskutil and the other macOS tools.
"""
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FRESH = ROOT / '.github/workflows/fresh-mac.yml'


def step_script(name):
    """The `run: |` block of the check job's step called `name`, dedented."""
    text = FRESH.read_text()
    m = re.search(r'(?m)^      - name: ' + re.escape(name) + r'\n(?:        (?!run:).*\n)*        run: \|\n((?:          .*\n|\s*\n)+)', text)
    assert m, f'no step {name!r} in fresh-mac.yml'
    return '\n'.join(line[10:] for line in m.group(1).splitlines()) + '\n'


STUBS = {
    'dscl': 'echo "NFSHomeDirectory: $FAKE_ACCOUNT_HOME"',
    'launchctl': 'echo Aqua',
    'sw_vers': 'echo 15.1',
    # df -P <path> / df -g <path>: one header and one line; the mount point and free GB come from the env.
    'df': 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"; '
          'echo "/dev/disk3s5 100 50 $FAKE_FREE_GB 50% $FAKE_MOUNT"',
    'diskutil': 'echo "   Device Location:           $FAKE_LOCATION"; echo "   Removable Media:           Fixed"',
    'du': 'echo "17 $2"',
    'pkill': 'echo "pkill $*" >> "$FAKE_LOG"; exit 1',
    'pgrep': 'exit 1',
}


class FreshMacInternalDisk(unittest.TestCase):
    def run_step(self, name, env_extra, free=65, location='Internal', mount='/System/Volumes/Data'):
        td = tempfile.TemporaryDirectory(); self.addCleanup(td.cleanup)
        tmp = Path(td.name)
        bin_ = tmp / 'bin'; bin_.mkdir()
        for tool, body in STUBS.items():
            (bin_ / tool).write_text('#!/bin/bash\n' + body + '\n'); (bin_ / tool).chmod(0o755)
        media = tmp / 'media'; (media / 'WizardCI').mkdir(parents=True)
        (media / 'WizardCI/fresh-mac-check.enabled').touch()
        acct = tmp / 'Users/thales'; acct.mkdir(parents=True)
        env = dict(os.environ, PATH=f'{bin_}:{os.environ["PATH"]}', MEDIA=str(media), HOME=str(media / 'home'),
                   FAKE_ACCOUNT_HOME=str(acct), FAKE_FREE_GB=str(free), FAKE_LOCATION=location, FAKE_MOUNT=mount,
                   FAKE_LOG=str(tmp / 'calls.log'), GITHUB_ENV=str(tmp / 'github_env'),
                   GITHUB_STEP_SUMMARY=str(tmp / 'summary'))
        env.update({k: v.format(acct=acct) for k, v in env_extra.items()})
        r = subprocess.run(['bash', '-e', '-c', step_script(name)], env=env, capture_output=True, text=True)
        genv = dict(line.split('=', 1) for line in (tmp / 'github_env').read_text().splitlines()) \
            if (tmp / 'github_env').exists() else {}
        return r, genv, acct, tmp

    def test_data_home_and_saved_mac_go_on_the_internal_disk(self):
        r, genv, acct, _ = self.run_step('Can this Mac run a fresh setup?', {})
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(genv['FRESH_MAC_DATA_HOME'], f'{acct}/WizardCI/fresh-mac/home')
        self.assertEqual(genv['SNAPSHOT_DIR'], f'{acct}/WizardCI/fresh-mac/snapshot')
        self.assertEqual(Path(genv['FRESH_MAC_DATA_HOME']).parent, Path(genv['SNAPSHOT_DIR']).parent,
                         'one volume, so the saved Mac is an APFS clone')
        self.assertEqual(genv['FREE_BEFORE'], '65')
        self.assertNotIn('/media/', genv['FRESH_MAC_DATA_HOME'])

    def test_under_40_gb_free_stops_instead_of_filling_the_disk(self):
        r, genv, _, _ = self.run_step('Can this Mac run a fresh setup?', {}, free=39)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('only 39 GB free on the internal disk', r.stdout + r.stderr)
        self.assertNotIn('FRESH_MAC_DATA_HOME', genv)

    def test_an_external_account_home_is_refused(self):
        r, genv, _, _ = self.run_step('Can this Mac run a fresh setup?', {}, location='External', mount='/Volumes/X')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('needs the Mac\'s internal disk', r.stdout + r.stderr)
        self.assertNotIn('FRESH_MAC_DATA_HOME', genv)

    def test_the_run_step_uses_the_gate_paths_not_the_media_disk(self):
        run = step_script('Set up the Wizard like a new Mac and check it')
        self.assertNotIn('SNAPSHOT_DIR=', run, 'SNAPSHOT_DIR comes from the gate step (internal disk)')
        self.assertNotIn('fresh-mac-snapshot', run)
        src = (ROOT / 'next/mac/tools/fresh-mac-check.sh').read_text()
        self.assertIn('AS=${FRESH_MAC_DATA_HOME:-', src, 'the check script reads the data home from the env')

    def test_cleanup_removes_the_data_home_and_keeps_the_saved_mac(self):
        r, _, acct, tmp = self.run_step('Can this Mac run a fresh setup?', {})
        self.assertEqual(r.returncode, 0, r.stderr)
        home = acct / 'WizardCI/fresh-mac/home'; snap = acct / 'WizardCI/fresh-mac/snapshot/disk-1'
        (home / 'os').mkdir(parents=True); (home / 'os/disk.img').write_bytes(b'x' * 1024)
        snap.mkdir(parents=True); (snap / 'ready').touch()
        r, _, _, tmp2 = self.run_step('Give the internal disk its space back', {
            'FRESH_MAC_DATA_HOME': str(home), 'SNAPSHOT_DIR': str(snap.parent), 'FREE_BEFORE': '65'})
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(home.exists(), 'the run\'s WizardOS disk is gone')
        self.assertTrue((snap / 'ready').exists(), 'the saved installed Mac stays')
        calls = (tmp2 / 'calls.log').read_text()
        self.assertIn('/media/home/Applications/WizardOS.app/', calls, 'stops only the check\'s own app')
        self.assertNotIn('pkill -x', calls)
        self.assertIn('65 GB free before the run', (tmp2 / 'summary').read_text())

    def test_cleanup_runs_after_any_ending(self):
        text = FRESH.read_text()
        m = re.search(r"- name: Give the internal disk its space back\n\s+if: (.*)", text)
        self.assertTrue(m)
        self.assertIn('always()', m.group(1))
        self.assertLess(text.index('name: Publish the evidence'), text.index('name: Give the internal disk'))


if __name__ == '__main__':
    unittest.main()
