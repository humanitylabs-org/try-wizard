#!/usr/bin/env python3
"""The Mac release workflow builds next/mac (the app people run) on GitHub-hosted runners, keeps the Sparkle key in a
signing job that runs no project code, and publishes from a separate job (try-wizard#102, wizard-os#680)."""
import base64
import importlib.util
import json
import os
import re
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as X
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / '.github/workflows/release.yml'
PIN = re.compile(r'^[\w.-]+/[\w.-]+@[0-9a-f]{40}(\s+#.*)?$')
# Sprint mode (Miguel, 7 Dec; try-wizard#351, #355): two Run workflow ticks, both off by default. Only these exact
# escape hatches are allowed; every default run keeps hosted macos-15, the launch tests and the upgrade test.
THALES_RUNNER = '''${{ inputs.on_thales && fromJSON('["self-hosted","macOS","ARM64","thales"]') || 'macos-15' }}'''
SKIP_UPGRADE_CLAUSE = "(inputs.skip_upgrade_test && needs.upgrade-test.result == 'skipped')"
SKIP_LAUNCH_CLAUSE = "(inputs.on_thales && needs.launch-test.result == 'skipped')"
SKIP_FRESH_MAC_CLAUSE = ("(needs.fresh-mac-gate.result == 'skipped' "
                         "&& (inputs.skip_fresh_mac || needs.build.outputs.mode != 'release'))")


def sprint_input(name):
    """The workflow_dispatch input block for a sprint-mode tick; it must be a boolean that defaults to false."""
    on = WORKFLOW.read_text().split('\njobs:\n', 1)[0]
    m = re.search(r'(?m)^      %s:\n((?:        .*\n)+)' % re.escape(name), on)
    assert m, name + ' input missing'
    return m.group(1)


def jobs():
    """Split the workflow's jobs by their two-space-indented names (no YAML module needed on CI)."""
    text = WORKFLOW.read_text()
    body = text.split('\njobs:\n', 1)[1]
    parts = re.split(r'(?m)^  ([a-z][\w-]*):\n', body)
    return dict(zip(parts[1::2], parts[2::2]))


def stage_module():
    spec = importlib.util.spec_from_file_location('stage_release', ROOT / 'next/mac/tools/stage-release.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ReleaseWorkflow(unittest.TestCase):
    def test_builds_next_mac_not_the_old_app(self):
        text = WORKFLOW.read_text()
        self.assertIn('next/mac/build.sh', text)
        self.assertNotIn('macos/build-app.sh', text)
        self.assertNotIn('make runtime', text)

    def test_release_carries_the_code_only_guest_update(self):
        """try-wizard#123: guest fixes reach Macs with the version bump, not only through a new WizardOS disk."""
        build = jobs()['build']
        self.assertIn('next/guest/build-code-payload.py --out "$RUNNER_TEMP/guest-update"', build)
        self.assertIn('export GUEST_UPDATE_PAYLOAD="$RUNNER_TEMP/guest-update"', build)
        self.assertLess(build.index('export GUEST_UPDATE_PAYLOAD'), build.index('next/mac/build.sh'))
        self.assertIn("r['guestPatch'] == 'mac-stack-v1'", build)
        self.assertIn("- 'next/guest/**'", WORKFLOW.read_text().split('\njobs:\n', 1)[0])

    def test_github_hosted_runners_only(self):
        text = WORKFLOW.read_text()
        # Sprint mode only: build and sign may move to the self-hosted Mac when on_thales is ticked (off by default,
        # falling back to hosted macos-15). Nothing else may name a self-hosted runner.
        block = sprint_input('on_thales')
        self.assertIn('type: boolean', block)
        self.assertIn('default: false', block)
        self.assertNotIn('self-hosted', text.replace(THALES_RUNNER, '').replace(block, ''))
        for name, body in jobs().items():
            for runner in re.findall(r'runs-on:\s*(.+)', body):
                if name in ('build', 'sign'):
                    self.assertEqual(runner.strip(), THALES_RUNNER, name)
                else:
                    self.assertIn(runner.strip(), ('macos-15', 'ubuntu-latest', '${{ matrix.os }}'), name)
        for name in ('upgrade-test', 'publish', 'tag'):
            self.assertNotIn('on_thales', jobs()[name].split('steps:', 1)[0].replace(SKIP_LAUNCH_CLAUSE, ''), name)
        # The launch test's matrix (try-wizard#250) is GitHub-hosted Apple silicon images only.
        self.assertIn('os: [macos-15, xcode-27]', jobs()['launch-test'])

    def test_every_action_is_pinned_by_sha(self):
        for use in re.findall(r'uses:\s*(.+)', WORKFLOW.read_text()):
            self.assertRegex(use.strip(), PIN)

    def test_build_job_has_no_secrets_or_environment(self):
        build = jobs()['build']
        self.assertNotIn('secrets.', build)
        self.assertNotIn('environment:', build)

    def test_sign_job_holds_only_the_sparkle_key_and_runs_no_project_code(self):
        sign = jobs()['sign']
        self.assertIn('environment: mac-sign', sign)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', sign)), {'SPARKLE_ED_PRIVATE_KEY'})
        self.assertNotIn('actions/checkout', sign)
        self.assertNotIn('next/', sign)
        self.assertNotIn('python', sign)
        uses = {u.split('@')[0] for u in re.findall(r'uses:\s*(\S+)', sign)}
        self.assertEqual(uses, {'actions/download-artifact', 'actions/upload-artifact'})
        self.assertIn('shasum -a 256 -c', sign)
        self.assertIn('--ed-key-file -', sign)

    def test_publish_job_holds_only_the_r2_credentials_and_runs_no_project_code(self):
        publish = jobs()['publish']
        self.assertIn('environment: mac-publish', publish)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', publish)),
                         {'R2_ACCESS_KEY_ID', 'R2_SECRET_ACCESS_KEY', 'R2_SESSION_TOKEN', 'CLOUDFLARE_ACCOUNT_ID'})
        self.assertNotIn('actions/checkout', publish)
        self.assertNotIn('next/', publish)
        self.assertNotIn('uses:', publish.split('Upload versioned files', 1)[1])
        # Versioned files first, then the landing page, the feed last.
        page = 'put "$CHANNEL/index.html"'
        self.assertLess(publish.index('application/zip'), publish.index(page))
        self.assertLess(publish.index('application/x-apple-diskimage'), publish.index(page))
        self.assertLess(publish.index(page), publish.index('put "$CHANNEL/appcast.xml" signed/appcast.xml application/xml'))

    def test_publish_uses_bucket_scoped_temporary_credentials(self):
        """try-wizard#115: S3 API with a session token, no account-wide API token, every guard kept."""
        publish = jobs()['publish']
        self.assertNotIn('R2_API_TOKEN', publish)
        self.assertNotIn('api.cloudflare.com', publish)
        self.assertIn('AWS_SESSION_TOKEN: ${{ secrets.R2_SESSION_TOKEN }}', publish)
        self.assertIn('https://$CLOUDFLARE_ACCOUNT_ID.r2.cloudflarestorage.com', publish)
        self.assertIn('AWS_DEFAULT_REGION: auto', publish)
        self.assertIn('R2 temporary credentials in mac-publish expired', publish)
        # Never overwrite a versioned key: HEAD first, then skip (same bytes) or fail.
        self.assertIn('head-object', publish)
        self.assertIn('versioned paths are never overwritten', publish)
        # Read back through the public URL and its checksum.
        self.assertIn('did not read back byte for byte', publish)
        # A write outside mac/ and mac-dryrun/ must be refused before anything is uploaded.
        self.assertIn('grep -q AccessDenied', publish)
        self.assertLess(publish.index('publish-scope-check/'), publish.index('put "$CHANNEL/$BUILD/'))
        # Every key written stays inside the credential's prefixes.
        for key in re.findall(r'(?m)^\s+put (\S+) ', publish):
            self.assertRegex(key, r'^"?(\$CHANNEL|mac)/')
        self.assertIn('[[ "$CHANNEL" == mac-dryrun || "$CHANNEL" == mac-beta ]]', publish)

    def test_publish_waits_for_the_upgrade_test(self):
        """try-wizard#129: nothing reaches the live feed before upgrade-test passed."""
        publish = jobs()['publish']
        self.assertIn('needs: [build, sign, upgrade-test, launch-test, fresh-mac-gate]', publish)
        condition = publish.split('if: >-', 1)[1].split('runs-on:', 1)[0]
        self.assertIn("needs.upgrade-test.result == 'success'", condition)
        # A skipped upgrade test lets publish run only with the sprint-mode skip_upgrade_test tick (off by default),
        # and a skipped launch test only with on_thales; no other way around either.
        self.assertIn(SKIP_UPGRADE_CLAUSE, condition)
        self.assertIn(SKIP_LAUNCH_CLAUSE, condition)
        # try-wizard#425: the Fresh Mac gate is skipped only off real releases or by a person's skip_fresh_mac.
        self.assertIn(SKIP_FRESH_MAC_CLAUSE, condition)
        self.assertNotIn("'skipped'", condition.replace(SKIP_UPGRADE_CLAUSE, '').replace(SKIP_LAUNCH_CLAUSE, '')
                         .replace(SKIP_FRESH_MAC_CLAUSE, ''))
        self.assertIn('default: false', sprint_input('skip_upgrade_test'))
        self.assertIn('default: false', sprint_input('on_thales'))
        self.assertIn("needs.sign.result == 'success'", condition)
        self.assertIn("needs.sign.outputs.signed == 'true'", condition)
        self.assertNotIn('always()', condition)
        self.assertIn('needs: [build, publish]', jobs()['tag'])

    def test_notarize_switches_on_with_the_apple_keys(self):
        """wizard-os#680: Developer ID signing and notarization run by themselves once the secrets exist, else pass through."""
        n = jobs()['notarize']
        self.assertIn('environment: mac-sign', n)
        self.assertNotIn('actions/checkout', n)   # the signing key never meets project code
        for secret in ('MACOS_CERT_P12', 'MACOS_CERT_PASSWORD', 'APPLE_NOTARY_KEY', 'APPLE_NOTARY_KEY_ID', 'APPLE_NOTARY_ISSUER'):
            self.assertIn('secrets.' + secret, n)
        self.assertIn('notarized=false', n)
        # Either name the key was asked for under works; a partly loaded set fails loudly instead of staying ad-hoc.
        for alias in ('ASC_KEY_P8', 'ASC_KEY_ID', 'ASC_ISSUER_ID'):
            self.assertIn('secrets.' + alias, n)
        self.assertIn('only partly loaded', n)
        self.assertIn("if: always() && steps.go.outputs.notarized == 'true'", n)
        self.assertIn('xcrun notarytool submit', n)
        self.assertIn('xcrun stapler staple "$dmg"', n)
        # Drag to Applications (Miguel, 18 Dec 2026): no installer package any more; the DMG holds the notarized,
        # stapled app as WizardOS.app beside its Applications link, keeps the Finder layout and the disk icon.
        self.assertNotIn('productsign --sign', n)
        self.assertNotIn('Install WizardOS.pkg', n)
        self.assertIn('inner="$src/root/WizardOS.app"', n)
        self.assertIn('-L "$src/root/Applications"', n)
        self.assertIn('rm -rf "$inner"; ditto "$app" "$inner"', n)
        self.assertIn('xcrun stapler validate "$inner"', n)
        self.assertIn('ditto "$mnt" "$src/root"', n)
        self.assertIn('-volname WizardOS -srcfolder "$src/root" -fs HFS+ -format UDRW', n)
        self.assertIn('SetFile -a C "$mnt"', n)
        self.assertIn('hdiutil convert -quiet "$rw" -format UDZO -o "$dmg"', n)
        # The Developer ID key stays on GitHub-hosted runners, sprint mode included.
        self.assertIn('runs-on: macos-15', n)
        self.assertNotIn('on_thales', n.split('steps:', 1)[0])
        self.assertIn('overwrite: true', n)
        self.assertIn('needs: [build, notarize]', jobs()['sign'])
        self.assertIn("needs.notarize.result == 'success'", jobs()['sign'])

    def notarize_script(self):
        n = jobs()['notarize']
        return n.split('- name: Sign with Developer ID, notarize, staple', 1)[1].split('run: |\n', 1)[1].split('\n      - name:', 1)[0]

    def test_notary_prints_apples_log_and_a_refused_dmg_fails(self):
        """wizard-os#680 dry run 48465902630: Apple answered Invalid and the run never said why. Apple's log is
        printed. The drag-to-install DMG holds only the notarized app, so a refusal of the DMG fails the release."""
        script = self.notarize_script()
        start = script.index('          nkey=(')
        end = script.index('\n', script.index('          notary() {'))
        funcs = '\n'.join(line[10:] for line in script[start:end].splitlines())
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / 'xcrun'
            fake.write_text('#!/bin/bash\nif [[ "$2" == submit ]]; then echo "{\\"id\\":\\"abc-1\\",\\"status\\":\\"$STATUS\\"}"; '
                            'else echo "LOG $*"; fi\n')
            fake.chmod(0o755)
            env = dict(os.environ, PATH=tmp + ':' + os.environ['PATH'], RUNNER_TEMP=tmp,
                       APPLE_NOTARY_KEY_ID='k', APPLE_NOTARY_ISSUER='i')
            def run(status, call):
                return subprocess.run(['bash', '-c', 'set -euo pipefail\n' + funcs + '\n' + call],
                                      capture_output=True, text=True, env=dict(env, STATUS=status))
            ok = run('Accepted', 'notary_try x.dmg; echo rc=$?')
            self.assertIn('rc=0', ok.stdout)
            self.assertNotIn('LOG', ok.stdout)
            bad = run('Invalid', 'if notary_try x.dmg; then echo rc=0; else echo rc=1; fi')
            self.assertIn('rc=1', bad.stdout)
            self.assertIn('LOG notarytool log abc-1', bad.stdout)
            hard = run('Invalid', 'notary x.zip; echo after')
            self.assertNotEqual(hard.returncode, 0)
            self.assertNotIn('after', hard.stdout)
            self.assertIn('::error::Apple did not accept x.zip', hard.stdout)
        self.assertIn('          notary "$dmg"\n', script)
        self.assertNotIn('unsigned.dmg', script)

    def test_a_busy_disk_does_not_stop_the_rebuilt_dmg(self):
        """try-wizard#496: detach unmounts, then can't eject; from then on only the disk works, not the folder."""
        script = self.notarize_script()
        start = script.index('disk=$(hdiutil attach'); end = script.index('hdiutil convert', start)
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp); (t / 'mnt').mkdir(); (t / 'mnt/.VolumeIcon.icns').write_text('icns'); (t / 'bin').mkdir()
            (t / 'bin/hdiutil').write_text('#!/bin/bash\necho "$*" >> "$LOG"\n'
                'if [[ $1 == attach ]]; then printf "/dev/disk7 \\tGUID\\n/dev/disk7s1\\tHFS\\n"; exit 0; fi\n'
                'n=$(grep -c ^detach "$LOG"); (( n == 1 )) && exit 16\n[[ $2 == /dev/disk7 ]] && (( n > BUSY ))\n')
            for tool in ('SetFile', 'sync', 'sleep', 'xattr'):
                (t / 'bin' / tool).write_text('#!/bin/bash\n')
            for f in (t / 'bin').iterdir():
                f.chmod(0o755)
            for busy, code in ((0, 0), (1, 0), (5, 0), (99, 1)):
                (t / 'log').write_text('')
                env = dict(os.environ, PATH=f'{t / "bin"}:{os.environ["PATH"]}', LOG=str(t / 'log'), BUSY=str(busy))
                r = subprocess.run(['bash', '-c', f'set -euo pipefail\nmnt={t}/mnt rw=rw.dmg inner=x\n' + script[start:end]],
                                   env=env, capture_output=True, text=True)
                self.assertEqual(r.returncode, code, (busy, r.stdout, r.stderr))
                self.assertEqual('::error::/dev/disk7 stays busy' in r.stdout, code == 1)
            self.assertIn('detach /dev/disk7 -force', (t / 'log').read_text())

    def test_publish_waits_for_the_launch_test(self):
        """try-wizard#241: a build that hangs or won't open on a fresh Mac is never published, so never promoted."""
        publish = jobs()['publish']
        condition = publish.split('if: >-', 1)[1].split('runs-on:', 1)[0]
        self.assertIn("needs.launch-test.result == 'success'", condition)
        test = jobs()['launch-test']
        # After notarize (wizard-os#680), so the DMG it opens is the one that gets published.
        self.assertIn('needs: [build, notarize]', test)
        # Skipped only by the sprint-mode on_thales tick (off by default); every default run is launch-tested.
        self.assertIn("!cancelled() && !inputs.on_thales && needs.notarize.result != 'failure' && (needs.build.result == 'success'", test)
        # Apple silicon, and (try-wizard#250) also the newest macOS image GitHub offers: xcode-27 runs macOS 27.
        self.assertIn('runs-on: ${{ matrix.os }}', test)
        self.assertIn('os: [macos-15, xcode-27]', test)
        self.assertIn('fail-fast: false', test)
        self.assertNotIn('secrets.', test)
        self.assertNotIn('environment:', test)
        self.assertIn('next/mac/tools/launch-smoke.sh "$dmg" "$RUNNER_TEMP/launch-evidence"', test)
        # The detector proves itself on a hung control app first, so a broken probe can't pass a hanging build.
        self.assertLess(test.index('launch-smoke.sh --self-test'), test.index('launch-smoke.sh "$dmg"'))
        # Pull requests run it too (build runs in check mode); only the dmg_url run may skip the build.
        self.assertIn("needs.build.result == 'success'", test)
        self.assertIn("inputs.dmg_url != '' && needs.build.result == 'skipped'", test)
        evidence = test.split('Upload the launch test', 1)[1]
        self.assertIn('if: always()', evidence)
        self.assertIn('mac-launch-test-evidence-${{ matrix.os }}', evidence)
        # The dmg_url input reaches the shell through env, never interpolated into the script, and only from our CDN.
        self.assertIn('DMG_URL: ${{ inputs.dmg_url }}', test)
        self.assertEqual(test.count('${{ inputs.dmg_url }}'), 1)
        self.assertIn('^https://downloads\\.aiwizards\\.com/', test)
        # A dmg_url run builds nothing, so nothing is signed or published.
        self.assertIn("if: inputs.dmg_url == ''", jobs()['build'])

    def test_launch_smoke_script(self):
        script = (ROOT / 'next/mac/tools/launch-smoke.sh').read_text()
        subprocess.run(['bash', '-n', str(ROOT / 'next/mac/tools/launch-smoke.sh')], check=True)
        self.assertTrue(os.access(ROOT / 'next/mac/tools/launch-smoke.sh', os.X_OK))
        for needle in ('com.apple.quarantine', 'sample "$pid" 10', "log show --last 5m", 'process CONTAINS', 'LOG_PROCESS=Wizard',
                       '/usr/bin/open "$target"', 'approved unquarantined dmg', 'LAUNCH_WAIT:-60'):
            self.assertIn(needle, script)

    def test_launch_smoke_names_a_process_held_in_dyld(self):
        """try-wizard#250: macOS can hold the app before its first instruction (_dyld_start, launched-suspended), with
        no window and no log of ours. The launch test fails on it after DYLD_WAIT seconds and says so, proves that on a
        control app held behind Gatekeeper's dialog, and checks the DMG's own install path (~/Applications)."""
        script = (ROOT / 'next/mac/tools/launch-smoke.sh').read_text()
        self.assertIn('DYLD_WAIT=${DYLD_WAIT:-20}', script)
        held = script[script.index('held_in_dyld() {'):]
        held = held[:held.index('\n}\n')]
        for needle in ('vmmap -summary', 'launched-suspended', '_dyld_start'):
            self.assertIn(needle, held)
        watch = script[script.index('watch_launch() {'):]
        self.assertLess(watch.index('held_in_dyld "$pid"'), watch.index('is not responding'))
        self.assertIn('is stuck in dyld', watch)
        self.assertIn('( /usr/bin/open "$target"', watch)   # open waits while Gatekeeper shows a dialog
        selftest = script[script.index('if (( SELF_TEST == 1 )); then'):]
        self.assertIn('xattr -w com.apple.quarantine "0083;', selftest)
        self.assertIn("grep -q 'stuck in dyld'", selftest)
        dmg = script[script.index('run_pass() {'):script.index('held_in_dyld() {')]
        self.assertIn('USER_APP="$HOME/Applications/WizardOS.app"', script)
        self.assertIn('OPEN_PATH=$SRC watch_launch dmg', dmg)   # 0.8.36-0.8.39 DMGs: the app installs itself
        self.assertIn('"$RUNNING_PATH" != "$USER_APP"', dmg)
        # Since the kick-back (4 Dec): the DMG's Install WizardOS package, and nothing else, opens the app.
        self.assertIn('PKG="$MNT/Install WizardOS.pkg"', script)
        self.assertIn('LAUNCH_PKG=$PKG watch_launch dmg', dmg)
        self.assertIn('/Applications/WizardOS.app exists too', dmg)
        self.assertIn('/usr/sbin/installer -pkg "$LAUNCH_PKG" -target CurrentUserHomeDirectory', watch)
        # Miguel, 18 Dec 2026: the drag-to-Applications DMG. Finder copies WizardOS.app from a quarantined download
        # onto /Applications beside an older ~/Applications copy; it must run from /Applications and the older copy
        # must be gone (retired by the first launch).
        self.assertIn('-L "$MNT/Applications"', dmg)
        self.assertIn('drag_install || return $?', dmg)
        self.assertIn('"$RUNNING_PATH" != "$DEST"', dmg)
        self.assertIn('the older $USER_APP is still there', dmg)
        drag = script[script.index('drag_install() {'):script.index('run_pass() {')]
        self.assertIn('tell application "Finder" to duplicate', drag)
        self.assertIn('xattr -w com.apple.quarantine "0083;$now;Safari;$uuid" "$dl"', drag)
        self.assertIn('Set :CFBundleVersion $((BUILD - 1))', drag)
        # 0.8.87's first release run: the notarized drag copy waited at _dyld_start behind the first-open dialog;
        # the pass records the person's Open click (user-approved bit) for notarized and PR builds alike.
        self.assertIn('$(( 0x${q%%;*} | 0x40 ))', drag)
        self.assertNotIn('grep -q rejected', drag)
        probe = (ROOT / 'next/mac/tools/launch-probe.swift').read_text()
        self.assertIn('CGWindowListCopyWindowInfo', probe)
        self.assertIn('CGSEventIsAppUnresponsive', probe)
        self.assertIn('AXUIElementSetMessagingTimeout', probe)
        self.assertIn('while true { sleep(60) }', (ROOT / 'next/mac/tools/launch-smoke-hang.swift').read_text())

    def test_held_in_dyld_sample_fallback(self):
        """try-wizard#250: when vmmap says nothing, a sample whose main thread is only at `_dyld_start` is held; one that
        reached `start (in dyld)` / `main` is running. The `start (in dyld)` exclusion must not match `_dyld_start`."""
        script = (ROOT / 'next/mac/tools/launch-smoke.sh').read_text()
        held = script[script.index('held_in_dyld() {'):]
        held = held[:held.index('\n}\n') + 3]
        held_sample = 'Call graph:\n    800 Thread_1   DispatchQueue_1\n      800 _dyld_start  (in dyld) + 0  [0x1]\n'
        running = ('Call graph:\n    800 Thread_1\n      800 start  (in dyld) + 1942  [0x1]\n'
                   '        800 main  (in Wizard) + 12  [0x2]\n')
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, 'vmmap').write_text('#!/bin/sh\necho "Process: Wizard"\n')
            for text, want in ((held_sample, 0), (running, 1)):
                Path(tmp, 'sample').write_text('#!/bin/sh\ncat <<\'EOF\'\n' + text + 'EOF\n')
                for tool in ('vmmap', 'sample'):
                    os.chmod(Path(tmp, tool), 0o755)
                rc = subprocess.run(['bash', '-c', held + 'SUDO=; held_in_dyld 123'],
                                    env={**os.environ, 'PATH': tmp + os.pathsep + os.environ['PATH']}).returncode
                self.assertEqual(rc, want, text)

    def test_tag_runs_after_a_publish_that_followed_a_skipped_upgrade_test(self):
        """try-wizard#195: an if without a status function gets an implicit success(), false after a skipped job."""
        tag = jobs()['tag']
        condition = re.search(r'(?m)^    if: (.*)$', tag).group(1).strip('"')
        self.assertTrue(condition.startswith('!cancelled() && '), condition)
        self.assertIn("needs.build.outputs.mode == 'release'", condition)
        self.assertIn("needs.publish.result == 'success'", condition)
        self.assertNotIn('always()', condition)

    def test_upgrade_test_runs_both_steps_without_secrets(self):
        test = jobs()['upgrade-test']
        self.assertIn('runs-on: macos-15', test)
        self.assertIn('needs: [build, sign]', test)
        self.assertIn("needs.build.outputs.upgrade == 'yes' && needs.sign.outputs.signed == 'true'", test)
        self.assertNotIn('secrets.', test)
        self.assertNotIn('environment:', test)
        self.assertIn('next/mac/tools/upgrade-test.py run --live-feed "$DOWNLOADS/mac/appcast.xml"', test)
        self.assertIn('--plus-one', test)
        evidence = test.split('Upload the upgrade test', 1)[1]
        self.assertIn('if: failure()', evidence)
        self.assertIn('upgrade-evidence', evidence)

    def test_private_key_appears_only_in_sign(self):
        for name, body in jobs().items():
            if name != 'sign':
                self.assertNotIn('SPARKLE_ED_PRIVATE_KEY', body, name)
                self.assertNotIn('--ed-key-file', body, name)
        head = WORKFLOW.read_text().split('\njobs:\n', 1)[0]
        head = '\n'.join(line for line in head.splitlines() if not line.lstrip().startswith('#'))
        self.assertNotIn('SPARKLE_ED_PRIVATE_KEY', head)
        self.assertNotIn('secrets.', head)

    def test_upgrade_test_runs_on_every_signed_release(self):
        """try-wizard#129 switch-default: no repo variable or Run workflow tick turns the upgrade test off."""
        text = WORKFLOW.read_text()
        self.assertNotIn('WOS_MAC_UPGRADE_TEST', text)
        self.assertNotIn('UPGRADE_TEST', text)
        # The one exception is the sprint-mode skip_upgrade_test tick (Miguel, 7 Dec): off by default, so a push to
        # main and a default Run workflow still run the upgrade test.
        block = sprint_input('skip_upgrade_test')
        self.assertIn('type: boolean', block)
        self.assertIn('default: false', block)
        skip_line = '[[ "${{ inputs.skip_upgrade_test }}" == true ]] && upgrade=no'
        stripped = text.replace('      skip_upgrade_test:\n', '').replace(skip_line, '').replace(SKIP_UPGRADE_CLAUSE, '')
        self.assertNotIn('upgrade_test', stripped)
        build = jobs()['build']
        self.assertIn('[[ "$mode" != check ]] && upgrade=yes', build)
        self.assertLess(build.index('&& upgrade=yes'), build.index(skip_line))
        # Every upgrade step in build and sign runs only where something is signed (not on pull requests).
        for job in ('build', 'sign'):
            body = jobs()[job]
            for step in re.split(r'(?m)^      - name: ', body)[1:]:
                if 'upgrade' in step.split('\n', 1)[0].lower():
                    self.assertRegex(step, r"if: .*upgrade == 'yes'", step.split('\n', 1)[0])
        sign = jobs()['sign']
        self.assertIn('if [[ "$UPGRADE" == yes ]]; then', sign)

    def test_candidate_plus_one_is_built_unsigned_and_signed_only_in_sign(self):
        build = jobs()['build']
        self.assertIn('BUILD=$plus next/mac/build.sh', build)
        self.assertIn('plus=$((BUILD + 1))', build)
        self.assertIn('--base-url "$UPGRADE_LOOPBACK"', build)
        sign = jobs()['sign']
        self.assertIn('plus_sig=$(sign_update -p "$plus_archive")', sign)
        self.assertIn('sign_update --verify signed-upgrade/appcast-plus-one.xml', sign)
        self.assertIn('sign_update --verify signed-upgrade/appcast-candidate.xml', sign)
        # Never published: publish reads only the mac-stage and mac-signed artifacts.
        publish = jobs()['publish']
        self.assertNotIn('upgrade', publish.split('steps:', 1)[1])

    def test_only_main_releases_and_tags_are_written_by_the_workflow(self):
        text = WORKFLOW.read_text()
        self.assertIn("refs/heads/main", text)
        self.assertNotIn("tags:\n", text.split('\njobs:\n', 1)[0])
        tag = jobs()['tag']
        self.assertNotIn('secrets.', tag)
        self.assertNotIn('environment:', tag)

    def test_sparkle_is_the_verified_upstream_release(self):
        pinned = re.search(r"SPARKLE_SHA256:\s*([0-9a-f]{64})", WORKFLOW.read_text()).group(1)
        self.assertIn(pinned, (ROOT / 'next/mac/UPDATER.md').read_text())

    def test_release_inputs(self):
        version = json.loads((ROOT / 'next/mac/release/version.json').read_text())
        self.assertRegex(version['version'], r'^\d+\.\d+\.\d+$')
        self.assertIsInstance(version['build'], int)
        self.assertGreater(version['build'], 309)  # 309 (0.7.2) is already on downloads.aiwizards.com
        key = (ROOT / 'next/mac/release/sparkle-public-key.txt').read_text().strip()
        self.assertEqual(len(base64.b64decode(key, validate=True)), 32)

    def test_release_pipeline_is_code_owned(self):
        owners = (ROOT / '.github/CODEOWNERS').read_text()
        for path in ('/.github/', '/next/mac/tools/stage-release.py', '/next/mac/tools/make-update-feed.py',
                     '/next/mac/release/sparkle-public-key.txt'):
            self.assertRegex(owners, r'(?m)^' + re.escape(path) + r'\s+@\w')


FAKE_GH = r"""#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$1 $2" in
  "api repos/o/r/git/ref/tags/v1.2.3")
    if [[ -n "${GH_TAG_SHA:-}" ]]; then echo "$GH_TAG_SHA"; exit 0; fi
    echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest/git/refs#get-a-reference","status":"404"}'
    echo 'gh: Not Found (HTTP 404)' >&2; exit 1 ;;
  "api repos/o/r/git/refs") echo '{}'; exit 0 ;;
  "release view") exit 1 ;;
  "release create") exit 0 ;;
  "release edit") exit 0 ;;
esac
exit 3
"""


class TagStep(unittest.TestCase):
    """Runs the tag job's own script with a fake gh that answers like gh 2.10x does (try-wizard#182)."""

    def run_step(self, tag_sha='', channel='mac-beta', held='0'):
        script = re.search(r'(?ms)^        run: \|\n(.*)', jobs()['tag']).group(1)
        script = '\n'.join(line[10:] for line in script.splitlines())
        with tempfile.TemporaryDirectory(prefix='try-wizard-182-') as tmp:
            gh = Path(tmp, 'gh')
            gh.write_text(FAKE_GH)
            gh.chmod(0o755)
            log = Path(tmp, 'gh.log')
            env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', GH_LOG=str(log), GH_TAG_SHA=tag_sha,
                       GITHUB_REPOSITORY='o/r', GITHUB_SHA='a' * 40, GITHUB_RUN_ID='1',
                       GITHUB_SERVER_URL='https://github.com', VERSION='1.2.3', BUILD='400', CHANNEL=channel,
                       DOWNLOADS='https://downloads.example', HELD=held)
            done = subprocess.run(['bash', '-c', script], env=env, capture_output=True, text=True)
            return done, (log.read_text() if log.exists() else '')

    def test_missing_tag_is_created_and_released(self):
        done, log = self.run_step()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f'api repos/o/r/git/refs -f ref=refs/tags/v1.2.3 -f sha={"a" * 40}', log)
        self.assertIn('release create v1.2.3', log)

    def test_tag_at_the_release_commit_passes_without_a_new_tag(self):
        done, log = self.run_step('a' * 40)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn('git/refs -f', log)
        self.assertIn('release create v1.2.3', log)

    def test_every_release_is_the_latest_release(self):
        # One release line (8 Dec 2026): the GitHub release is a normal latest release, with or without a channel.
        for channel in ('mac-beta', ''):
            done, log = self.run_step(channel=channel)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn('--latest', log)
            self.assertNotIn('--prerelease', log)
            self.assertNotIn('--latest=false', log)
            self.assertIn('/mac-beta/400/Wizard-1.2.3.dmg', log)

    def test_an_open_release_blocker_keeps_it_a_prerelease(self):
        # The release-blocker hold survives the one release line: publish skipped mac/, so no latest release.
        done, log = self.run_step(held='2')
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn('--prerelease --latest=false', log)
        self.assertNotIn('--prerelease=false', log)

    def test_tag_at_another_commit_stops(self):
        done, log = self.run_step('b' * 40)
        self.assertEqual(done.returncode, 1)
        self.assertIn('already points at ' + 'b' * 40, done.stdout)
        self.assertNotIn('git/refs -f', log)


PROMOTE = ROOT / '.github/workflows/promote.yml'


def promote_jobs():
    body = PROMOTE.read_text().split('\njobs:\n', 1)[1]
    parts = re.split(r'(?m)^  ([a-z][\w-]*):\n', body)
    return dict(zip(parts[1::2], parts[2::2]))


class ReleaseLanes(unittest.TestCase):
    """wizard-os#720: merges publish tester builds to mac-beta/; the release train promotes one after a 72h soak."""

    def test_tester_lane_is_on_for_everyone(self):
        build = jobs()['build']
        self.assertNotIn('WOS_RELEASE_LANES', WORKFLOW.read_text())
        self.assertIn('channel=$([[ "$mode" == dry-run ]] && echo mac-dryrun || echo mac-beta)', build)
        # The app always reads the public feed, so promoted bytes update installed apps.
        self.assertIn('SPARKLE_FEED="$DOWNLOADS/mac/appcast.xml"', build)

    def test_release_writes_mac_last_with_the_same_bytes(self):
        """One release line (8 Dec 2026): a real release also writes mac/ (the feed installed apps read), last."""
        publish = jobs()['publish']
        self.assertNotIn('"$CHANNEL" == mac ]]', publish)
        self.assertEqual(re.findall(r'(?m)^\s+put (mac/\S+) ', publish), ['mac/index.html', 'mac/appcast.xml'])
        self.assertIn("put mac/index.html stage/index.html 'text/html; charset=utf-8' no-cache no", publish)
        self.assertIn('put mac/appcast.xml signed/appcast.xml application/xml no-cache no', publish)
        public = publish.rsplit('if [[ "$MODE" == release && "${HELD:-0}" == 0 ]]; then', 1)[1]
        self.assertIn('put mac/appcast.xml', public, 'only a real release, never a dry run or held build, writes mac/')
        # The release-blocker hold runs first and fails closed.
        self.assertIn('label:release-blocker state:open is:issue', publish)
        self.assertIn('could not read release-blocker issues', publish)
        self.assertLess(publish.index('id: hold'), publish.index('Upload versioned files'))
        self.assertIn('held: ${{ steps.hold.outputs.held }}', publish)
        self.assertLess(publish.index('put "$CHANNEL/appcast.xml"'), publish.index('put mac/index.html'))
        self.assertLess(publish.index('put mac/index.html'), publish.index('put mac/appcast.xml'))
        self.assertTrue(publish.rstrip().endswith('fi'))
        self.assertLess(publish.index('did not read back byte for byte'), publish.index('put mac/index.html'))

    def test_tester_build_keeps_its_own_files(self):
        publish = jobs()['publish']
        tester = publish.split('if [[ "$MODE" == release ]]; then\n            # A tester build', 1)[1].split('\n          fi\n', 1)[0]
        keys = re.findall(r'(?m)^\s+put (\S+) ', tester)
        self.assertEqual(len(keys), 3)
        for key in keys:
            self.assertTrue(key.startswith('"$CHANNEL/'), key)
        # Its signed feed and page stay immutable per build, so promotion copies them without signing again.
        self.assertIn('put "$CHANNEL/$BUILD/appcast.xml" signed/appcast.xml application/xml "$immutable" yes', tester)
        self.assertIn('put "$CHANNEL/$BUILD/index.html"', tester)
        self.assertLess(publish.index('put "$CHANNEL/$BUILD/appcast.xml"'), publish.index('put "$CHANNEL/appcast.xml"'))
        self.assertIn("tester appcast's", publish)

    def test_release_is_the_latest_release(self):
        tag = jobs()['tag']
        self.assertIn('--notes "$notes" --latest', tag)
        self.assertIn('--prerelease=false --latest', tag)
        self.assertIn('HELD: ${{ needs.publish.outputs.held }}', tag)
        # --latest=false only on the release-blocker path.
        self.assertEqual(tag.count('--latest=false'), 1)
        held = tag.split('if [[ "${HELD:-0}" != 0 ]]; then', 1)[1].split('elif', 1)[0]
        self.assertIn('--prerelease --latest=false', held)

    def test_no_human_approval_file(self):
        # Miguel, 21 Nov 2026: no human approval step for releases; the train promotes.
        self.assertFalse((ROOT / 'next/mac/release/public.json').exists())
        self.assertNotIn('public.json', (ROOT / '.github/CODEOWNERS').read_text())

    def test_train_picks_the_newest_tester_build_72h_old(self):
        spec = importlib.util.spec_from_file_location('pick', ROOT / 'next/mac/tools/release-train-pick.py')
        pick = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pick)
        from datetime import datetime, timedelta, timezone
        now = datetime(2026, 11, 26, 12, tzinfo=timezone.utc)

        def rel(version, build, age, pre=True, draft=False, tag=None):
            return dict(tag_name=tag or f'v{version}', name=f'WizardOS {version} for Mac (build {build})', prerelease=pre,
                        draft=draft, published_at=None if age is None else (now - timedelta(hours=age)).isoformat())
        rels = [rel('0.8.14', 325, 300, pre=False), rel('0.8.15', 326, 100), rel('0.8.16', 327, 80), rel('0.8.17', 328, 5),
                rel('0.8.18', 329, None, draft=True), rel('0.8.19', 330, 500, tag='v9.9.9'),
                dict(tag_name='try-wizard-0.2.4', name='Try Wizard 0.2.4', prerelease=True, published_at='2026-01-01T00:00:00Z')]
        self.assertEqual(pick.pick(rels, 325, now)[0], ('0.8.16', 327))
        found, why = pick.pick(rels, 327, now)
        self.assertIsNone(found)
        self.assertTrue(why.startswith('WAITING: build 328 (0.8.17) is 5.0h old'), why)
        found, why = pick.pick(rels, 328, now)
        self.assertIsNone(found)
        self.assertTrue(why.startswith('nothing to promote'), why)
        self.assertEqual(pick.pick([rel('0.8.15', 326, 72)], 325, now)[0], ('0.8.15', 326))
        self.assertEqual(pick.SOAK_HOURS, 72)
        now = datetime.now(timezone.utc)
        rels = [rel('0.8.14', 325, 300, pre=False), rel('0.8.15', 326, 100), rel('0.8.16', 327, 80), rel('0.8.17', 328, 5)]
        with tempfile.TemporaryDirectory(prefix='try-wizard-720-') as tmp:
            Path(tmp, 'r.json').write_text(json.dumps([rels[:3], rels[3:]]))
            done = subprocess.run(['python3', str(ROOT / 'next/mac/tools/release-train-pick.py'), str(Path(tmp, 'r.json')), '325'],
                                  capture_output=True, text=True, check=True)
            self.assertEqual(done.stdout, '0.8.16 327\n')

    def test_promote_workflow(self):
        text = PROMOTE.read_text()
        # One release line (8 Dec 2026): release.yml writes mac/ itself; the train is manual repair only.
        self.assertNotIn('schedule:', text)
        self.assertNotIn('cron:', text)
        self.assertIn('workflow_dispatch:', text)
        self.assertNotIn('push:', text)
        self.assertIn('release-train-pick.py', text)
        self.assertIn('label:release-blocker state:open', text)
        self.assertIn('group: mac-release-main', text, 'never races a tester publish')
        self.assertNotIn('self-hosted', text)
        for use in re.findall(r'uses:\s*(.+)', text):
            self.assertRegex(use.strip(), PIN)
        js = promote_jobs()
        self.assertEqual(list(js), ['read', 'promote', 'release'])
        self.assertIn("if: github.ref == 'refs/heads/main'", js['read'])
        self.assertNotIn('WOS_RELEASE_LANES', text)
        self.assertNotIn('secrets.', js['read'])
        self.assertNotIn('environment:', js['read'])
        # The blocker check sits between the pick and the outputs that start the promotion.
        self.assertLess(js['read'].index('release-blocker'), js['read'].index('>> "$GITHUB_OUTPUT"'))
        promote = js['promote']
        self.assertIn("if: needs.read.outputs.build != ''", promote)
        self.assertIn('environment: mac-publish', promote)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', promote)),
                         {'R2_ACCESS_KEY_ID', 'R2_SECRET_ACCESS_KEY', 'R2_SESSION_TOKEN', 'CLOUDFLARE_ACCOUNT_ID'})
        self.assertNotIn('actions/checkout', promote)
        self.assertNotIn('uses:', promote)
        self.assertNotIn('next/', promote)
        self.assertNotIn('sign_update', promote, 'promotion never signs: same bytes')
        # Every check before the first write, the feed last.
        for check in ('not higher than the public appcast', 'archive signature does not match', 'feed signature does not match',
                      'names another build', 'Wizard-$VERSION.dmg is not published'):
            self.assertIn(check, promote)
            self.assertLess(promote.index(check), promote.index('put mac/index.html'))
        self.assertLess(promote.index('put mac/index.html'), promote.index('put mac/appcast.xml'))
        self.assertEqual(re.findall(r'(?m)^\s+put (\S+) ', promote), ['mac/index.html', 'mac/appcast.xml'])
        self.assertNotIn('secrets.', js['release'])
        self.assertIn('--prerelease=false --latest', js['release'])


FAKE_PROMOTE_GH = r"""#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
case "$*" in
  *collaborators/*/permission*) a="$*"; who=${a#*collaborators/}; who=${who%%/*}
    python3 -c 'import json,os,sys; r=json.loads(os.environ["GH_ROLES"]).get(sys.argv[1]); print(r or ""); sys.exit(0 if r else 1)' "$who" ;;
  *search/issues*) echo "$GH_BLOCKERS" ;;
  *releases*) cat "$GH_RELEASES" ;;
  *) exit 1 ;;
esac
"""
FAKE_PROMOTE_CURL = """#!/usr/bin/env bash
echo "<rss><channel><item><sparkle:version>$LIVE</sparkle:version></item></channel></rss>"
"""


class EarlyPromotion(unittest.TestCase):
    """try-wizard#232: an admin's Run workflow can name one tester build and skip only the 72h soak."""

    def picker(self):
        spec = importlib.util.spec_from_file_location('pick', ROOT / 'next/mac/tools/release-train-pick.py')
        pick = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pick)
        return pick

    @staticmethod
    def releases(now):
        from datetime import timedelta

        def rel(version, build, age, pre=True, draft=False, tag=None):
            return dict(tag_name=tag or f'v{version}', name=f'WizardOS {version} for Mac (build {build})', prerelease=pre,
                        draft=draft, published_at=None if age is None else (now - timedelta(hours=age)).isoformat())
        return [rel('0.8.28', 339, 30, pre=False), rel('0.8.29', 340, 5), rel('0.8.30', 341, 4), rel('0.8.31', 342, 1),
                rel('0.8.32', 343, None, draft=True), rel('0.8.33', 344, 2, tag='v9.9.9'), rel('0.8.34', 345, 1, pre=False)]

    def test_picker_explicit_build(self):
        from datetime import datetime, timezone
        pick = self.picker()
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        rels = self.releases(now)
        # Younger than 72h: picked anyway, and not the newest.
        found, refused, why = pick.pick_build(rels, 339, 341, now)
        self.assertEqual((found, refused), (('0.8.30', 341), False))
        self.assertIn('chosen by an admin, 4.0h old', why)
        # Already the public feed: nothing to do, not a failure.
        found, refused, why = pick.pick_build(rels, 339, 339, now)
        self.assertEqual((found, refused), (None, False))
        self.assertEqual(why, 'build 339 is already the public feed: nothing to promote')
        # Not above live.
        found, refused, why = pick.pick_build(rels, 341, 340, now)
        self.assertEqual((found, refused, why), (None, True, 'refused: build 340 is not above public build 341'))
        # Not a tester prerelease: unknown, draft, wrong tag, or not a prerelease.
        for build in (350, 343, 344, 345):
            found, refused, why = pick.pick_build(rels, 339, build, now)
            self.assertEqual((found, refused), (None, True), build)
            self.assertTrue(why.startswith(f'refused: build {build} is not a tester build'), why)
        # Empty input: the soak rule, unchanged.
        self.assertEqual(pick.pick(rels, 339, now), (None, 'WAITING: build 340 (0.8.29) is 5.0h old; tester builds are promoted at 72h'))

    def test_picker_command_line(self):
        from datetime import datetime, timezone
        rels = self.releases(datetime.now(timezone.utc))
        with tempfile.TemporaryDirectory(prefix='try-wizard-232-') as tmp:
            Path(tmp, 'r.json').write_text(json.dumps([rels]))
            run = lambda *a: subprocess.run(['python3', str(ROOT / 'next/mac/tools/release-train-pick.py'), str(Path(tmp, 'r.json')), *a],
                                            capture_output=True, text=True)
            done = run('339', '342')
            self.assertEqual((done.returncode, done.stdout), (0, '0.8.31 342\n'))
            done = run('339', '339')
            self.assertEqual((done.returncode, done.stdout), (0, ''))
            self.assertIn('already the public feed: nothing to promote', done.stderr)
            for bad in ('338', '350', 'abc', '0'):
                done = run('339', bad)
                self.assertEqual((done.returncode, done.stdout), (2, ''), bad)
                self.assertTrue(done.stderr.startswith('refused: '), done.stderr)
            for empty in ([], ['']):
                done = run('339', *empty)
                self.assertEqual((done.returncode, done.stdout), (0, ''))
                self.assertTrue(done.stderr.startswith('WAITING: build 340'), done.stderr)

    def run_read(self, chosen='', actor='JanMesaric', triggering=None, live=339, blockers=0, roles=None):
        """Runs promote.yml's read step as written, with stand-ins for gh and curl."""
        from datetime import datetime, timezone
        step = promote_jobs()['read']
        script = re.search(r'(?ms)^        run: \|\n(.*)', step).group(1)
        script = '\n'.join(line[10:] for line in script.splitlines())
        roles = roles or {'JanMesaric': 'admin', 'jdefleur': 'admin', 'defleur-agents': 'write', 'someone': 'read'}
        with tempfile.TemporaryDirectory(prefix='try-wizard-232-') as tmp:
            for name, body in (('gh', FAKE_PROMOTE_GH), ('curl', FAKE_PROMOTE_CURL)):
                Path(tmp, name).write_text(body)
                Path(tmp, name).chmod(0o755)
            Path(tmp, 'rel.json').write_text(json.dumps([self.releases(datetime.now(timezone.utc))]))
            for name in ('out', 'summary', 'gh.log'):
                Path(tmp, name).write_text('')
            env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', GH_LOG=str(Path(tmp, 'gh.log')),
                       GH_RELEASES=str(Path(tmp, 'rel.json')), GH_ROLES=json.dumps(roles), GH_BLOCKERS=str(blockers),
                       LIVE=str(live), GITHUB_REPOSITORY='humanitylabs-org/try-wizard', GITHUB_RUN_ID='1',
                       GITHUB_ACTOR=actor, GITHUB_TRIGGERING_ACTOR=triggering or actor, RUNNER_TEMP=tmp,
                       GITHUB_OUTPUT=str(Path(tmp, 'out')), GITHUB_STEP_SUMMARY=str(Path(tmp, 'summary')),
                       DOWNLOADS='https://downloads.example', CHOSEN=chosen)
            done = subprocess.run(['bash', '-c', script], env=env, capture_output=True, text=True, cwd=ROOT)
            out = dict(line.split('=', 1) for line in Path(tmp, 'out').read_text().splitlines())
            return done, out, Path(tmp, 'summary').read_text(), Path(tmp, 'gh.log').read_text()

    def test_read_step_admin_promotes_a_young_build(self):
        done, out, summary, log = self.run_read('341')
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual((out['version'], out['build'], out['early']), ('0.8.30', '341', 'true'))
        self.assertIn('asked by @JanMesaric (admin), without the 72h soak', summary)
        self.assertIn('collaborators/JanMesaric/permission', log)

    def test_read_step_already_public_is_nothing_to_promote(self):
        done, out, summary, _ = self.run_read('339')
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(out, {})
        self.assertIn('Public build 339. build 339 is already the public feed: nothing to promote', summary)

    def test_read_step_refuses_non_admins_before_picking(self):
        for actor, triggering in (('defleur-agents', None), ('someone', None), ('ghost', None), ('jdefleur', 'defleur-agents')):
            done, out, summary, log = self.run_read('341', actor=actor, triggering=triggering)
            self.assertEqual(done.returncode, 1, actor)
            self.assertEqual(out, {})
            self.assertIn('only a repository admin can promote a tester build early', summary)
            self.assertNotIn('releases', log)

    def test_read_step_refusals_fail_the_run(self):
        for chosen, words in (('338', 'not above public build 339'), ('350', 'is not a tester build'),
                              ('34x', 'must be a tester build number')):
            done, out, summary, _ = self.run_read(chosen)
            self.assertEqual(done.returncode, 1, chosen)
            self.assertEqual(out, {})
            self.assertIn(words, summary)

    def test_read_step_blocker_still_holds(self):
        done, out, summary, _ = self.run_read('341', blockers=2)
        self.assertEqual(done.returncode, 0)
        self.assertEqual(out, {})
        self.assertIn('HELD: 2 open release-blocker issue(s)', summary)

    def test_read_step_without_a_build_is_unchanged(self):
        # No input (schedule, or plain Run workflow): no permission lookup, the soak rule decides.
        for actor in ('github-actions[bot]', 'defleur-agents'):
            done, out, summary, log = self.run_read('', actor=actor)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(out, {})
            self.assertNotIn('permission', log)
            self.assertIn('WAITING: build 340 (0.8.29)', summary)
        done, out, _, _ = self.run_read('', live=338)
        self.assertEqual(out, {})

    def test_workflow_input_and_summary(self):
        text = PROMOTE.read_text()
        self.assertIn('  workflow_dispatch:\n    inputs:\n      build:\n', text)
        self.assertIn("default: ''", text)
        js = promote_jobs()
        self.assertIn("CHOSEN: ${{ github.event_name == 'workflow_dispatch' && inputs.build || '' }}", js['read'])
        self.assertNotIn('${{ inputs.build }}', text.split('\njobs:\n', 1)[1], 'never interpolate the input into a script')
        self.assertIn('early: ${{ steps.pick.outputs.early }}', js['read'])
        self.assertIn('EARLY: ${{ needs.read.outputs.early }}', js['promote'])
        promote = js['promote']
        self.assertIn('Promoted early by @$GITHUB_ACTOR (skipped the 72h soak)', promote)
        self.assertLess(promote.index('put mac/appcast.xml'), promote.index('Promoted early by'))
        self.assertIn('**Actions › Mac promote › Run workflow** with a build number', (ROOT / 'next/mac/DOWNLOADS.md').read_text())


class StageRelease(unittest.TestCase):
    def test_appcast_template_has_one_signature_placeholder(self):
        stage = stage_module()
        manifest = {'build': '310', 'arch': 'arm64', 'hostProtocol': 1, 'files': {}, 'guestPatch': None}
        text = stage.appcast_template('0.8.0', 310, manifest, 'https://downloads.example/mac/310/Wizard-310.zip', 1234)
        self.assertEqual(text.count(stage.PLACEHOLDER), 1)
        rss = X.fromstring(text.replace(stage.PLACEHOLDER, 'A' * 86 + '==').split('\n', 1)[1])
        ns = {'s': stage.SPARKLE_NS, 'w': stage.WIZARD_NS}
        item = rss.find('channel/item')
        self.assertEqual(item.find('s:version', ns).text, '310')
        self.assertEqual(item.find('s:shortVersionString', ns).text, '0.8.0')
        self.assertEqual(json.loads(item.find('w:contract', ns).text), manifest)
        enclosure = item.find('enclosure')
        self.assertEqual(enclosure.get('url'), 'https://downloads.example/mac/310/Wizard-310.zip')
        self.assertEqual(enclosure.get('length'), '1234')

    # try-wizard#126: releases that need a new download.
    ARGS = ('0.9.0', 330, {'build': '330', 'arch': 'arm64', 'hostProtocol': 1, 'files': {}, 'guestPatch': None},
            'https://downloads.example/mac/330/Wizard-330.zip', 1234)
    # appcast_template('0.9.0', 330, ...) as stage-release.py wrote it before try-wizard#126, byte for byte.
    BEFORE = ('<?xml version="1.0" encoding="utf-8"?>\n<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
              'xmlns:wizard="https://humanitylabs.co/wizard-updates/v1" version="2.0"><channel><title>WizardOS updates</title>'
              '<item><title>WizardOS 0.9.0</title><sparkle:version>330</sparkle:version><sparkle:shortVersionString>0.9.0'
              '</sparkle:shortVersionString><sparkle:minimumSystemVersion>14.0.0</sparkle:minimumSystemVersion>'
              '<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements><wizard:contract>{"arch":"arm64",'
              '"build":"330","files":{},"guestPatch":null,"hostProtocol":1}</wizard:contract><enclosure '
              'url="https://downloads.example/mac/330/Wizard-330.zip" type="application/octet-stream" length="1234" '
              'sparkle:edSignature="@ED_SIGNATURE@" /></item></channel></rss>\n')

    def test_without_manual_below_the_appcast_is_unchanged(self):
        stage = stage_module()
        self.assertEqual(stage.appcast_template(*self.ARGS), self.BEFORE)
        self.assertEqual(stage.appcast_template(*self.ARGS, manual_below=None), self.BEFORE)
        with tempfile.TemporaryDirectory(prefix='try-wizard-126-') as tmp:
            version = Path(tmp, 'version.json')
            version.write_text(json.dumps({'version': '0.9.0', 'build': 330}))
            self.assertIsNone(stage.manual_below(version, 330))
        # The release's own version.json, as committed, sets nothing.
        self.assertIsNone(stage.manual_below(stage.VERSION_FILE, 10 ** 6))

    def test_manual_below_makes_older_installs_download_the_new_dmg(self):
        stage = stage_module()
        text = stage.appcast_template(*self.ARGS, manual_below=328)
        self.assertEqual(text.count(stage.PLACEHOLDER), 1)
        item = X.fromstring(text.split('\n', 1)[1]).find('channel/item')
        ns = {'s': stage.SPARKLE_NS}
        self.assertEqual(item.find('s:informationalUpdate/s:belowVersion', ns).text, '328')
        self.assertEqual(item.find('link').text, 'https://www.aiwizards.com/downloads')
        # Newer installs still update by themselves: the signed enclosure stays.
        self.assertEqual(item.find('enclosure').get('url'), 'https://downloads.example/mac/330/Wizard-330.zip')
        self.assertEqual(item.find('s:version', ns).text, '330')
        # Nothing else in the item moved.
        trimmed = text.replace('<link>https://www.aiwizards.com/downloads</link><sparkle:informationalUpdate>'
                               '<sparkle:belowVersion>328</sparkle:belowVersion></sparkle:informationalUpdate>', '')
        self.assertEqual(trimmed, self.BEFORE)

    def test_manual_below_is_read_from_version_json_and_bounded(self):
        stage = stage_module()
        with tempfile.TemporaryDirectory(prefix='try-wizard-126-') as tmp:
            version = Path(tmp, 'version.json')
            version.write_text(json.dumps({'version': '0.9.0', 'build': 330, 'manualBelow': 330}))
            self.assertEqual(stage.manual_below(version, 330), 330)
            # Above its own build the release would tell its own installs to download it again.
            for bad in (331, 0, -1, '328', True, 328.0):
                version.write_text(json.dumps({'version': '0.9.0', 'build': 330, 'manualBelow': bad}))
                with self.assertRaises(AssertionError, msg=repr(bad)):
                    stage.manual_below(version, 330)

    def test_appcast_with_manual_below_signs_and_verifies(self):
        """sign_update signs the feed's bytes with Ed25519 and appends them in a comment; promote.yml checks that."""
        try:
            from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
        except ImportError:
            self.skipTest('python cryptography not installed')
        stage = stage_module()
        key = Ed25519PrivateKey.generate()
        archive_sig = base64.b64encode(key.sign(b'archive bytes')).decode()
        body = stage.appcast_template(*self.ARGS, manual_below=328).replace(stage.PLACEHOLDER, archive_sig).encode()
        signature = key.sign(body)
        signed = body + ('<!-- sparkle-signatures:\nedSignature: %s\nlength: %d\n-->\n'
                         % (base64.b64encode(signature).decode(), len(body))).encode()
        sig = re.search(rb'edSignature: (\S+)', signed.split(b'<!-- sparkle-signatures:')[1]).group(1)
        length = int(re.search(rb'length: (\d+)', signed).group(1))
        key.public_key().verify(base64.b64decode(sig), signed[:length])   # raises when it doesn't verify
        X.fromstring(signed[:length].split(b'\n', 1)[1])

    def test_critical_release_marks_the_feed_and_no_field_changes_nothing(self):
        # try-wizard#128: "critical": true in version.json -> <sparkle:criticalUpdate/>; without it, the same bytes.
        stage = stage_module()
        manifest = {'build': '326', 'arch': 'arm64', 'hostProtocol': 1, 'files': {}, 'guestPatch': None}
        args = ('0.8.15', 326, manifest, 'https://downloads.example/mac/326/Wizard-326.zip', 1234)
        plain = stage.appcast_template(*args)
        self.assertEqual(plain, stage.appcast_template(*args, critical=False))
        self.assertNotIn('criticalUpdate', plain)
        # Today's feed (before #128), byte for byte.
        self.assertEqual(plain, (
            '<?xml version="1.0" encoding="utf-8"?>\n<rss xmlns:sparkle="%s" xmlns:wizard="%s" version="2.0"><channel>'
            '<title>WizardOS updates</title><item><title>WizardOS 0.8.15</title><sparkle:version>326</sparkle:version>'
            '<sparkle:shortVersionString>0.8.15</sparkle:shortVersionString>'
            '<sparkle:minimumSystemVersion>14.0.0</sparkle:minimumSystemVersion>'
            '<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements><wizard:contract>%s</wizard:contract>'
            '<enclosure url="https://downloads.example/mac/326/Wizard-326.zip" type="application/octet-stream" '
            'length="1234" sparkle:edSignature="@ED_SIGNATURE@" /></item></channel></rss>\n'
        ) % (stage.SPARKLE_NS, stage.WIZARD_NS, json.dumps(manifest, sort_keys=True, separators=(',', ':'))))
        urgent = stage.appcast_template(*args, critical=True)
        self.assertEqual(urgent.count(stage.PLACEHOLDER), 1)
        item = X.fromstring(urgent.split('\n', 1)[1]).find('channel/item')
        found = item.find('s:criticalUpdate', {'s': stage.SPARKLE_NS})
        self.assertIsNotNone(found)
        self.assertEqual(len(found), 0)
        self.assertIsNone(found.get('{%s}version' % stage.SPARKLE_NS))   # critical for every older install
        self.assertEqual(urgent.replace('<sparkle:criticalUpdate />', ''), plain)

    def test_manual_below_and_critical_together(self):
        # try-wizard#126 and #128 in one release: both marks, each removable without touching the other.
        stage = stage_module()
        manifest = {'build': '330', 'arch': 'arm64', 'hostProtocol': 1, 'files': {}, 'guestPatch': None}
        args = ('0.9.0', 330, manifest, 'https://downloads.example/mac/330/Wizard-330.zip', 1234)
        both = stage.appcast_template(*args, manual_below=328, critical=True)
        item = X.fromstring(both.split('\n', 1)[1]).find('channel/item')
        ns = {'s': stage.SPARKLE_NS}
        self.assertIsNotNone(item.find('s:criticalUpdate', ns))
        self.assertEqual(item.find('s:informationalUpdate/s:belowVersion', ns).text, '328')
        self.assertEqual(both.replace('<sparkle:criticalUpdate />', ''), stage.appcast_template(*args, manual_below=328))

    def test_critical_is_read_from_version_json(self):
        stage = stage_module()
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / 'version.json'
            f.write_text('{"version": "0.8.15", "build": 326}')
            self.assertFalse(stage.critical(f))
            f.write_text('{"version": "0.8.15", "build": 326, "critical": true}')
            self.assertTrue(stage.critical(f))
            f.write_text('{"version": "0.8.15", "build": 326, "critical": "yes"}')
            with self.assertRaises(AssertionError):
                stage.critical(f)
        self.assertFalse(stage.critical(ROOT / 'next/mac/release/version.json'))

    def test_landing_page_names_the_new_dmg(self):
        page = stage_module().landing_page('0.8.0', 310, 'https://downloads.example/mac/310/Wizard-0.8.0.dmg',
                                           25_000_000, 'ab' * 32)
        self.assertIn('href="https://downloads.example/mac/310/Wizard-0.8.0.dmg"', page)
        self.assertIn('WizardOS 0.8.0', page)
        self.assertIn('build 310', page)
        self.assertIn('ab' * 32, page)
        # Miguel, 18 Dec 2026: the page says how the DMG installs (drag to Applications), nothing about a package.
        self.assertIn('drag WizardOS to Applications', page)
        self.assertNotIn('Install WizardOS', page)
        self.assertNotIn('home folder', page)


if __name__ == '__main__':
    unittest.main()
