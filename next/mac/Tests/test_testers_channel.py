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
        self.assertIn('WizardUpdater.markFreshInstall()\n                Self.markTesterFirstSetupUpdate()', self.app)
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
        self.assertIn('self.run(kind: "manual", target: target)', b)
        self.assertIn('now - seen > 10 * 60', b)
        self.assertIn('setFirstSetup("wanted", extra: ["seen": now])', b)
        tick = self.body(self.host, 'private func tick()')
        self.assertIn('joinTestersOnce()\n        if firstSetupUpdateOnce() { return }', tick)
        fin = self.body(self.host, 'private func finish(result: String, reason: String?)')
        self.assertIn('["state"] as? String == "running" { setFirstSetup("done") }', fin)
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
