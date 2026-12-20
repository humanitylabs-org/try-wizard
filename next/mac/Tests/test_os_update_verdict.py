#!/usr/bin/env python3
"""try-wizard#412: the Mac's WizardOS update checks, covered on Linux.

- next/guest/fresh-guest-scenarios/update_verdict.py (the update-now scenario's verdict) decides every case in
  Tests/OSUpdateVerdict/cases.json as the Mac must; the Swift twin (Shared/OSUpdateVerdict.swift) is tested on the same
  cases in Tests/OSUpdateVerdict.
- Host/OSUpdates.swift uses that verdict: it waits for the detached installer before judging, and a broken release
  still rolls back with its reason in host.log (`WizardOS update failed: <reason>`).
- UPDATE-CHECKS.md lists every reason the Mac can roll back for, with where it is covered.
"""
import importlib.util
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]
ROOT = MAC.parents[1]
VERDICT = ROOT / "next/guest/fresh-guest-scenarios/update_verdict.py"
CASES = json.loads((MAC / "Tests/OSUpdateVerdict/cases.json").read_text())
SWIFT = (MAC / "Shared/OSUpdateVerdict.swift").read_text()
HOST = (MAC / "Host/OSUpdates.swift").read_text()
DOC = (MAC / "UPDATE-CHECKS.md").read_text()

spec = importlib.util.spec_from_file_location("update_verdict", VERDICT)
assert spec and spec.loader
v = importlib.util.module_from_spec(spec)
spec.loader.exec_module(v)


def test_cases():
    assert len(CASES["cases"]) > 8
    assert v.START_GRACE == CASES["start_grace"]
    assert f"startGrace: TimeInterval = {CASES['start_grace'] // 60} * 60" in SWIFT
    for c in CASES["cases"]:
        done = v.finished(c["status"], c["target"], c["saw_installing"], c["quiet_for"])
        assert done == c["finished"], c["name"]
        if done:
            assert v.install_problem(c["status"], c["target"]) == c.get("problem"), c["name"]


def test_right_after_start_is_not_the_end():
    # The real answer right after `wam updates --apply` (wizard-app-manager status(), reproduced on 17 Dec 2026):
    # the old release, nothing installing. The old monitor judged it at once and rolled back.
    st = {"installed": "0.3.763", "latest": "0.3.765", "installing": False, "failed": False, "interrupted": False,
          "receipt": "pinned"}
    assert not v.finished(st, "0.3.765", False, 0)
    assert v.finished(st, "0.3.765", False, 180)
    assert v.install_problem(st, "0.3.765") == "WizardOS reports 0.3.763 instead of 0.3.765."
    # Mid-install, the installer's needs_owner moment reads the same; the quiet clock restarts at each "installing".
    assert not v.finished(st, "0.3.765", True, 15)
    assert v.finished({**st, "failed": True}, "0.3.765", True, 15)
    assert not v.finished({**st, "failed": True}, "0.3.765", False, 15)


def test_drift_is_a_good_update_and_mismatch_is_not():
    # The real read-back of a good 0.3.846 -> 0.3.848 update on a stock Runtipi guest (17 Dec 2026): every core check
    # passed, only the store's source commits of shell and agent-service differed ("drift"). The Mac rolled it back.
    good = {"installed": "0.3.848", "latest": "0.3.848", "installing": False, "failed": False, "interrupted": False,
            "receipt": "drift"}
    assert v.finished(good, "0.3.848", True, 0) and v.install_problem(good, "0.3.848") is None
    for receipt in ("mismatch", "install-failed", "unpinned", "unavailable"):
        assert v.install_problem({**good, "receipt": receipt}, "0.3.848"), receipt
    assert 'static let goodReceipts: Set<String> = ["pinned", "drift"]' in SWIFT
    assert v.GOOD_RECEIPTS == ("pinned", "drift")


def test_cli_judge_and_finished():
    with tempfile.TemporaryDirectory(dir="/tmp") as d:
        f = Path(d) / "st.json"
        f.write_text(json.dumps({"installed": "0.3.765", "installing": False, "receipt": "pinned"}))
        ok = subprocess.run([sys.executable, str(VERDICT), "judge", str(f), "0.3.765", "200"], capture_output=True, text=True)
        assert ok.returncode == 0 and ok.stdout.startswith("UPDATE_NOW_OK"), ok.stdout
        bad = subprocess.run([sys.executable, str(VERDICT), "judge", str(f), "0.3.765", "000"], capture_output=True, text=True)
        assert bad.returncode == 1 and "didn't answer" in bad.stdout, bad.stdout
        f.write_text(json.dumps({"installed": "0.3.765", "installing": False, "receipt": "drift"}))
        drift = subprocess.run([sys.executable, str(VERDICT), "judge", str(f), "0.3.765", "200"], capture_output=True, text=True)
        assert drift.returncode == 0 and drift.stdout.startswith("UPDATE_NOW_OK"), drift.stdout
        f.write_text(json.dumps({"installed": "0.3.765", "installing": False, "receipt": "unavailable"}))
        half = subprocess.run([sys.executable, str(VERDICT), "judge", str(f), "0.3.765", "200"], capture_output=True, text=True)
        assert half.returncode == 1 and "read back as unavailable" in half.stdout, half.stdout
        f.write_text(json.dumps({"installed": "0.3.763", "installing": False, "receipt": "pinned"}))
        early = subprocess.run([sys.executable, str(VERDICT), "finished", str(f), "0.3.765", "0", "15"])
        late = subprocess.run([sys.executable, str(VERDICT), "finished", str(f), "0.3.765", "0", "200"])
        assert (early.returncode, late.returncode) == (1, 0)


def test_tailscale_step_cases():
    # try-wizard#461: only the guest Tailscale step's `failed` rolls back; an older guest (no answer) goes on.
    assert len(CASES["tailscale_cases"]) > 5
    for c in CASES["tailscale_cases"]:
        assert v.tailscale_problem(c["answer"]) == c.get("problem"), c["name"]
    assert '("tailscale didn\'t come back", "tailscale")' in SWIFT.split("reasonCodes")[1].split("(\"installer said")[0]
    # The Mac runs it after the read-back passed and before the window check, and rolls back on `failed`.
    i, t, w = (HOST.index(x) for x in ("WizardOSUpdateVerdict.installProblem(st, target: target, osName:",
                                       'vm.control("tailscale-update \\(installed ?? "-")"',
                                       "self.restore(WizardOSUpdateVerdict.windowProblem(installed: installed))"))
    assert i < t and w < t   # probe() is declared before the step that starts it
    assert "if let why = WizardOSUpdateVerdict.tailscaleProblem(res) { self.restore(why); return }" in HOST
    assert "timeout: WizardOSUpdateVerdict.tailscaleWait" in HOST
    # Switch TailscaleUpdate (off by default): off skips the step and the window check runs as before.
    shared = (MAC / "Shared/Shared.swift").read_text()
    assert 'defaults?.bool(forKey: "TailscaleUpdate") ?? false' in shared
    g = HOST.index("guard WizardShared.tailscaleUpdateOn else {")
    assert w < g < t and "probe(); return" in HOST[g:t]
    with tempfile.TemporaryDirectory() as d:
        st, ts = Path(d) / "st.json", Path(d) / "ts.json"
        st.write_text(json.dumps({"installed": "0.3.890", "installing": False, "failed": False, "receipt": "pinned"}))
        ts.write_text(json.dumps({"state": "failed", "reason": "Tailscale's node identity changed during its update"}))
        bad = subprocess.run([sys.executable, str(VERDICT), "judge", str(st), "0.3.890", "200", str(ts)],
                             capture_output=True, text=True)
        assert bad.returncode == 1 and "Tailscale didn't come back" in bad.stdout, bad.stdout
        ts.write_text(json.dumps({"state": "updated"}))
        good = subprocess.run([sys.executable, str(VERDICT), "judge", str(st), "0.3.890", "200", str(ts)])
        old = subprocess.run([sys.executable, str(VERDICT), "judge", str(st), "0.3.890", "200"])
        assert (good.returncode, old.returncode) == (0, 0)


def test_host_uses_the_verdict_and_still_rolls_back_with_its_reason():
    assert "WizardOSUpdateVerdict.finished(st, target:" in HOST
    assert "sawInstalling = true; lastInstalling = Date()" in HOST
    assert "quietFor: Date().timeIntervalSince(lastInstalling)" in HOST
    assert "if let why = WizardOSUpdateVerdict.installProblem(st, target: target, osName: WizardOSName.text) {\n            restore(why); return" in HOST
    assert 'log("WizardOS update failed: \\(reason)")' in HOST
    assert "self.restore(WizardOSUpdateVerdict.windowProblem(installed: installed))" in HOST
    build = (MAC / "build.sh").read_text()
    assert "Shared/OSUpdateVerdict.swift Host/OSUpdates.swift" in build
    assert 'sources: ["OSUpdateVerdict.swift"]' in (MAC / "Package.swift").read_text()


def test_every_reason_is_listed_in_update_checks():
    codes = set(re.findall(r'\("[^"]+", "([a-z]+)"\)', SWIFT.split("reasonCodes")[1].split("static func reasonCode")[0]))
    assert len(codes) > 10, codes
    for code in sorted(codes):
        assert f"`{code}`" in DOC, f"UPDATE-CHECKS.md does not list the reason code {code}"
    assert "update_verdict.py" in (ROOT / "next/guest/fresh-guest-scenarios/update-now.sh").read_text()


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("test_os_update_verdict: ok")
