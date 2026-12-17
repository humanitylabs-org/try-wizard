#!/usr/bin/env python3
"""The Fresh Mac guest check names why a guest doesn't answer (try-wizard#413).

Runs the real next/guest/fresh-guest.sh on Linux with a local disk feed and a stand-in vmrun that plays one case each
time: vmrun exits before the guest starts, the VM starts but writes no console, the guest boots but its control
channel and root shell stay down, and a guest that answers. Checks the wait passes only in the last case, that the
others leave why.txt naming the case and what each bridged door did, and that the disk never lands in the uploaded
work dir.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "next/guest/fresh-guest.sh"

FAKE_VMRUN = r'''#!/usr/bin/env python3
import os, signal, socket, sys, threading, time
mode = os.environ["FAKE_MODE"]
args = sys.argv[1:]; bridges = []; console = ""
while args:
    a = args.pop(0)
    if a == "--bridge": h, g = args.pop(0).split(":"); bridges.append((int(h), int(g)))
    elif a == "--console": console = args.pop(0)
    elif a.startswith("--"): args.pop(0)
log = lambda s: (sys.stderr.write(f"vmrun [0.1s] {s}\n"), sys.stderr.flush())
if mode == "nostart":
    log("configuration: start failed"); sys.exit(1)
open(console, "w").close()
log("started (cpus=4 mem=512MiB shares=[])")
if mode in ("down", "up"):
    with open(console, "a") as f:
        f.write("[    1.7] systemd[1]: Reached target multi-user.target\r\nDebian GNU/Linux 13 wizard hvc0\r\n\r\nwizard login: \r\n")
def serve(conn, g):
    try:
        conn.settimeout(5); data = conn.recv(4096)
        if mode == "noconsole": time.sleep(30); return
        if g == 8930: conn.sendall(b'HTTP/1.0 200 OK\r\n\r\n{"from": "wizardos"}')
        # Like wizard-ctl and the root shell: an answer only to a command that arrived.
        elif mode == "up" and g == 9100 and data == b"ping\n": conn.sendall(b"pong\n")
        elif mode == "up" and g == 9200 and data.startswith(b"echo up\n"): conn.sendall(b"up\n")
    except OSError:
        pass
    finally:
        conn.close()
def listen(h, g):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", h)); s.listen(16); log(f"bridge 127.0.0.1:{h} -> guest vsock {g}")
    while True:
        c, _ = s.accept(); threading.Thread(target=serve, args=(c, g), daemon=True).start()
for h, g in bridges: threading.Thread(target=listen, args=(h, g), daemon=True).start()
signal.signal(signal.SIGTERM, lambda *a: (log("signal: requesting guest stop"), os._exit(0)))
while True: time.sleep(1)
'''


def make_feed(d: Path) -> str:
    disk = d / "disk-src"
    (disk / "boot").mkdir(parents=True)
    (disk / "rootfs.img").write_bytes(b"\0" * 4096)
    (disk / "boot/vmlinux").write_bytes(b"k"); (disk / "boot/initrd").write_bytes(b"i")
    (disk / "manifest.json").write_text(json.dumps({"cmdline": "console=hvc0 root=/dev/vda rw quiet", "memoryMiB": 512}))
    tar = d / "disk.tar"
    with tarfile.open(tar, "w") as t:
        for p in sorted(disk.rglob("*")):
            t.add(p, arcname=str(p.relative_to(disk)), recursive=False)
    part = d / "feed/wizard-os-0.0.1.tar.xz.part000"
    part.parent.mkdir()
    subprocess.run(["xz", "-c", str(tar)], stdout=part.open("wb"), check=True)
    data = part.read_bytes()
    feed = {"version": "0.0.1", "parts": [{"url": part.name, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}]}
    (d / "feed/latest.json").write_text(json.dumps(feed))
    return f"file://{d}/feed/latest.json"


def run(mode: str, d: Path, feed: str):
    vmrun = d / "vmrun"; vmrun.write_text(FAKE_VMRUN); vmrun.chmod(0o755)
    scen = d / "scenario.sh"; scen.write_text("wait_up 6\necho SCENARIO_RAN\n")
    w = d / f"work-{mode}"
    env = dict(os.environ, HOME=str(d / "home"), TMPDIR=str(d / "tmp"), BOOT_VMRUN=str(vmrun), FG_FEED=feed,
               FAKE_MODE=mode, FG_PROBE_WAIT="2", FG_POLL="1")
    (d / "home").mkdir(exist_ok=True); (d / "tmp").mkdir(exist_ok=True)
    r = subprocess.run(["bash", str(SCRIPT), str(scen), str(w)], env=env, capture_output=True, text=True, timeout=180)
    why = (w / "why.txt").read_text() if (w / "why.txt").exists() else ""
    return r, why, w


def main() -> int:
    if not shutil.which("xz"):
        print("SKIP: xz missing"); return 0
    failures = []
    with tempfile.TemporaryDirectory() as t:
        d = Path(t); feed = make_feed(d)

        r, why, w = run("up", d, feed)
        if r.returncode != 0 or "SCENARIO_RAN" not in r.stdout or "control channel and root shell up" not in r.stdout:
            failures.append(f"up: wait_up should pass\n{r.stdout[-1500:]}\n{r.stderr[-1500:]}")
        if why:
            failures.append("up: why.txt written for a guest that answers")
        if any(p.name == "disk.img" for p in w.rglob("*")) or (w / "os").exists():
            failures.append("up: the disk landed in the uploaded work dir")
        if "disk in " not in r.stdout:
            failures.append("up: the disk's place is not printed")

        cases = {
            "nostart": ["CASE: the VM never started", "refused"],
            "noconsole": ["CASE: the VM started but wrote nothing on its console", "control (9100):     silent"],
            "down": ["CASE: the guest booted, but its control channel and root shell stay down",
                     "setup page (8930):  answered", "control (9100):     closed with no answer",
                     "root shell (9200):  closed with no answer", "wizard login:", "== vmrun process"],
        }
        for mode, want in cases.items():
            r, why, w = run(mode, d, feed)
            if r.returncode == 0 or "SCENARIO_RAN" in r.stdout:
                failures.append(f"{mode}: wait_up should fail\n{r.stdout[-800:]}")
            for line in want:
                if line not in why:
                    failures.append(f"{mode}: why.txt lacks {line!r}\n--- why.txt:\n{why[:2500]}\n--- stdout:\n{r.stdout[-800:]}\n{r.stderr[-600:]}")
            if "== why the guest did not answer" not in r.stdout:
                failures.append(f"{mode}: the log does not show why.txt's head")

    src = SCRIPT.read_text()
    if "python3 - \"$1\" \"$2\" <<'PY'" in src.split("_sock() {", 1)[-1][:200]:
        failures.append("_sock reads its code from stdin again: the command it pipes never reaches the guest")
    if "systemd.journald.forward_to_console=1" not in src:
        failures.append("the guest check boots without its journal on the console")
    vm = (ROOT / "next/mac/tools/vmrun.swift").read_text()
    for needle in ("connect failed:", "connect still pending after 15s", "the guest sent nothing"):
        if needle not in vm:
            failures.append(f"vmrun.swift no longer logs {needle!r}")

    for f in failures:
        print("FAIL:", f)
    print("ok" if not failures else f"{len(failures)} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
