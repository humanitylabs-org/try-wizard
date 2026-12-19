#!/usr/bin/env python3
"""Only a tester install (mac.sh beta, `defaults write org.humanitylabs.wizard.mvp testersChannel -bool YES`) moves
the guest to the For testers (`latest`) update channel, once, and never over a channel the owner chose (Miguel, 8 Dec
2026). Runs the real wizard-ctl `testers-channel` with a fake sudo/wam and pins the Host wiring.
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
ROOT = MAC.parents[1]
CTL = ROOT / 'next/guest/overlay/opt/wizard/bin/wizard-ctl'

# A fake `wam updates`: --channel X saves it to updates.json; no args prints status with the channel (default stable).
FAKE_WAM = r'''#!/bin/bash
f="$FAKE_HOME/updates.json"
echo "$*" >> "$FAKE_HOME/calls"
[ "$1" = updates ] || exit 0
if [ "$2" = --channel ]; then printf '{"channel": "%s"}\n' "$3" > "$f"; echo "{\"channel\": \"$3\"}"; exit 0; fi
c=stable; [ -s "$f" ] && c=$(sed -E 's/.*"channel": *"([a-z]+)".*/\1/' "$f")
printf '{"mode": "ask", "channel": "%s"}\n' "$c"
'''


class WizardCtlTestersChannel(unittest.TestCase):
    def run_ctl(self, cmd, updates_json=None):
        with tempfile.TemporaryDirectory() as d:
            b = Path(d) / 'bin'; b.mkdir()
            home = Path(d) / 'wizard-os'; home.mkdir()
            if updates_json is not None:
                (home / 'updates.json').write_text(updates_json)
            (b / 'sudo').write_text('#!/bin/bash\nshift 2\n'
                                    '[ "$1" = env ] && { shift; while [[ "$1" == *=* ]]; do shift; done; }\nexec "$@"\n')
            (b / 'wam').write_text(FAKE_WAM)
            for f in ('sudo', 'wam'):
                (b / f).chmod(0o755)
            # wizard-ctl's state dir is fixed (/home/wizard/.wizard-os); point it at the scratch home.
            src = CTL.read_text().replace('W=/home/wizard/.wizard-os', f'W={home}')
            ctl = Path(d) / 'wizard-ctl'; ctl.write_text(src); ctl.chmod(0o755)
            env = {**os.environ, 'PATH': f'{b}:{os.environ["PATH"]}', 'FAKE_HOME': str(home)}
            out = subprocess.run([str(ctl)], input=cmd + '\n', capture_output=True, text=True, env=env, timeout=20).stdout
            saved = (home / 'updates.json').read_text() if (home / 'updates.json').exists() else None
            calls = (home / 'calls').read_text() if (home / 'calls').exists() else ''
            return out, saved, calls

    def test_fresh_guest_joins_testers(self):
        out, saved, calls = self.run_ctl('testers-channel')
        self.assertEqual(json.loads(out)['channel'], 'latest')
        self.assertEqual(json.loads(saved)['channel'], 'latest')
        self.assertIn('updates --channel latest', calls)

    def test_mode_only_choice_still_joins(self):
        out, saved, _ = self.run_ctl('testers-channel', '{"mode": "auto"}\n')
        self.assertEqual(json.loads(out)['channel'], 'latest')

    def test_owner_choice_is_kept(self):
        out, saved, calls = self.run_ctl('testers-channel', '{"channel": "stable"}\n')
        self.assertEqual(json.loads(out)['channel'], 'stable')
        self.assertNotIn('--channel', calls)

    def test_status_alone_changes_nothing(self):
        out, saved, calls = self.run_ctl('update-status')
        self.assertEqual(json.loads(out)['channel'], 'stable')
        self.assertIsNone(saved)


class HostWiring(unittest.TestCase):
    def test_only_the_tester_key_sends_it_once(self):
        src = (MAC / 'Host/OSUpdates.swift').read_text()
        self.assertIn('UserDefaults(suiteName: WizardShared.appBundleID) ?? .standard).bool(forKey: "testersChannel")', src)
        i = src.index('private func joinTestersOnce()')
        body = src[i:src.index('\n    }\n', i)]
        self.assertIn('guard Self.testersChannel, Self.journal()["testersChannel"] == nil else { return }', body)
        self.assertIn('vm.control("testers-channel"', body)
        tick = src[src.index('private func tick()'):src.index('vm.control("update-inbox")')]
        self.assertIn('joinTestersOnce()', tick)
        # The flag survives the journal reset every update makes.
        self.assertIn('if let t = old["testersChannel"] { fresh["testersChannel"] = t }', src)

    def test_fresh_install_guest_update_carries_wizard_ctl(self):
        self.assertIn("'opt/wizard/bin/wizard-ctl',", (ROOT / 'next/guest/build-code-payload.py').read_text())


class FirstSetupEndsOnTheShownRelease(unittest.TestCase):
    """A fresh install ends on exactly the WizardOS release whose setup page the Mac showed (Miguel, 8 Dec 2026: the
    page was 0.3.710's, the Wizard stayed on the disk's 0.3.707)."""
    app = (MAC / 'App/main.swift').read_text()
    host = (MAC / 'Host/OSUpdates.swift').read_text()
    shared = (MAC / 'Shared/EarlySetup.swift').read_text()

    def test_page_fetch_records_the_release_it_resolved(self):
        f = self.shared.split('public static func fetch(', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('recordShown(cache, version: version, commit: commit)', f)
        self.assertLess(f.index('recordShown('), f.index('if let page = cached('))   # cached pages count too
        self.assertIn('static let shownFile = ".shown-release.json"', self.shared)   # dot: kept by install()'s clean-up

    def test_request_carries_the_shown_release(self):
        b = self.app.split('static func markTesterFirstSetupUpdate() {', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('WizardSetupPageSource.shownRelease(WizardEarlySetup.pageCache) { f["release"] = shown }', b)

    def test_target_rule(self):
        # wizard-os#1746: the newer of the shown page's release and the channel's (cases in Tests/OSUpdateVerdict).
        b = self.host.split('static func firstSetupTarget(', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('WizardOSUpdateVerdict.firstSetupTarget(shown: shown, channel: channel, installed: installed)', b)
        v = (MAC / 'Shared/OSUpdateVerdict.swift').read_text()
        r = v.split('static func firstSetupTarget(', 1)[1].split('\n    }\n', 1)[0]
        self.assertNotIn('shown ?? channel', r)
        self.assertIn('for v in known.dropFirst() where newer(v, than: want) { want = v }', r)
        self.assertIn('return installed.isEmpty || newer(want, than: installed) ? want : nil', r)

    def test_install_asks_for_exactly_the_target(self):
        b = self.host.split('private func install(kind: String) {', 1)[1].split('\n    }\n', 1)[0]
        self.assertIn('kind == "first-setup" && Self.isVersion(target) ? "update-to \\(target)" : "update-now"', b)
        self.assertIn('== "unknown"', b)   # a guest without update-to: Update now instead


class WizardUpdateTo(unittest.TestCase):
    """wizard-ctl update-to <version> -> wizard-update-to: the App Manager's updates.apply(target=<version>)."""
    script = ROOT / 'next/guest/overlay/opt/wizard/bin/wizard-update-to'

    def run_it(self, version, installed='0.3.707', mirror_has=True):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            pkg = d / 'wam'; pkg.mkdir()
            (pkg / '__init__.py').write_text('')
            (pkg / 'updates.py').write_text(
                'import json, os\n'
                f'def _key(v): return tuple(int(x) for x in v.split("."))\n'
                f'def status(fresh=False): return {{"installed": {installed!r}}}\n'
                'def apply(target=None, anyway=False):\n'
                '    open(os.environ["CALLS"], "a").write(f"{target} {anyway}\\n"); return {"started": True}\n')
            launcher = d / 'wam-launcher'
            launcher.write_text(f'#!/usr/bin/env bash\ncd "{d}" && exec "python3" -m wam "$@"\n')
            b = d / 'bin'; b.mkdir()
            (b / 'curl').write_text('#!/bin/bash\n' + ('exit 0\n' if mirror_has else 'exit 22\n')); (b / 'curl').chmod(0o755)
            env = {**os.environ, 'PATH': f'{b}:{os.environ["PATH"]}', 'WAM_LAUNCHER': str(launcher),
                   'CALLS': str(d / 'calls'), 'UPDATE_TO_WAIT': '0'}
            out = subprocess.run(['bash', str(self.script), version], capture_output=True, text=True, env=env, timeout=30).stdout
            calls = (d / 'calls').read_text() if (d / 'calls').exists() else ''
            return json.loads(out.strip().splitlines()[-1]), calls

    def test_installs_exactly_the_version(self):
        out, calls = self.run_it('0.3.710')
        self.assertTrue(out['started'])
        self.assertEqual(calls, '0.3.710 True\n')

    def test_never_backwards(self):
        out, calls = self.run_it('0.3.700')
        self.assertFalse(out['started'])
        self.assertEqual(calls, '')

    def test_waits_for_the_mirror(self):
        out, calls = self.run_it('0.3.710', mirror_has=False)
        self.assertIn('not in the release mirror', out['error'])
        self.assertEqual(calls, '')

    def test_rejects_non_versions(self):
        out, _ = self.run_it('0.3.710; rm -rf /')
        self.assertIn('error', out)

    def test_wizard_ctl_routes_it(self):
        ctl = CTL.read_text()
        self.assertIn('/opt/wizard/bin/wizard-update-to "$arg1"', ctl)
        self.assertIn("'opt/wizard/bin/wizard-update-to',", (ROOT / 'next/guest/build-code-payload.py').read_text())


class TesterFirstSetupUpdate(unittest.TestCase):
    """Every fresh install: the newest WizardOS of the guest's channel goes on before first setup (the phone joins it)."""
    app = (MAC / 'App/main.swift').read_text()
    host = (MAC / 'Host/OSUpdates.swift').read_text()

    def body(self, src, sig):
        i = src.index(sig)
        return src[i:src.index('\n    }\n', i)]

    def test_every_fresh_install_writes_the_request(self):
        b = self.body(self.app, 'static func markTesterFirstSetupUpdate()')
        self.assertNotIn('testersChannel', b)
        self.assertIn('"state": "wanted"', b)
        # Written in one place only: right after a fresh disk is installed.
        self.assertEqual(self.app.count('Self.markTesterFirstSetupUpdate()'), 1)
        self.assertIn('WizardUpdater.markFreshInstall(unpackedDisk: self.installer.unpackedDisk)\n                Self.markTesterFirstSetupUpdate()', self.app)
        self.assertEqual(self.app.count('"wanted"'), 2)   # the write and the hold

    def test_setup_waits_only_while_wanted_or_running_and_at_most_40_min(self):
        b = self.body(self.app, 'static func holdForTesterUpdate()')
        self.assertIn('s == "wanted" || s == "running"', b)
        self.assertIn('< 40 * 60', b)
        i = self.app.index('if Self.holdForTesterUpdate() {')
        self.assertLess(i, self.app.index('self.openSetupAfterInstall()', i))
        w = self.body(self.app, 'private func waitForTesterUpdate(')
        self.assertIn('else { self.connectLocal() }', w)

    def test_host_acts_only_on_the_request(self):
        b = self.body(self.host, 'private func firstSetupUpdateOnce()')
        self.assertIn('guard f["state"] as? String == "wanted" else { return false }', b)
        self.assertNotIn('c == "latest"', b)   # no longer needs the For testers channel
        self.assertIn('if Self.testersChannel, Self.journal()["testersChannel"] == nil, now - seen < 2 * 60 { return true }', b)
        self.assertIn('self.run(kind: "first-setup", target: target)', b)
        # Not Automatic's question (a fresh box is on Ask me, so it never named a release: Miguel's Mac, 8 Dec).
        self.assertNotIn('vm.control("update-check"', b)
        self.assertIn('vm.control("update-status"', b)
        self.assertIn('let shown = (f["release"] as? String)', b)
        self.assertIn('now - seen > 10 * 60', b)
        self.assertIn('setFirstSetup("wanted", extra: ["seen": now])', b)
        tick = self.body(self.host, 'private func tick()')
        self.assertIn('joinTestersOnce()\n        if firstSetupUpdateOnce() { return }', tick)
        fin = self.body(self.host, 'private func finish(result: String, reason: String?)')
        self.assertIn('["state"] as? String == "running" { finishFirstSetup(', fin)
        s = self.body(self.host, 'private func setFirstSetup(')
        self.assertIn('guard f["state"] != nil else { return }', s)   # never creates the file

    def test_hold_rule(self):
        # The Swift rule, mirrored: no file (every plain install) never holds.
        def hold(f, now):
            s = f.get('state')
            return s in ('wanted', 'running') and isinstance(f.get('at'), (int, float)) and now - f['at'] < 2400
        self.assertFalse(hold({}, 1000))
        self.assertTrue(hold({'state': 'wanted', 'at': 1000}, 1100))
        self.assertTrue(hold({'state': 'running', 'at': 1000}, 3000))
        self.assertFalse(hold({'state': 'running', 'at': 1000}, 3500))
        self.assertFalse(hold({'state': 'done', 'at': 1000}, 1100))


if __name__ == '__main__':
    unittest.main()
