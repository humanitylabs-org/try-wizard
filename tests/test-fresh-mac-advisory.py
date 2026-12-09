#!/usr/bin/env python3
"""Quick checks gate merges; the full fresh-Mac run is advisory and daily (James, 9 Dec 2026, try-wizard#387).

- fresh-mac.yml runs once a day on the newest tester build and on demand, and its commit status is named
  "Fresh Mac check (advisory)" (information only, never the old gate name).
- A FAIL on the newest tester build opens one bug, and the same failure the next day comments on that bug instead of
  opening another; BLOCKED and TEST-FAULT are never filed (fresh-mac-file-bug.py, run here with a fake gh).
- release.yml dispatched on a branch runs as a check (build and launch tests, nothing signed or published), so
  next/mac/tools/quick-check.sh can run the quick checks on any same-repo branch.
- The rule that a setup change updates the test in the same PR is written down (AGENTS.md, FRESH-MAC.md).
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FRESH = ROOT / '.github/workflows/fresh-mac.yml'
RELEASE = ROOT / '.github/workflows/release.yml'
FILE_BUG = ROOT / 'next/mac/tools/fresh-mac-file-bug.py'


def yaml_text(path):
    return '\n'.join(line for line in path.read_text().splitlines() if not line.lstrip().startswith('#'))


def jobs(text):
    body = text.split('\njobs:\n', 1)[1]
    parts = re.split(r'(?m)^  ([A-Za-z0-9_-]+):\s*$', body)
    return dict(zip(parts[1::2], parts[2::2]))


FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
state = os.environ['FAKE_GH_STATE']
d = json.load(open(state)) if os.path.exists(state) else {'issues': [], 'comments': []}
a = sys.argv[1:]
def opt(name):
    return a[a.index(name) + 1]
if a[:2] == ['issue', 'list']:
    print(json.dumps([i for i in d['issues'] if i['state'] == 'open']))
elif a[:2] == ['issue', 'create']:
    n = 500 + len(d['issues'])
    d['issues'].append({'number': n, 'title': opt('--title'), 'body': opt('--body'), 'state': 'open',
                        'labels': [opt('--label')]})
    print(f'https://github.com/x/y/issues/{n}')
elif a[:2] == ['issue', 'comment']:
    d['comments'].append({'number': int(a[2]), 'body': opt('--body')})
json.dump(d, open(state, 'w'))
'''


class FreshMacAdvisory(unittest.TestCase):
    def test_daily_and_dispatch_on_the_newest_tester_build(self):
        text = yaml_text(FRESH)
        on = text.split('\non:\n', 1)[1].split('\nrun-name:', 1)[0]
        self.assertRegex(on, r"(?m)^  schedule:\n    - cron: '\d+ \d+ \* \* \*'")
        self.assertRegex(on, r'(?m)^      pr:$')
        self.assertRegex(on, r'(?m)^      dmg_url:$')
        cand = jobs(text)['candidate']
        self.assertIn('mac-beta/appcast.xml', cand, 'no pr / dmg_url picks the newest tester DMG')
        self.assertIn('tester=true', cand)

    def test_the_status_is_advisory_and_never_the_gate_name(self):
        text = yaml_text(FRESH)
        report = jobs(text)['report']
        self.assertIn('context="Fresh Mac check (advisory)"', report)
        self.assertNotIn('context="Fresh Mac check" ', report)
        self.assertNotRegex(text, r'context="Fresh Mac check"(\s|$)')

    def test_a_failing_tester_run_files_a_bug_from_a_hosted_runner(self):
        fb = jobs(yaml_text(FRESH))['file-bug']
        self.assertIn('runs-on: ubuntu-latest', fb)
        self.assertIn("needs.candidate.outputs.tester == 'true'", fb)
        self.assertIn("needs.check.outputs.verdict == 'FAIL'", fb)
        self.assertIn('issues: write', fb)
        self.assertIn('fresh-mac-file-bug.py', fb)
        self.assertIn('verdict=', jobs(yaml_text(FRESH))['check'])

    def run_file_bug(self, tmp, results, *extra):
        ev = Path(tmp) / 'ev'
        ev.mkdir(exist_ok=True)
        (ev / 'results.json').write_text(json.dumps(results))
        (ev / 'fresh-mac-check.log').write_text('== name\n  /api/name answered HTTP 502 (try 1)\n')
        (ev / '4-name-failure.png').write_bytes(b'png')
        gh = Path(tmp) / 'gh'
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        env = dict(os.environ, FMC_GH=str(gh), FAKE_GH_STATE=str(Path(tmp) / 'state.json'))
        r = subprocess.run([sys.executable, str(FILE_BUG), str(ev), '--repo', 'x/y', '--build',
                            'tester build 0.8.75 (386)', '--run-url', 'https://run/1', *extra],
                           capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        state = Path(env['FAKE_GH_STATE'])
        return json.loads(state.read_text()) if state.exists() else {'issues': [], 'comments': []}

    def results(self, verdict, failed):
        return {'verdict': verdict, 'failed': failed, 'product_failed': failed if verdict == 'FAIL' else [],
                'minutes': 12.5, 'start': 'from the saved installed Mac',
                'steps': [{'step': s, 'verdict': 'FAIL', 'detail': f'{s} broke'} for s in failed]}

    def test_one_bug_per_failure_then_comments(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = self.run_file_bug(tmp, self.results('FAIL', ['name']))
            self.assertEqual(len(d['issues']), 1)
            bug = d['issues'][0]
            self.assertEqual(bug['labels'], ['bug'])
            self.assertIn('name', bug['title'])
            self.assertIn('name broke', bug['body'])
            self.assertIn('4-name-failure.png', bug['body'])
            self.assertIn('https://run/1', bug['body'])
            self.assertIn('/api/name answered HTTP 502', bug['body'])
            # The next day, same failure: a comment on that bug, no second bug.
            d = self.run_file_bug(tmp, self.results('FAIL', ['name']))
            self.assertEqual(len(d['issues']), 1)
            self.assertEqual([c['number'] for c in d['comments']], [bug['number']])
            self.assertIn('Still failing', d['comments'][0]['body'])
            # A different failure is its own bug.
            d = self.run_file_bug(tmp, self.results('FAIL', ['store']))
            self.assertEqual(len(d['issues']), 2)

    def test_blocked_and_test_fault_are_never_filed(self):
        for verdict in ('BLOCKED', 'TEST-FAULT', 'PASS'):
            with self.subTest(verdict=verdict), tempfile.TemporaryDirectory() as tmp:
                d = self.run_file_bug(tmp, self.results(verdict, ['brain']))
                self.assertEqual(d['issues'], [])
                self.assertEqual(d['comments'], [])

    def test_missing_evidence_is_a_test_fault_never_a_bug(self):
        # The check died before results.json: the workflow says TEST-FAULT and file-bug files nothing.
        check = jobs(yaml_text(FRESH))['check']
        self.assertIn('|| echo TEST-FAULT)', check)
        self.assertNotIn('|| echo FAIL)', check)
        with tempfile.TemporaryDirectory() as tmp:
            ev = Path(tmp) / 'ev'
            ev.mkdir()
            gh = Path(tmp) / 'gh'
            gh.write_text(FAKE_GH)
            gh.chmod(0o755)
            env = dict(os.environ, FMC_GH=str(gh), FAKE_GH_STATE=str(Path(tmp) / 'state.json'))
            r = subprocess.run([sys.executable, str(FILE_BUG), str(ev), '--repo', 'x/y'], capture_output=True,
                               text=True, env=env)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('nothing to file', r.stdout)
            self.assertFalse(Path(env['FAKE_GH_STATE']).exists())

    def run_finish(self, rows):
        # The verdict code of fresh-mac-check.sh's finish(), run on the result lines a check wrote.
        src = (ROOT / 'next/mac/tools/fresh-mac-check.sh').read_text()
        code = src.split('finish() {', 1)[1].split("<<'PY'\n", 1)[1].split('\nPY\n', 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            res = Path(tmp) / 'results.jsonl'
            res.write_text(''.join(json.dumps({'step': s, 'verdict': v, 'detail': ''}) + '\n' for s, v in rows))
            r = subprocess.run([sys.executable, '-c', code, str(res), tmp, ',brain,phone,', '0'],
                               capture_output=True, text=True)
            return r.returncode, json.loads((Path(tmp) / 'results.json').read_text())

    def test_steps_that_never_ran_are_not_product_failures(self):
        # A test-side stop early on (the window's QA hook never answered) leaves the rest NOT RUN: TEST-FAULT, not FAIL.
        rc, out = self.run_finish([('install', 'PASS'), ('boot', 'TEST-FAULT')])
        self.assertEqual((rc, out['verdict'], out['product_failed']), (3, 'TEST-FAULT', []))
        # A real failure names only itself, so the daily bug's title and marker stay the same from day to day.
        rc, out = self.run_finish([('install', 'PASS'), ('boot', 'PASS'), ('guest', 'FAIL')])
        self.assertEqual((rc, out['verdict'], out['product_failed']), (1, 'FAIL', ['guest']))
        # No brain key: BLOCKED steps, nothing else wrong.
        rows = [(s, 'PASS') for s in ('install', 'boot', 'guest', 'name', 'phone', 'store', 'install-app', 'messenger')]
        rc, out = self.run_finish(rows + [('brain', 'BLOCKED'), ('chat', 'BLOCKED')])
        self.assertEqual((rc, out['verdict']), (2, 'BLOCKED'))
        # The script stopped with no step to blame: the test ended early.
        rc, out = self.run_finish([('install', 'PASS')])
        self.assertEqual((rc, out['verdict'], out['product_failed']), (3, 'TEST-FAULT', []))
        # And the bug built from a FAIL lists only the failed step, not the steps after it.
        with tempfile.TemporaryDirectory() as tmp:
            res = dict(self.results('FAIL', ['guest']), failed=['guest', 'name', 'chat'])
            res['steps'] += [{'step': 'name', 'verdict': 'NOT RUN', 'detail': ''}]
            bug = self.run_file_bug(tmp, res)['issues'][0]
            self.assertIn('Fresh Mac (daily check): guest fails', bug['title'])
            self.assertIn('failed=guest -->', bug['body'])

    def test_a_branch_dispatch_of_the_mac_release_is_a_check(self):
        text = RELEASE.read_text()
        settings = text.split('- name: Release settings', 1)[1].split('- name:', 1)[0]
        branch = settings.index('"$GITHUB_REF" != refs/heads/main && "$ON_THALES" != true')
        self.assertLess(branch, settings.index('Mac releases run from main only'))
        self.assertIn('mode=check', settings[branch:settings.index('Mac releases run from main only')])
        # A check signs and publishes nothing: sign needs release/dry-run, publish needs a signature.
        js = jobs(text)
        self.assertIn("needs.build.outputs.mode == 'release' || needs.build.outputs.mode == 'dry-run'", js['sign'])
        self.assertIn("needs.sign.outputs.signed == 'true'", js['publish'])
        self.assertIn("format('check-{0}', github.ref_name)", text)

    def test_quick_check_script_runs_both_workflows_on_the_branch(self):
        qc = (ROOT / 'next/mac/tools/quick-check.sh').read_text()
        self.assertIn('gh workflow run ci.yml -R "$REPO" --ref "$BR"', qc)
        self.assertIn('gh workflow run release.yml -R "$REPO" --ref "$BR"', qc)
        r = subprocess.run(['bash', '-n', str(ROOT / 'next/mac/tools/quick-check.sh')], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_the_same_pr_rule_is_written_down(self):
        self.assertIn('next/mac/tools/FRESH-MAC.md', (ROOT / 'AGENTS.md').read_text())
        self.assertIn('updates this test in the same pull request', (ROOT / 'next/mac/tools/FRESH-MAC.md').read_text())


if __name__ == '__main__':
    unittest.main()
