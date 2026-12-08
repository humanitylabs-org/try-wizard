#!/usr/bin/env python3
"""A Mac app update keeps the front door (setup page) working, without carrying the page.

The setup page is WizardOS's (humanitylabs-org/wizard-setup, pinned in the WizardOS release, installed by `wam setup-page`
at ~wizard/.local/share/wizard-setup/current). The Mac app's code-only guest update carries only the launcher, which
runs WizardOS's copy and, on a disk that has none yet, the copy that disk carried (/opt/wizard/setup)."""
import ast, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GUEST = ROOT / 'next/guest'
LAUNCHER = GUEST / 'overlay/opt/wizard/bin/wizard-setup-start'


def code_paths():
    tree = ast.parse((GUEST / 'build-code-payload.py').read_text())
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign) and any(getattr(t, 'id', '') == 'CODE' for t in node.targets):
            return {elt.value for elt in node.value.elts}
    raise AssertionError('no CODE list in build-code-payload.py')


class UpgradeKeepsFrontDoor(unittest.TestCase):
    def test_payload_carries_the_launcher_not_the_page(self):
        paths = code_paths()
        self.assertIn('opt/wizard/bin/wizard-setup-start', paths)
        self.assertNotIn('opt/wizard/setup', paths)
        self.assertFalse((GUEST / 'overlay/opt/wizard/setup').exists(), 'the page lives in wizard-setup now')

    def test_launcher_prefers_wizardos_copy_then_the_disk_copy(self):
        # Behaviour (real processes): next/guest/tests/test_setup_launcher.py. Here: the paths it uses on a guest.
        text = LAUNCHER.read_text()
        self.assertLess(text.index('exec "$PY" "$CURRENT/server.py"'), text.index('"$PY" "$DISK/server.py" &'))
        self.assertIn('/home/wizard/.local/share/wizard-setup/current}', text)
        self.assertIn('DISK=${WIZARD_SETUP_DISK:-/opt/wizard/setup}', text)
        self.assertNotIn('exit 1', text, 'waits for WizardOS instead of tripping systemd\'s start limit')

    def test_new_disks_get_the_page_from_wizardos(self):
        prov = (GUEST / 'overlay/opt/wizard/bin/wizard-provision').read_text()
        self.assertIn('wam setup-page || fail', prov)
        self.assertIn('no setup page at', prov)


if __name__ == '__main__':
    unittest.main()
