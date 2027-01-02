#!/usr/bin/env python3
"""disk-plan.py: when a WizardOS disk for Mac may be built incrementally from the previous disk."""
import datetime
import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
ROOT = GUEST.parents[1]
spec = importlib.util.spec_from_file_location('disk_plan', GUEST / 'disk-plan.py')
dp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dp)
TODAY = datetime.date(2026, 12, 9)
HASH = dp.base_hash()


def prev(**build):
    b = {'mode': 'full', 'baseInputs': HASH, 'fullBuildAt': '2026-12-08', 'chain': 0}
    b.update(build)
    return {'version': '0.6.12', 'wizardosRelease': '0.3.727', 'build': b}


class Decide(unittest.TestCase):
    def test_auto_is_incremental_only_when_everything_matches(self):
        self.assertEqual(dp.decide('auto', prev(), '0.3.728', HASH, TODAY)[0], 'incremental')
        self.assertEqual(dp.decide('auto', prev(), '0.3.727', HASH, TODAY)[0], 'incremental')

    def test_auto_falls_back_to_full(self):
        cases = [(None, '0.3.728'), (prev(baseInputs='other'), '0.3.728'), (prev(fullBuildAt='2026-12-01'), '0.3.728'),
                 (prev(chain=dp.MAX_CHAIN), '0.3.728'), ({'version': '0.6.11', 'wizardosRelease': '0.3.727'}, '0.3.728'),
                 (prev(), ''), (prev(), '0.3.700'), ({**prev(), 'wizardosRelease': ''}, '0.3.728')]
        for p, stable in cases:
            self.assertEqual(dp.decide('auto', p, stable, HASH, TODAY)[0], 'full', (p, stable))

    def test_full_is_always_full_and_forced_incremental_refuses_only_the_impossible(self):
        self.assertEqual(dp.decide('full', prev(), '0.3.728', HASH, TODAY)[0], 'full')
        mode, why = dp.decide('incremental', prev(baseInputs='other'), '0.3.728', HASH, TODAY)
        self.assertEqual(mode, 'incremental')
        self.assertIn('forced', why[0])
        for p, stable in ((None, '0.3.728'), (prev(), ''), (prev(), '0.3.700')):
            with self.assertRaises(SystemExit):
                dp.decide('incremental', p, stable, HASH, TODAY)


class Target(unittest.TestCase):
    """A promotion candidate (os-image.yml input wizardos) is built for its own release, never an older one."""

    def run_plan(self, target, stable='0.3.728'):
        import argparse
        import contextlib
        import io
        import json
        from unittest import mock
        feed = json.dumps(prev()).encode()

        def get(url, timeout=60):
            return stable.encode() if url == dp.STABLE_URL else feed
        out = io.StringIO()
        with mock.patch.object(dp, 'get', side_effect=get), mock.patch.dict('os.environ', {'GITHUB_OUTPUT': ''}), \
                contextlib.redirect_stdout(out):
            dp.plan(argparse.Namespace(mode='auto', from_feed='', target=target))
        text = out.getvalue()
        return json.loads(text[text.index('{'):]), text

    def test_the_target_replaces_stable(self):
        got, text = self.run_plan('0.3.730')
        self.assertEqual(got['target'], '0.3.730')
        self.assertIn('Promotion candidate: building for WizardOS 0.3.730 (stable 0.3.728)', text)
        got, _ = self.run_plan('')
        self.assertEqual(got['target'], '0.3.728')

    def test_an_older_or_odd_target_is_refused(self):
        for target in ('0.3.700', 'latest', '0.3'):
            with self.assertRaises(SystemExit):
                self.run_plan(target)
        with self.assertRaises(SystemExit):
            self.run_plan('0.3.730', stable='<html>')


class Inputs(unittest.TestCase):
    def test_injected_files_are_the_code_only_update(self):
        names = dp.inject_list()
        self.assertIn('opt/wizard/bin/wizard-update-to', names)
        self.assertIn('opt/wizard/bin/wizard-apps', names)
        self.assertNotIn('opt/wizard/bin/wizard-provision', names)

    def test_the_base_hash_ignores_code_only_files_and_sees_the_rest(self):
        self.assertRegex(HASH, r'^[0-9a-f]{64}$')
        out = subprocess.run([sys.executable, str(GUEST / 'disk-plan.py'), 'base-hash'], capture_output=True, text=True)
        self.assertEqual(out.stdout.strip(), HASH)

    def test_the_inject_never_mkdirs_an_existing_directory(self):
        # ext2fs_mkdir writes the inode and block before it finds the name taken: a mkdir of an existing directory
        # leaves a stray directory inode on a free block, which the next write reuses (0.6.17 incremental, fsck).
        build = (GUEST / 'build-image.sh').read_text()
        step = build.split('if [ "$STEP" = incremental ]; then', 1)[1].split('== 2. update in a VM', 1)[0]
        mkdirs = [l for l in step.splitlines() if 'mkdir ' in l and 'echo' in l]
        self.assertEqual(mkdirs, ['    made="$made$p "; isdir "$p" || echo "mkdir $p"'])

    def test_the_build_writes_the_record_the_next_plan_reads(self):
        build = (GUEST / 'build-image.sh').read_text()
        self.assertIn('"baseInputs": e["BASE_INPUTS"]', build)
        self.assertIn('disk-plan.py" fetch "$FROM_FEED" | xz -T0 -dc', build)
        self.assertIn('feed["build"] = manifest["build"]', (GUEST / 'split-release.sh').read_text())
        wf = (ROOT / '.github/workflows/os-image.yml').read_text()
        self.assertIn('options: [auto, full, incremental]', wf)
        self.assertIn('bash next/guest/build-image.sh incremental', wf)
        # The boot test and the release check stay on every path.
        self.assertIn('bash next/guest/os-boot-test.sh', wf)
        self.assertIn("Refuse a disk that is not today's WizardOS", wf)

    def test_the_update_script_restores_wizard_provision_and_strips_identity(self):
        s = (GUEST / 'provision-update.sh').read_text()
        self.assertIn('/opt/wizard/bin/wizard-update-to "$TARGET_RELEASE"', s)
        self.assertIn('wizard-apps factory', s)
        self.assertIn('restore_provision ||', s)
        self.assertIn('truncate -s 0 /etc/machine-id', s)
        self.assertIn('rm -f /var/lib/tailscale/tailscaled.state', s)
        self.assertIn('echo PROVISION_OK', s)


class Store(unittest.TestCase):
    """2 Jan 2027: 14 disk builds failed on `drift` because the stock store still carried an older cut's apps."""
    RELEASE = {'default_apps': {'shell': {'app': 'wizard-ux', 'commit': 'f' * 40},
                                'files': {'app': 'files', 'commit': '6' * 40}, 'none': None}}

    def wait(self, *stores, target='0.3.1062'):
        import contextlib
        import io
        import json
        from unittest import mock
        answers = iter(stores)
        now = [0.0]

        def get(url, timeout=60):
            if url != dp.STORE_URL:
                self.assertTrue(url.endswith('/releases/0.3.1062.json'), url)
                return json.dumps(self.RELEASE).encode()
            version, ux = next(answers, stores[-1])
            return json.dumps({'release': {'version': version}, 'included': [
                {'id': 'wizard-ux', 'commit': ux * 40}, {'id': 'files', 'commit': '6' * 40}]}).encode()
        with mock.patch.object(dp, 'get', side_effect=get), mock.patch.object(dp.time, 'time', lambda: now[0]), \
                mock.patch.object(dp.time, 'sleep', lambda s: now.__setitem__(0, now[0] + s)), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            dp.wait_store(target)
        return now[0]

    def test_it_waits_until_the_store_carries_the_release(self):
        self.assertEqual(self.wait(('0.3.1062', 'f')), 0)
        self.assertEqual(self.wait(('0.3.1053', '3'), ('0.3.1053', '3'), ('0.3.1062', 'f')), 40)
        # Same app commits under another release number (only the App Manager moved) is the same store.
        self.assertEqual(self.wait(('0.3.1061', 'f')), 0)

    def test_a_store_that_never_catches_up_or_moved_on_is_refused_by_name(self):
        with self.assertRaisesRegex(SystemExit, 'wizard-ux: the store has 3+, the release f+'):
            self.wait(('0.3.1053', '3'))
        with self.assertRaisesRegex(SystemExit, 'already moved to a newer release'):
            self.wait(('0.3.1063', '4'))
        with self.assertRaises(SystemExit):
            self.wait(('0.3.1062', 'f'), target='latest')

    def test_incremental_builds_wait_before_the_build_mac_and_still_refuse_drift(self):
        wf = (ROOT / '.github/workflows/os-image.yml').read_text()
        plan_job = wf.split('  plan:\n', 1)[1].split('\n  relay:\n', 1)[0]
        self.assertIn('disk-plan.py wait-store --target "$TARGET"', plan_job)
        self.assertIn('st.get("receipt") in (None, "pinned")', (GUEST / 'provision-update.sh').read_text())

    def test_a_refused_update_prints_why_an_app_did_not_move(self):
        import re
        import subprocess
        import tempfile
        s = (GUEST / 'provision-update.sh').read_text()
        self.assertIn('{ install_why; fail "the update to $TARGET_RELEASE did not land"; }', s)
        self.assertNotIn('updates --log', s)   # wam has no such option: the evidence stayed empty
        fn = re.search(r'^install_why\(\) \{\n.*?^\}\n', s, re.S | re.M).group(0)
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'install-outcome.json').write_text('{"degraded": ["wizard-claude: update failed: because"]}')
            out = subprocess.run(['bash', '-uc', f'docker() {{ echo "ERROR from runtipi"; }}\n{fn}install_why {d}'],
                                 capture_output=True, text=True).stdout
        self.assertIn('wizard-claude: update failed: because', out)
        self.assertIn('ERROR from runtipi', out)


if __name__ == '__main__':
    unittest.main()
