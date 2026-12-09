#!/usr/bin/env python3
"""Every workflow runs on GitHub-hosted runners: the wizard-os#680 security review needs the self-hosted runners
(the team Mac and the forum box) unregistered before the real Sparkle key goes into GitHub (try-wizard#113).

One exception, decided by James on try-wizard#266 (4 Dec 2026, option B): the WizardOS disk for Mac boots a real VM, which
GitHub's Mac runners cannot do, so os-image.yml's build job runs on the Thales runner registered for this repo (labels
self-hosted, macOS, ARM64, thales, try-wizard). That job only ever runs main: the workflow has no pull_request or push
trigger, the job is gated on refs/heads/main, and it holds no environment and no secret (publishing happens on a
GitHub-hosted runner).

A second exception, Miguel 6 Dec 2026 (try-wizard#306, agreed with James there): fresh-mac.yml's check job sets up a
built Wizard.app on Thales like a new Mac. It runs once a day on the newest tester build and by dispatch (James, 9 Dec
2026, try-wizard#387: advisory, never a merge gate; the runner's own job hook refuses pull_request events), gated on
refs/heads/main so its steps are reviewed code, holds no environment, checks out without credentials and passes only the
setup brain key to the check script. A PR's code reaches Thales only as the app built on GitHub's Mac runners, and only
for branches of this repository. fresh-guest.yml (the guest half of the same test, try-wizard#379) is the same kind:
dispatch only, main only, no secret."""
import re
import unittest
from pathlib import Path

WORKFLOWS = Path(__file__).resolve().parents[1] / '.github/workflows'
DISK = 'os-image.yml'
FRESH = 'fresh-mac.yml'
FRESH_GUEST = 'fresh-guest.yml'
# The one job in each workflow that may run on Thales.
THALES_JOBS = {DISK: 'build', FRESH: 'check', FRESH_GUEST: 'check'}
THALES = '[self-hosted, macOS, ARM64, thales, try-wizard]'
# Sprint mode (Miguel, 7 Dec; try-wizard#355): release.yml's build and sign jobs may run on the self-hosted Mac only
# through this exact off-by-default Run workflow tick; next/mac/Tests/test_release_workflow.py pins where it appears
# and that every default run stays on macos-15. Nothing else in release.yml may name a self-hosted runner.
SPRINT = 'release.yml'
THALES_RUNNER = """${{ inputs.on_thales && fromJSON('["self-hosted","macOS","ARM64","thales"]') || 'macos-15' }}"""


def yaml_text(path):
    # Comments may explain the history; only the workflow's YAML counts.
    return '\n'.join(line for line in path.read_text().splitlines() if not line.lstrip().startswith('#'))


def jobs(text):
    """{job id: its block} for the top-level `jobs:` map (2-space job ids)."""
    body = text.split('\njobs:\n', 1)[1]
    parts = re.split(r'(?m)^  ([A-Za-z0-9_-]+):\s*$', body)
    return dict(zip(parts[1::2], parts[2::2]))


class NoSelfHostedRunners(unittest.TestCase):
    def test_workflows_exist(self):
        self.assertTrue(list(WORKFLOWS.glob('*.yml')))

    def test_no_workflow_targets_a_self_hosted_runner(self):
        for path in sorted(WORKFLOWS.glob('*.y*ml')):
            text = yaml_text(path)
            with self.subTest(workflow=path.name):
                if path.name in THALES_JOBS:
                    for name, block in jobs(text).items():
                        if name != THALES_JOBS[path.name]:
                            self.assertNotIn('self-hosted', block, name)
                    continue
                if path.name == SPRINT:
                    text = text.replace(f'runs-on: {THALES_RUNNER}', 'runs-on: macos-15')
                    # The tick's own description names the runner it picks.
                    text = re.sub(r'(?m)^(      on_thales:\n        description: ).*$', r'\1x', text)
                self.assertNotIn('self-hosted', text)
                # A runs-on passed through to a reusable workflow must not name a custom runner label either.
                for value in re.findall(r'(?m)^\s*runs-on:\s*(.+)$', text):
                    self.assertNotRegex(value, r'forum|thales|try-wizard|ARM64|X64')

    def test_the_sprint_tick_is_the_only_release_exception(self):
        text = yaml_text(WORKFLOWS / SPRINT)
        for name, block in jobs(text).items():
            if THALES_RUNNER in block:
                self.assertIn(name, ('build', 'sign'))
                self.assertEqual(block.count('self-hosted'), 1, name)

    def test_the_disk_build_is_the_one_main_only_secretless_exception(self):
        text = yaml_text(WORKFLOWS / DISK)
        on = text.split('\non:\n', 1)[1].split('\npermissions:', 1)[0]
        self.assertNotRegex(on, r'(?m)^  (pull_request|pull_request_target|push|workflow_run|issue_comment)\b')
        build = jobs(text)['build']
        self.assertIn(f'runs-on: {THALES}', build)
        self.assertIn("github.ref == 'refs/heads/main'", build.split('runs-on:')[0])
        self.assertNotIn('environment:', build)
        self.assertNotIn('secrets.', build)
        self.assertNotIn('github.token', build)
        self.assertIn('persist-credentials: false', build)

    def test_the_fresh_mac_check_is_dispatch_and_daily_only_main_only_one_secret(self):
        text = yaml_text(WORKFLOWS / FRESH)
        on = text.split('\non:\n', 1)[1].split('\nrun-name:', 1)[0]
        self.assertRegex(on, r'(?m)^  workflow_dispatch:')
        # try-wizard#387: once a day on the newest tester build (a schedule runs main's own workflow, never PR code).
        self.assertRegex(on, r"(?m)^  schedule:\n    - cron: '\d+ \d+ \* \* \*'")
        self.assertNotRegex(on, r'(?m)^  (pull_request|pull_request_target|push|workflow_run|issue_comment)\b')
        all_jobs = jobs(text)
        check = all_jobs['check']
        self.assertIn(f'runs-on: {THALES}', check)
        self.assertIn("github.ref == 'refs/heads/main'", check.split('runs-on:')[0])
        self.assertNotIn('environment:', check)
        self.assertNotIn('github.token', check)
        self.assertIn('persist-credentials: false', check)
        self.assertEqual(re.findall(r'secrets\.([A-Z0-9_]+)', check), ['WIZARD_QA_ANTHROPIC_KEY', 'WIZARD_QA_OPENROUTER_KEY'])
        # Only branches of this repository, never a fork.
        self.assertIn('head.repo.full_name', all_jobs['candidate'])

    def test_the_fresh_guest_check_is_dispatch_only_main_only_secretless(self):
        text = yaml_text(WORKFLOWS / FRESH_GUEST)
        on = text.split('\non:\n', 1)[1].split('\npermissions:', 1)[0]
        self.assertRegex(on, r'(?m)^  workflow_dispatch:')
        self.assertNotRegex(on, r'(?m)^  (pull_request|pull_request_target|push|workflow_run|issue_comment|schedule)\b')
        check = jobs(text)['check']
        self.assertIn(f'runs-on: {THALES}', check)
        self.assertIn("github.ref == 'refs/heads/main'", check.split('runs-on:')[0])
        self.assertNotIn('environment:', check)
        self.assertNotIn('secrets.', check)
        self.assertIn('persist-credentials: false', check)

    def test_the_disk_build_always_stops_its_colima_vm(self):
        # build-image.sh starts colima profile wb and never stops it (Archimedes on try-wizard#266).
        text = yaml_text(WORKFLOWS / DISK)
        self.assertRegex(text, r'(?m)^  COLIMA_PROFILE: wb$')
        steps = re.split(r'(?m)^      - name: ', jobs(text)['build'])
        stop = [s for s in steps if 'colima stop -p "$COLIMA_PROFILE"' in s]
        self.assertEqual(len(stop), 1, 'one step stops the build VM')
        self.assertRegex(stop[0], r'(?m)^        if: always\(\)$', 'it runs on failure and cancel too')
        self.assertIs(steps[-1], stop[0], 'it is the last step')

    def test_self_hosted_fallback_is_gone(self):
        self.assertFalse((WORKFLOWS / 'ci-self-hosted.yml').exists())


if __name__ == '__main__':
    unittest.main()
