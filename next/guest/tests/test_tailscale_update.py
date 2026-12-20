#!/usr/bin/env python3
"""try-wizard#461: wizard-tailscale-update keeps the Mac guest's Tailscale at the release's minimum, safely.

A fake `tailscale`, `apt-get`, `systemctl` and `curl` (one state file) stand in for a signed-in guest, so the paths a
real tailnet needs (Running, node identity, Serve, the phone link) are covered here. The real Debian package path
(1.98.10 -> 1.106.6 from pkgs.tailscale.com, only `tailscale` changed) was run in a debian:trixie systemd container.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
SCRIPT = GUEST / "overlay/opt/wizard/bin/wizard-tailscale-update"
CTL = (GUEST / "overlay/opt/wizard/bin/wizard-ctl").read_text()
PAYLOAD = (GUEST / "build-code-payload.py").read_text()

FAKE = r'''#!/usr/bin/env python3
import json, os, sys
st_path, log = os.environ["FAKE_STATE"], os.environ["FAKE_LOG"]
st = json.load(open(st_path))
name, args = os.path.basename(sys.argv[0]), sys.argv[1:]
open(log, "a").write(" ".join([name, *args]) + "\n")
def save(): json.dump(st, open(st_path, "w"))
if name == "tailscale":
    if args[:1] == ["version"]:
        print(st["version"]); print("  tailscale commit: x")
    elif args[:1] == ["status"]:
        print(json.dumps({"BackendState": st["state"], "Self": {"ID": st["id"], "PublicKey": st["key"],
                                                                "DNSName": "box.tail1.ts.net."}}))
    elif args[:1] == ["debug"]:
        print(json.dumps({"OperatorUser": st["operator"], "AutoUpdate": {"Apply": None}}))
    elif args[:2] == ["serve", "status"]:
        print(json.dumps(st["serve"]))
    else:
        sys.exit(1)
elif name == "apt-get":
    if "update" in args:
        sys.exit(st.get("update_rc", 0))
    if "-s" in args:
        for p in st.get("plan", ["tailscale"]):
            print(f"Inst {p} [old] (new repo [arm64])"); print(f"Conf {p} (new repo [arm64])")
    else:
        if st.get("install_rc"):
            sys.exit(st["install_rc"])
        st["version"] = st["new_version"]; save()
elif name == "systemctl":
    if args == ["restart", "tailscaled"]:
        st.update(st.get("after_restart", {})); save()
elif name == "curl":
    print("200" if st.get("link") else "000")
'''


def run(state: dict, *args, env=None):
    with tempfile.TemporaryDirectory() as d:
        d = Path(d)
        (d / "bin").mkdir()
        for n in ("tailscale", "apt-get", "systemctl", "curl"):
            (d / "bin" / n).write_text(FAKE)
            (d / "bin" / n).chmod(0o755)
        if state.get("absent"):
            (d / "bin" / "tailscale").unlink()
        (d / "state.json").write_text(json.dumps(state))
        (d / "tailscale.list").write_text("deb https://pkgs.tailscale.com/stable/debian trixie main\n")
        # A box running this test may have a real tailscale in /usr/bin: the absent case sees only the fakes.
        path = str(d / "bin") if state.get("absent") else f"{d / 'bin'}:/usr/bin:/bin"
        e = {**os.environ, "PATH": path, "FAKE_STATE": str(d / "state.json"),
             "FAKE_LOG": str(d / "log"), "WIZARD_TS_SOURCE_LIST": str(d / "tailscale.list"),
             "WIZARD_RELEASE_RECORD_URL": str(d / "{v}.json"), "WIZARD_HOST_MINIMUMS_URL": str(d / "host-minimums.json"), "WIZARD_TS_RUNNING_WAIT": "1",
             "WIZARD_TS_LINK_WAIT": "1", "WIZARD_TS_POLL": "0.2", **(env or {})}
        if state.get("record") is not None:
            (d / "0.3.900.json").write_text(json.dumps(state["record"]))
        if state.get("minimums") is not None:
            (d / "host-minimums.json").write_text(json.dumps(state["minimums"]))
        if state.get("no_source"):
            (d / "tailscale.list").unlink()
        p = subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True, env=e, timeout=60)
        assert p.returncode == 0, p.stderr
        log = (d / "log").read_text().splitlines() if (d / "log").exists() else []
        return json.loads(p.stdout), log, json.loads((d / "state.json").read_text())


BASE = {"version": "1.98.10", "new_version": "1.106.6", "state": "Running", "id": "n1", "key": "nodekey:a",
        "operator": "wizard", "serve": {"TCP": {"443": {"HTTPS": True}}, "Web": {"box:443": {"/": "x"}}},
        "link": True}


def test_older_guest_is_upgraded_and_comes_back_the_same():
    out, log, st = run(dict(BASE), "0.3.900")
    assert out == {"state": "updated", "min": "1.104.4", "before": "1.98.10", "after": "1.106.6"}, out
    apt = [ln for ln in log if ln.startswith("apt-get")]
    assert len(apt) == 3 and all("Dir::Etc::sourceparts=-" in ln and "tailscale.list" in ln for ln in apt), apt
    assert apt[2].split()[-1] == "tailscale" and "--only-upgrade" in apt[2]
    assert not any(w in ln.split() for ln in apt for w in ("upgrade", "dist-upgrade", "full-upgrade")), apt
    assert "systemctl restart tailscaled" in log and "systemctl start wizard-local-routes.service" in log
    # Tailscale's settings are never written: no set/up/serve/funnel/login, no auth key.
    ts = [ln for ln in log if ln.startswith("tailscale ")]
    assert all(ln.split()[1] in ("version", "status", "debug", "serve") for ln in ts), ts
    assert all(ln.startswith("tailscale serve status") for ln in ts if ln.split()[1] == "serve"), ts


def test_current_guest_is_left_alone():
    out, log, _ = run({**BASE, "version": "1.104.4"}, "0.3.900")
    assert out["state"] == "current" and not any(ln.startswith(("apt-get", "systemctl")) for ln in log), log


def test_minimum_comes_from_the_release_record_but_never_below_the_floor():
    out, _, _ = run({**BASE, "version": "1.106.6", "record": {"tailscale_min": "1.108.0"}, "new_version": "1.108.2"},
                    "0.3.900")
    assert (out["state"], out["min"], out["after"]) == ("updated", "1.108.0", "1.108.2"), out
    out, log, _ = run({**BASE, "version": "1.100.0", "record": {"tailscale_min": "1.90.0"}}, "0.3.900")
    assert (out["state"], out["min"]) == ("updated", "1.104.4"), out
    out, _, _ = run({**BASE, "record": {"tailscale_min": "1.200.0"}}, "0.3.900")
    assert (out["state"], out["after"]) == ("behind", "1.106.6"), out   # upgraded, but the repo has nothing at 1.200
    out, _, _ = run(dict(BASE), "not a version")
    assert out["min"] == "1.104.4"
    # The Linux side's minimums file counts too (wizard-app-manager#1757), as a string or {"min": ...}.
    for hm in ({"tailscale": "1.106.0"}, {"tailscale": {"min": "1.106.0"}}):
        out, _, _ = run({**BASE, "minimums": hm, "record": {"tailscale_min": "1.105.0"}}, "0.3.900")
        assert (out["state"], out["min"]) == ("updated", "1.106.0"), out
    out, _, _ = run({**BASE, "minimums": {"tailscale": "junk"}}, "0.3.900")
    assert out["min"] == "1.104.4", out


def test_tailscaled_not_back_in_time_fails_once():
    out, log, _ = run({**BASE, "after_restart": {"state": "Starting"}}, "0.3.900")
    assert out["state"] == "failed" and "Starting, not Running" in out["reason"], out
    assert log.count("systemctl restart tailscaled") == 1   # no retry loop


def test_identity_operator_or_serve_changed_fails():
    for change, what in (({"id": "n2"}, "node identity"), ({"key": "nodekey:b"}, "node key"),
                         ({"operator": ""}, "operator"), ({"serve": {}}, "Serve config")):
        out, _, _ = run({**BASE, "after_restart": change}, "0.3.900")
        assert out["state"] == "failed" and what in out["reason"], (change, out)


def test_phone_link_that_answered_before_must_answer_again():
    out, _, _ = run({**BASE, "after_restart": {"link": False}}, "0.3.900")
    assert out["state"] == "failed" and "phone link" in out["reason"], out
    # A link that never answered (no HTTPS certificate on this tailnet) isn't held against the update.
    out, _, _ = run({**BASE, "link": False}, "0.3.900")
    assert out["state"] == "updated", out


def test_not_signed_in_guest_only_needs_its_old_state_back():
    out, _, _ = run({**BASE, "state": "NeedsLogin", "link": False}, "0.3.900")
    assert out["state"] == "updated", out


def test_nothing_changes_when_apt_would_touch_more_or_cannot_run():
    out, log, st = run({**BASE, "plan": ["libc6", "tailscale"]}, "0.3.900")
    assert out["state"] == "behind" and "libc6" in out["reason"] and st["version"] == "1.98.10", out
    assert not any(ln.startswith("systemctl") for ln in log)
    for extra in ({"plan": []}, {"update_rc": 100}, {"no_source": True}):
        out, log, st = run({**BASE, **extra}, "0.3.900")
        assert out["state"] == "behind" and st["version"] == "1.98.10", (extra, out)
    out, _, _ = run({**BASE, "install_rc": 100}, "0.3.900")
    assert out["state"] == "failed", out


def test_no_tailscale_is_nothing_to_do():
    out, log, _ = run({**BASE, "absent": True}, "0.3.900")
    assert out == {"state": "absent", "min": "1.104.4"} and not log, (out, log)


def test_wired_into_the_control_channel_and_the_code_update():
    assert "  tailscale-update)\n" in CTL and "/opt/wizard/bin/wizard-tailscale-update $arg1" in CTL
    assert "'opt/wizard/bin/wizard-tailscale-update'," in PAYLOAD
    assert os.access(SCRIPT, os.X_OK)


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("test_tailscale_update: ok")
