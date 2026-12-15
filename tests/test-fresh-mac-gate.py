#!/usr/bin/env python3
"""A red Fresh Mac check blocks a Mac release once the check has passed (try-wizard#425).

fresh-mac-gate.py runs here against a fake `gh`: not armed (never passed) lets publish go on and says so; armed, it
starts the check on the release PR's build and only a PASS lets publish go on; a failed run, no verdict in time or no
release PR blocks. release.yml wires it in front of publish for real releases only.
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GATE = ROOT / 'next/mac/tools/fresh-mac-gate.py'
RELEASE = ROOT / '.github/workflows/release.yml'
# A real release publishes only after the gate passed; it is skipped only by a person's skip_fresh_mac or off releases.
SKIP_GATE_CLAUSE = ("(needs.fresh-mac-gate.result == 'success' || (needs.fresh-mac-gate.result == 'skipped' "
                    "&& (inputs.skip_fresh_mac || needs.build.outputs.mode != 'release')))")

FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
log = os.environ['FAKE_LOG']
open(log, 'a').write(json.dumps(a) + '\n')
if a[:2] == ['run', 'list']:
    if '--status' in a:
        print(json.dumps([{"databaseId": 1}] if os.environ.get('FAKE_ARMED') else []))
    else:
        started = any('"workflow"' in l for l in open(log))
        runs = [{"databaseId": 9, "displayTitle": "Fresh Mac check · PR #7 release-42", "status": "completed",
                 "conclusion": os.environ['FAKE_CONCLUSION'], "url": "https://x/runs/9"}] if started else []
        if os.environ.get('FAKE_NEVER_ENDS') and runs:
            runs[0]['status'] = 'in_progress'
        print(json.dumps(runs))
elif a[0] == 'api':
    print(json.dumps([{"number": 7, "merged_at": "2026-12-15T00:00:00Z"}] if os.environ.get('FAKE_PR') else []))
elif a[:2] == ['workflow', 'run']:
    pass
else:
    sys.exit(3)
'''


class Gate(unittest.TestCase):
    def gate(self, armed=False, conclusion='success', pr=True, never_ends=False):
        tmp = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(['rm', '-rf', tmp]))
        gh = Path(tmp) / 'gh'
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        summary, log = Path(tmp) / 'summary', Path(tmp) / 'log'
        env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', FAKE_LOG=str(log), FAKE_CONCLUSION=conclusion,
                   FAKE_ARMED='1' if armed else '', FAKE_PR='1' if pr else '', FAKE_NEVER_ENDS='1' if never_ends else '',
                   GITHUB_RUN_ID='42', GITHUB_REPOSITORY='humanitylabs-org/try-wizard', GITHUB_STEP_SUMMARY=str(summary),
                   FRESH_MAC_GATE_WAIT='2', FRESH_MAC_GATE_POLL='1')
        r = subprocess.run(['python3', str(GATE), 'abc123'], env=env, capture_output=True, text=True, timeout=60)
        calls = [json.loads(l) for l in log.read_text().splitlines()] if log.exists() else []
        return r, calls, summary.read_text() if summary.exists() else ''

    def test_not_armed_until_the_check_has_passed_once(self):
        r, calls, summary = self.gate(armed=False)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('not armed yet', summary)
        self.assertFalse([c for c in calls if c[:2] == ['workflow', 'run']], 'nothing started while not armed')
        armed_query = next(c for c in calls if '--status' in c)
        self.assertEqual(armed_query[armed_query.index('--branch') + 1], 'main')

    def test_armed_a_pass_lets_publish_go_on(self):
        r, calls, summary = self.gate(armed=True, conclusion='success')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        start = next(c for c in calls if c[:2] == ['workflow', 'run'])
        self.assertIn('fresh-mac.yml', start)
        self.assertIn('pr=7', start)
        self.assertIn('request_id=release-42', start)
        self.assertIn('PASS', summary)

    def test_armed_a_red_run_blocks_publish(self):
        r, _, summary = self.gate(armed=True, conclusion='failure')
        self.assertEqual(r.returncode, 1)
        self.assertIn('Publish is blocked', summary)

    def test_armed_no_verdict_in_time_blocks(self):
        r, _, summary = self.gate(armed=True, never_ends=True)
        self.assertEqual(r.returncode, 1)
        self.assertIn('no verdict', summary)

    def test_armed_no_release_pr_blocks(self):
        r, _, summary = self.gate(armed=True, pr=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn('no pull request', summary)

    def test_release_yml_puts_it_in_front_of_publish(self):
        text = RELEASE.read_text()
        job = text[text.index('\n  fresh-mac-gate:'):text.index('\n  publish:')]
        self.assertIn("if: needs.build.outputs.mode == 'release' && !inputs.skip_fresh_mac", job)
        self.assertIn('runs-on: ubuntu-latest', job)
        self.assertIn('actions: write', job)
        self.assertIn('python3 next/mac/tools/fresh-mac-gate.py "$GITHUB_SHA"', job)
        publish = text[text.index('\n  publish:'):text.index('\n    runs-on:', text.index('\n  publish:'))]
        self.assertIn('needs: [build, sign, upgrade-test, launch-test, fresh-mac-gate]', publish)
        self.assertIn(SKIP_GATE_CLAUSE, publish)


if __name__ == '__main__':
    unittest.main()
