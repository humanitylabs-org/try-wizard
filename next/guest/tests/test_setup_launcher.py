#!/usr/bin/env python3
"""wizard-setup-start, run for real: WizardOS's copy of the setup page first, the copy an older disk carried until
WizardOS installs one, and the switch from the disk copy only once setup is done or idle (never mid-setup).

The launcher runs as a real process against temporary folders; the two "servers" are tiny scripts that record which
copy ran. No VM, systemd or Wizard needed."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

LAUNCHER = Path(__file__).resolve().parents[1] / "overlay/opt/wizard/bin/wizard-setup-start"
FAKE = "import os, sys, time\nopen(os.environ['RAN'], 'a').write(sys.argv[0] + '\\n')\ntime.sleep(3600)\n"


class Launcher(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        t = Path(self.tmp.name)
        self.t, self.ran = t, t / "ran.log"
        (t / "env").write_text(f"export WIZARD_ROOT={t / 'state'}\n")
        (t / "state").mkdir()
        self.disk = t / "disk"
        self.share = t / "share"
        self.current = self.share / "current"
        self.proc = None

    def tearDown(self):
        if self.proc and self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        subprocess.run(["pkill", "-f", str(self.t)], capture_output=True)

    def make_disk(self):
        self.disk.mkdir()
        (self.disk / "server.py").write_text(FAKE)

    def make_current(self, commit="a" * 40):
        d = self.share / commit
        (d / "static").mkdir(parents=True)
        (d / "server.py").write_text(FAKE)
        (d / "static/index.html").write_text("<p>wizardos</p>")
        (d / "wizard-setup.json").write_text(json.dumps({"commit": commit}))
        tmp = self.share / ".current.tmp"
        tmp.symlink_to(commit)
        os.replace(tmp, self.current)

    def start(self, idle=600):
        env = {**os.environ, "WIZARD_ENV_FILE": str(self.t / "env"), "WIZARD_SETUP_CURRENT": str(self.current),
               "WIZARD_SETUP_DISK": str(self.disk), "WIZARD_SETUP_PYTHON": sys.executable, "SETUP_CHECK": "0.2",
               "SETUP_IDLE": str(idle), "RAN": str(self.ran)}
        self.proc = subprocess.Popen(["bash", str(LAUNCHER)], env=env, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)

    def runs(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        last = []
        while time.monotonic() < deadline:
            last = self.ran.read_text().split() if self.ran.exists() else []
            time.sleep(0.1)
        return last

    def setup_state(self, **state):
        (self.t / "state/setup.json").write_text(json.dumps(state))

    def test_wizardos_copy_wins(self):
        self.make_disk()
        self.make_current()
        self.start()
        self.assertEqual(self.runs(1.5), [str(self.current / "server.py")])

    def test_old_disk_runs_its_own_copy(self):
        self.make_disk()
        self.start()
        self.assertEqual(self.runs(1.5), [str(self.disk / "server.py")])

    def test_old_disk_switches_once_wizardos_installs_and_setup_is_done(self):
        self.make_disk()
        self.setup_state(name="Merlin", done=True)
        self.start()
        time.sleep(0.8)
        self.make_current()
        self.assertEqual(self.runs(2.5), [str(self.disk / "server.py"), str(self.current / "server.py")])
        self.assertIsNone(self.proc.poll(), "keeps serving")

    def test_old_disk_never_switches_mid_setup(self):
        self.make_disk()
        self.setup_state(name="Merlin", step="5", bring="done")     # just saved, past the early answers: the owner is on it
        self.start(idle=600)
        time.sleep(0.8)
        self.make_current()
        self.assertEqual(self.runs(2.0), [str(self.disk / "server.py")])

    def test_old_disk_switches_while_only_early_answers_are_in(self):
        # try-wizard#376: the Mac handed over name and brain while WizardOS installed; nothing done in the VM yet.
        self.make_disk()
        self.setup_state(name="Merlin", step="3", brain={"kind": "private"}, verified=True)
        self.start(idle=600)
        time.sleep(0.8)
        self.make_current()
        self.assertEqual(self.runs(2.5), [str(self.disk / "server.py"), str(self.current / "server.py")])

    def test_old_disk_switches_after_setup_went_idle(self):
        self.make_disk()
        self.setup_state(name="Merlin", step="2")
        old = time.time() - 3600
        os.utime(self.t / "state/setup.json", (old, old))
        self.start(idle=600)
        time.sleep(0.8)
        self.make_current()
        self.assertEqual(self.runs(2.5)[-1], str(self.current / "server.py"))

    def test_stop_stops_the_disk_copy_too(self):
        self.make_disk()
        self.start()
        self.runs(1.0)
        self.proc.send_signal(signal.SIGTERM)
        self.assertEqual(self.proc.wait(5), 0)
        left = subprocess.run(["pgrep", "-f", str(self.disk / "server.py")], capture_output=True, text=True).stdout
        self.assertEqual(left.strip(), "", "systemd stop must not leave the old server holding the port")

    def test_nothing_yet_waits_instead_of_exiting(self):
        self.start()
        time.sleep(1.0)
        self.assertIsNone(self.proc.poll(), "no exit: systemd's start limit must never give up on the front door")
        self.make_current()
        self.assertEqual(self.runs(4.5), [str(self.current / "server.py")])


if __name__ == "__main__":
    unittest.main(verbosity=2)
