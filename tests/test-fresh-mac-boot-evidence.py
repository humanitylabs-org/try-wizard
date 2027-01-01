#!/usr/bin/env python3
"""The fresh-Mac check files its bug and tells a silent window from a broken test (try-wizard#404).

- fresh-mac.yml's check step runs under `bash -e`: a non-zero check used to stop the step before the verdict line, so
  file-bug never ran. Here the step's own script runs under `bash -e` with a fake lockf for exit 1, 2 and 3.
- qa.sh builds the QA poster once and only rebuilds it when its source changes, into a temporary file moved in one
  step; a failed build keeps the working poster and says so (fake xcrun).
- fresh-mac-check.sh, run on Linux with stand-ins for the Mac tools: a window that never answers its QA hook while
  the poster works is a product FAIL with a screen picture, a main-thread sample, the data home and its logs in the
  evidence; a poster that can't be built is TEST-FAULT.
"""
import json
import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FRESH = ROOT / '.github/workflows/fresh-mac.yml'
QA = ROOT / 'next/mac/qa.sh'
CHECK = ROOT / 'next/mac/tools/fresh-mac-check.sh'


def check_step_script():
    text = FRESH.read_text()
    block = text.split('        id: run\n', 1)[1].split('        run: |\n', 1)[1]
    lines = []
    for line in block.splitlines():
        if line.strip() and not line.startswith('          '):
            break
        lines.append(line)
    return textwrap.dedent('\n'.join(lines)) + '\n'


def stub(d, name, body):
    p = Path(d) / name
    p.write_text('#!/bin/bash\n' + body + '\n')
    p.chmod(0o755)


class CheckStepAlwaysSetsTheVerdict(unittest.TestCase):
    def test_verdict_is_written_for_every_exit_code(self):
        script = check_step_script()
        for rc, verdict in ((0, 'PASS'), (1, 'FAIL'), (2, 'BLOCKED'), (3, 'TEST-FAULT')):
            with self.subTest(rc=rc), tempfile.TemporaryDirectory() as tmp:
                bin_ = Path(tmp) / 'bin'
                bin_.mkdir()
                # lockf -k -t 3600 <lock> bash <script> <dmg> <ev>: write the check's results.json, exit like it.
                stub(bin_, 'lockf', f'ev="${{@: -1}}"; mkdir -p "$ev"; echo \'{{"verdict": "{verdict}"}}\' > "$ev/results.json"; '
                                    f'echo "# Fresh Mac check: {verdict}" > "$ev/VERDICT.md"; exit {rc}')
                out, env_file, summary = (Path(tmp) / n for n in ('out', 'env', 'summary'))
                env = dict(os.environ, PATH=f'{bin_}:{os.environ["PATH"]}', GITHUB_OUTPUT=str(out),
                           GITHUB_ENV=str(env_file), GITHUB_STEP_SUMMARY=str(summary), RUNNER_TEMP=tmp,
                           MEDIA=tmp, DMG='x.dmg')
                r = subprocess.run(['bash', '-e', '-c', script], cwd=ROOT, env=env, capture_output=True, text=True)
                self.assertEqual(r.returncode, rc, r.stdout + r.stderr)
                self.assertIn(f'verdict={verdict}', out.read_text())
                self.assertIn('Advisory', summary.read_text())


class QaPosterIsBuiltOnce(unittest.TestCase):
    def run_qa(self, tmp, cmd, fail_build=False):
        bin_ = Path(tmp) / 'bin'
        bin_.mkdir(exist_ok=True)
        # xcrun swiftc -O <src> -o <out>: a poster that records what it was asked to post.
        stub(bin_, 'xcrun', f'echo build >> "{tmp}/builds"; {"echo error: no sdk >&2; exit 1" if fail_build else ""}\n'
                            f'out="${{@: -1}}"; printf \'#!/bin/bash\\necho "$1" >> "{tmp}/posted"\\n\' > "$out"; chmod +x "$out"')
        env = dict(os.environ, PATH=f'{bin_}:{os.environ["PATH"]}', QA_POSTER=f'{tmp}/poster')
        return subprocess.run(['bash', str(QA), cmd], env=env, capture_output=True, text=True)

    def builds(self, tmp):
        p = Path(tmp) / 'builds'
        return len(p.read_text().split()) if p.exists() else 0

    def test_built_once_and_posts(self):
        with tempfile.TemporaryDirectory() as tmp:
            for cmd in ('state', 'choose-this-mac', 'files-folder'):
                r = self.run_qa(tmp, cmd)
                self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.builds(tmp), 1)
            self.assertEqual((Path(tmp) / 'posted').read_text().split(), ['state', 'choose-this-mac', 'files-folder'])
            self.assertEqual(sorted(p.name for p in Path(tmp).iterdir() if 'poster.' in p.name and 'swift' in p.name),
                             ['poster.swift'])

    def test_a_changed_source_rebuilds_and_a_failed_build_keeps_the_poster(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.run_qa(tmp, 'state')
            (Path(tmp) / 'poster.swift').write_text('// older poster source\n')
            r = self.run_qa(tmp, 'reload', fail_build=True)
            self.assertEqual(self.builds(tmp), 2)
            self.assertIn('could not build the QA poster', r.stderr)
            self.assertEqual(r.returncode, 0)
            self.assertEqual((Path(tmp) / 'posted').read_text().split(), ['state', 'reload'])

    def test_no_poster_at_all_is_exit_127(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self.run_qa(tmp, 'state', fail_build=True)
            self.assertEqual(r.returncode, 127)
            self.assertIn('could not build the QA poster', r.stderr)


MAC_STUBS = {
    'sw_vers': 'echo 26.7.1',
    'hdiutil': 'if [ "$1" = attach ]; then printf "/dev/disk9\\t\\t$FAKE/Volumes/WizardOS\\n"; fi',
    'ditto': 'cp -R "$1" "$2"',
    'codesign': 'exit 0',
    'defaults': 'exit 0',
    'open': 'exit 0',
    'pkill': 'exit 0',
    'pgrep': 'case "$*" in *WizardOS.app*) [ -n "$FAKE_APP_RUNNING" ] && echo 4242 && exit 0;; esac; exit 1',
    'screencapture': 'touch "${@: -1}"',
    'sample': ('while [ $# -gt 0 ]; do [ "$1" = -file ] && { if [ -n "$FAKE_SAMPLE" ]; then cp "$FAKE_SAMPLE" "$2"; '
               'else echo "Call graph: main thread" > "$2"; fi; }; shift; done'),
    'diskutil': '[ -n "$FAKE_DISKUTIL" ] && printf "%s\\n" "$FAKE_DISKUTIL"',
    'dscl': 'echo "NFSHomeDirectory: /Users/runner"',
    'curl': 'exit 7',
}


EXTERNAL = '   Volume Name:               Media\n   Protocol:                  USB\n   Device Location:           External\n   Removable Media:           Fixed'
INTERNAL = '   Volume Name:               Data\n   Protocol:                  Apple Fabric\n   Device Location:           Internal\n   Removable Media:           Fixed'
# Trimmed from support/1-boot-timeout-sample.txt of run 48690228228 (WizardOS 0.8.77, build 388).
STUCK_IN_MKDIR = """Analysis of sampling Wizard (pid 4242) every 1 millisecond
Call graph:
    3896 Thread_48198106   DispatchQueue_1: com.apple.main-thread  (serial)
    + 3896 start  (in dyld) + 7184  [0x187669d54]
    +   3896 AppDelegate.applicationDidFinishLaunching(_:)  (in Wizard) + 2040  [0x100500944]
    +     3896 WizardUpdater.watchOSUpdates()  (in Wizard) + 272  [0x1004c18dc]
    +       3896 WizardUpdater.writeActivity()  (in Wizard) + 596  [0x1004c1cdc]
    +         3896 _mkpath  (in libsystem_c.dylib) + 100  [0x1878df6f0]
    +           3896 mkdirat  (in libsystem_kernel.dylib) + 8  [0x187a037ac]
    3896 Thread_48198179: com.apple.NSEventThread
    + 3896 thread_start  (in libsystem_pthread.dylib) + 8  [0x187a3ec1c]
    +   3896 mach_msg2_trap  (in libsystem_kernel.dylib) + 8  [0x187a00c34]
"""


class SilentWindowIsDiagnosed(unittest.TestCase):
    def run_check(self, tmp, fail_build=False, app_running=True, sample=None, disk=None):
        tmp = Path(tmp)
        extra = {}
        if sample is not None:
            (tmp / 'sample.txt').write_text(sample)
            extra = dict(FAKE_SAMPLE=str(tmp / 'sample.txt'), QA_SILENT='1', QA_TIMEOUT='12')
        if disk is not None:
            extra['FAKE_DISKUTIL'] = disk
        bin_ = tmp / 'bin'
        bin_.mkdir()
        for name, body in MAC_STUBS.items():
            stub(bin_, name, body)
        # The poster builds and posts, but the app never writes /tmp/wizard-mvp-qa-state.json (a silent window).
        stub(bin_, 'xcrun', ('exit 1' if fail_build else
                             'out="${@: -1}"; printf \'#!/bin/bash\\nexit 0\\n\' > "$out"; chmod +x "$out"'))
        (tmp / 'Volumes/WizardOS/.WizardOS.app/Contents').mkdir(parents=True)
        home = tmp / 'home'
        home.mkdir()
        env = dict(os.environ, PATH=f'{bin_}:{os.environ["PATH"]}', HOME=str(home), FAKE=str(tmp),
                   QA_POSTER=str(tmp / 'poster'), QA_TIMEOUT='4', FEED_URL='http://127.0.0.1:9/none.json',
                   FAKE_APP_RUNNING='1' if app_running else '')
        env.update(extra)
        ev = tmp / 'ev'
        r = subprocess.run(['bash', str(CHECK), str(tmp / 'x.dmg'), str(ev)], env=env, capture_output=True,
                           text=True, timeout=120)
        return r, ev

    def test_a_silent_window_is_a_product_fail_with_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, ev = self.run_check(tmp)
            res = json.loads((ev / 'results.json').read_text())
            boot = next(s for s in res['steps'] if s['step'] == 'boot')
            self.assertEqual((r.returncode, res['verdict'], boot['verdict']), (1, 'FAIL', 'FAIL'), r.stdout + r.stderr)
            self.assertIn('the window never answered', boot['detail'])
            self.assertTrue((ev / '1-boot-timeout-screen.png').exists())
            self.assertIn('main thread', (ev / 'support/1-boot-timeout-sample.txt').read_text())
            diag = (ev / 'support/1-boot-timeout-diagnose.txt').read_text()
            self.assertIn('poster runs: yes', diag)
            self.assertIn('app pid: 4242', diag)
            self.assertTrue((ev / 'support/data-home.txt').exists())
            self.assertTrue((ev / 'support/host.log.tail').read_text().strip())

    def test_the_app_quitting_is_named(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, ev = self.run_check(tmp, app_running=False)
            boot = next(s for s in json.loads((ev / 'results.json').read_text())['steps'] if s['step'] == 'boot')
            self.assertEqual(boot['verdict'], 'FAIL')
            self.assertIn('the app quit during first launch', boot['detail'])

    def test_no_poster_is_a_test_fault(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, ev = self.run_check(tmp, fail_build=True)
            res = json.loads((ev / 'results.json').read_text())
            self.assertEqual((r.returncode, res['verdict']), (3, 'TEST-FAULT'), r.stdout + r.stderr)

    def boot(self, ev):
        return next(s for s in json.loads((ev / 'results.json').read_text())['steps'] if s['step'] == 'boot')

    def test_main_thread_held_in_mkdir_on_an_external_disk_is_blocked(self):
        # Run 48690228228 on Thales: 40 minutes in mkdirat behind macOS's removable-volume prompt; never a WizardOS bug.
        with tempfile.TemporaryDirectory() as tmp:
            r, ev = self.run_check(tmp, sample=STUCK_IN_MKDIR, disk=EXTERNAL)
            res = json.loads((ev / 'results.json').read_text())
            self.assertEqual((r.returncode, res['verdict'], self.boot(ev)['verdict']), (2, 'BLOCKED', 'BLOCKED'),
                             r.stdout + r.stderr)
            self.assertIn('macOS is waiting for permission', self.boot(ev)['detail'])
            self.assertIn('mkdirat', self.boot(ev)['detail'])
            self.assertEqual(res['product_failed'], [])
            self.assertFalse((ev / 'support/1-boot-timeout-sample.txt').exists(), 'it waited out the whole boot budget')
            diag = (ev / 'support/1-silent-60s-diagnose.txt').read_text()
            self.assertRegex(diag, r'Device Location: +External')

    def test_the_same_hang_on_the_internal_disk_is_a_product_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, ev = self.run_check(tmp, sample=STUCK_IN_MKDIR, disk=INTERNAL)
            self.assertEqual((r.returncode, self.boot(ev)['verdict']), (1, 'FAIL'), r.stdout + r.stderr)
            self.assertIn('the window never answered', self.boot(ev)['detail'])

    def test_a_main_thread_waiting_elsewhere_on_an_external_disk_is_a_product_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, ev = self.run_check(tmp, sample=STUCK_IN_MKDIR.replace('mkdirat', 'mach_msg2_trap'), disk=EXTERNAL)
            self.assertEqual((r.returncode, self.boot(ev)['verdict']), (1, 'FAIL'), r.stdout + r.stderr)

    def test_health_gets_the_rest_of_the_boot_budget(self):
        src = CHECK.read_text()
        self.assertNotIn('fmw_until 120 3 sh -c', src)
        self.assertRegex(src, re.escape('fmw_until "$HEALTH_LEFT" 5 sh -c'))

    def test_every_launch_clears_the_previous_state_file(self):
        # A relaunch (launch_window 9) must not read the earlier launch's state as "the window answered".
        src = CHECK.read_text()
        body = src[src.index('launch_window() {'):]
        body = body[:body.index('\n}\n')]
        self.assertLess(body.index('rm -f /tmp/wizard-mvp-qa-state.json'), body.index('open "$APP"'))


WAKING = 'False | Waking up your Wizard… | Starting WizardOS. If macOS asks about a folder, click Allow. | '
SHARED = 'False | Choose your shared folder | Documents, images and audio you save.\n\nFolder: ~/Wizard | '
WELCOME = 'False | Welcome to WizardOS | Your own Wizard. | '
UP = 'True | Waking up your Wizard… |  | http://127.0.0.1:48030/'


class OnlyARealPromptIsAnswered(unittest.TestCase):
    """files-folder restarts an installed WizardOS, so answering the boot line (or a relaunch) looped (try-wizard#424)."""

    def launch(self, tag, start_mode, states):
        src = CHECK.read_text()
        start = src.find('# answer_prompts:')
        start = src.index('launch_window() {') if start < 0 else start
        code = src[start:src.index('\necho "== launch, On this Mac')]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / 'n').write_text('0')
            for i, s in enumerate(states):
                (d / f's{i}').write_text(s)
            # The window already sits past the one-minute mark (T0 is 100 s ago); each look shows the next state. The
            # app's state file path is made one that exists, so the window counts as answering.
            code = code.replace('/tmp/wizard-mvp-qa-state.json', str(d / 'state.json'))
            script = f'''
START_MODE="{start_mode}"; APP=x; EV={d}; AS={d}; ROLLBACK_SEEN=""
now() {{ python3 -c "import time;print(time.time()-100)"; }}
since() {{ echo 1; }}; sleep() {{ :; }}; open() {{ :; }}; fmw_until() {{ :; }}; snap() {{ :; }}; diagnose() {{ :; }}
qa() {{ echo "$1" >> {d}/asked; }}
state() {{ echo '{{}}' > {d}/state.json; n=$(cat {d}/n); echo $((n+1)) > {d}/n; cat {d}/s$n; }}
touch {d}/asked
{code}
launch_window {tag} >/dev/null
echo "BOOT_OK=$BOOT_OK"
'''
            r = subprocess.run(['bash', '-c', script], capture_output=True, text=True, timeout=60)
            self.assertIn('BOOT_OK=yes', r.stdout, r.stdout + r.stderr)
            return (d / 'asked').read_text().split()

    def test_a_relaunch_answers_nothing(self):
        self.assertEqual(self.launch(9, 'from zero', [WAKING, WAKING, WAKING, UP]), [])

    def test_the_saved_mac_start_never_restarts_wizardos(self):
        self.assertEqual(self.launch(1, 'from the saved installed Mac (disk 1)', [WAKING, WAKING, UP]), ['choose-this-mac'])

    def test_a_new_mac_is_answered_once(self):
        self.assertEqual(self.launch(1, 'from zero', [WAKING, WAKING, UP]), ['choose-this-mac', 'files-folder'])

    def test_a_real_prompt_is_still_answered(self):
        self.assertEqual(self.launch(9, 'from zero', [SHARED, UP]), ['choose-this-mac', 'files-folder'])
        self.assertEqual(self.launch(9, 'from zero', [WELCOME, UP]), ['choose-this-mac'])


if __name__ == '__main__':
    unittest.main()
