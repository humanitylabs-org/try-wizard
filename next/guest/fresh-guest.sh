#!/bin/bash
# A fresh Mac's guest, reproduced on the build Mac (Apple Silicon): the published WizardOS disk for Mac
# (downloads.aiwizards.com/os/latest.json, or FG_FEED), unpacked and grown like OSInstaller, booted in a real VM
# (mac/tools/vmrun) with the window/setup doors bridged like the Host, plus the control channel (wizard-ctl, vsock 9100)
# and, for the test only, the developer root shell (wizard.dev=1, vsock 9200). Then runs a scenario:
#
#   fresh-guest.sh <scenario.sh> <work dir>
#
# The scenario is sourced with these helpers: gsh (root shell in the guest: script on stdin, prints its output),
# ctl "<wizard-ctl line>" (the Host's control channel, prints the answer), door <path> (GET through the Mac window's
# door, as the window asks), setup_api <path> (GET on the setup page), put_overlay <path> (this checkout's guest file
# into the guest, as the Mac's bundled code-only update would), and $W (artifacts). The parts are cached
# in ~/fresh-guest-cache/<disk version> so a rerun does not download 3 GB again.
#
# The disk goes where os-boot-test.sh puts it (the boot test that passes on the build Mac): the boot volume's
# /private/var/tmp when it has 40 GB free, else a folder next to the work dir (never inside it: the work dir is the
# uploaded evidence). FG_DISK_DIR overrides. The guest boots with its journal on the console (unit starts and failures
# with their boot time), like the boot test.
#
# When the guest's control channel and root shell don't answer (try-wizard#413), wait_up writes $W/why.txt: which case
# it is (the VM never started / it started but wrote no console / the guest booted but its channels stay down), what
# each door (setup 8930, window 8923, control 9100, root shell 9200) does when asked (refused, closed with no answer,
# silent, or its answer), vmrun's process state and a short sample of it, the disk space, and the boot log's tail.
# vmrun.log has every bridge connect that failed or hung (mac/tools/vmrun.swift).
# The other half of #413 (the Fresh Mac check's data home and saved Mac on the internal disk, so macOS no longer
# holds it for a removable-volume permission) is already on main: .github/workflows/fresh-mac.yml (PR #418).
set -euo pipefail
SCENARIO=${1:?scenario}; W=${2:?work dir}
HERE="$(cd "$(dirname "$0")" && pwd)"
VMRUN=${BOOT_VMRUN:-$HERE/../mac/tools/vmrun}
FEED=${FG_FEED:-https://downloads.aiwizards.com/os/latest.json}
mkdir -p "$W"
curl -fsSL "$FEED" -o "$W/feed.json"
VER=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$W/feed.json")
REL=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("wizardosRelease",""))' "$W/feed.json")
echo "disk $VER (WizardOS $REL)"
C="$HOME/fresh-guest-cache/$VER"; mkdir -p "$C"
find "$HOME/fresh-guest-cache" -mindepth 1 -maxdepth 1 -type d ! -name "$VER" -exec rm -rf {} + || true
base=$(dirname "$FEED")
python3 - "$W/feed.json" "$C" "$base" <<'PY'
import hashlib, json, os, subprocess, sys
feed, cache, base = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
for p in feed["parts"]:
    dest = os.path.join(cache, os.path.basename(p["url"]))
    def ok():
        if not os.path.exists(dest) or os.path.getsize(dest) != p["bytes"]: return False
        h = hashlib.sha256()
        with open(dest, "rb") as f:
            for b in iter(lambda: f.read(8 << 20), b""): h.update(b)
        return h.hexdigest() == p["sha256"]
    if ok(): continue
    subprocess.run(["curl", "-fsSL", "--retry", "5", "-o", dest, f"{base}/{p['url']}"], check=True)
    assert ok(), dest
print("parts ok")
PY
base=/private/var/tmp; [ -d "$base" ] || base=${TMPDIR:-/tmp}
if [ -n "${FG_DISK_DIR:-}" ]; then mkdir -p "$FG_DISK_DIR"; D=$(mktemp -d "$FG_DISK_DIR/fresh-guest.XXXXXX")
elif (( $(df -Pk "$base" | awk 'NR==2{print $4}') > 40 * 1024 * 1024 )); then D=$(mktemp -d "$base/fresh-guest.XXXXXX")
else
  # The boot volume is short of room (the 64 GB sparse disk grows as the guest writes): what os-boot-test.sh does.
  echo "only $(( $(df -Pk "$base" | awk 'NR==2{print $4}') / 1024 / 1024 )) GB free on $base: the disk goes next to the work dir"
  D=$(mktemp -d "${W%/}.disk.XXXXXX")
fi
VM=
cleanup() { [ -n "$VM" ] && { kill -TERM "$VM" 2>/dev/null || true; wait "$VM" 2>/dev/null || true; }; rm -rf "$D"; }
trap cleanup EXIT
ls "$C"/*.part* | sort | xargs cat | xz -dc | tar -xSf - -C "$D"
mv "$D/rootfs.img" "$D/disk.img"; truncate -s 64g "$D/disk.img"
echo "disk in $D: $(df -Ph "$D" | awk 'NR==2{print $4" free on "$1" ("$NF")"}')"
[ -x "$VMRUN" ] || bash "$HERE/../mac/tools/build-vmrun.sh"
CMDLINE="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["cmdline"])' "$D/manifest.json") nameserver=1.1.1.1 nameserver=9.9.9.9 wizard.dev=1"
# Test only (a new Mac boots without it): the journal on the console, so the boot log says which units started or failed.
CMDLINE="$CMDLINE systemd.journald.forward_to_console=1 systemd.journald.max_level_console=info"
MEM=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("memoryMiB",6144))' "$D/manifest.json")
"$VMRUN" --kernel "$D/boot/vmlinux" --initrd "$D/boot/initrd" --disk "$D/disk.img" --cmdline "$CMDLINE" --cpus 4 --mem "$MEM" \
  --bridge 48730:8930 --bridge 48723:8923 --bridge 49100:9100 --bridge 49200:9200 \
  --console "$W/console.log" --timeout 7200 > "$W/vmrun.log" 2>&1 &
VM=$!
# The helper's code is passed with -c, never as `python3 - <<'PY'`: a here-doc is python's stdin, so the command piped
# into _sock never reached the guest, and wizard-ctl and the root shell waited for a line that never came (every run
# since 8 Dec: "control channel '[timed out]', root shell '[timed out]'", try-wizard#413).
read -r -d '' SOCK_PY <<'PY' || true
import socket, sys, time
port, limit = int(sys.argv[1]), float(sys.argv[2])
data = sys.stdin.buffer.read()
s = socket.create_connection(("127.0.0.1", port), timeout=15)
# No half-close: vmrun's vsock bridge may end the whole connection on it before the guest answers. The guest side
# ends the connection itself (wizard-ctl after one line; the root shell on the `exit` gsh appends).
s.sendall(data); s.settimeout(limit)
end = time.time() + limit
try:
    while time.time() < end:
        b = s.recv(65536)
        if not b: break
        sys.stdout.buffer.write(b); sys.stdout.flush()
except socket.timeout:
    print("\n[timed out]")
PY
_sock() {   # port, timeout: stdin to the socket, its answer to stdout
  python3 -c "$SOCK_PY" "$1" "$2"
}
gsh() { { cat; printf '\nexit\n'; } | _sock 49200 "${GSH_TIMEOUT:-900}"; }
ctl() { printf '%s\n' "$1" | _sock 49100 "${2:-900}"; }
door() { curl -s --max-time 20 -H "Host: 127.0.0.1:48023" "http://127.0.0.1:48723$1"; }
setup_api() { curl -s --max-time 20 "http://127.0.0.1:48730$1"; }
knock() {   # port, what to send: one line saying what the bridged door did (try-wizard#413)
  python3 - "$1" "$2" "${FG_PROBE_WAIT:-10}" <<'PY'
import socket, sys, time
port, data, limit = int(sys.argv[1]), sys.argv[2].encode().decode("unicode_escape").encode(), float(sys.argv[3])
t = time.time()
try:
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
except OSError as e:
    print(f"refused ({e.strerror or e}): nothing listens on the Mac side (vmrun's bridge is not up)"); sys.exit()
s.sendall(data); s.settimeout(limit); got = b""
try:
    while len(got) < 4096:
        b = s.recv(4096)
        if not b: break
        got += b
except socket.timeout:
    pass
except OSError as e:
    print(f"reset after {time.time() - t:.1f}s ({e.strerror or e})"); sys.exit()
first = got[:80].decode("utf-8", "replace").replace("\r", " ").replace("\n", " ").strip()
if got: print(f"answered in {time.time() - t:.1f}s: {first!r}")
elif time.time() - t < limit: print(f"closed with no answer after {time.time() - t:.1f}s (vmrun's vsock connect failed: nothing listens on that guest port)")
else: print(f"silent: connected, no byte back in {limit:.0f}s (the vsock connection hangs, or the guest side never answers)")
PY
}
why_silent() {   # $1: seconds waited. Which of the three cases it is, with the evidence, into $W/why.txt
  local case started=no console_lines booted=no
  grep -q '] started' "$W/vmrun.log" 2>/dev/null && started=yes
  console_lines=$(wc -l < "$W/console.log" 2>/dev/null | tr -d ' ' || echo 0)
  grep -aqE 'login:|systemd\[1\]|Reached target|Debian GNU' "$W/console.log" 2>/dev/null && booted=yes
  if ! kill -0 "$VM" 2>/dev/null && [ $started = no ]; then case="the VM never started (vmrun exited before the guest ran)"
  elif [ $started = no ]; then case="the VM never started (vmrun is running but never reported the guest started)"
  elif ! kill -0 "$VM" 2>/dev/null; then case="the VM started and then stopped"
  elif [ "${console_lines:-0}" = 0 ] || [ ! -s "$W/console.log" ]; then case="the VM started but wrote nothing on its console (no kernel, no boot)"
  elif [ $booted = yes ]; then case="the guest booted, but its control channel and root shell stay down"
  else case="the VM started and wrote to its console, but never reached a login prompt or a systemd line"; fi
  {
    echo "CASE: $case"
    echo "after ${1}s; vmrun started: $started; console lines: ${console_lines:-0}; guest booted: $booted"
    echo "== each door, asked through vmrun's bridge"
    echo "setup page (8930):  $(knock 48730 'GET /api/version HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n')"
    echo "Mac window (8923):  $(knock 48723 'GET / HTTP/1.0\r\nHost: 127.0.0.1:48023\r\n\r\n')"
    echo "control (9100):     $(knock 49100 'ping\n')"
    echo "root shell (9200):  $(knock 49200 'echo up; exit\n')"
    echo "== vmrun process"
    ps -o pid,ppid,stat,%cpu,%mem,rss,etime,command -p "$VM" 2>&1 || echo "vmrun ($VM) is gone"
    echo "== Virtualization processes"
    ps ax -o pid,stat,%cpu,rss,etime,command 2>/dev/null | grep -iE '[V]irtualization|[v]mrun' | cut -c1-200 || true
    echo "== disk"
    df -Ph "$D" 2>&1 | tail -1
    python3 -c 'import os,sys;st=os.stat(sys.argv[1]);print(f"disk.img: {st.st_blocks*512>>20} MiB in use of {st.st_size>>20} MiB")' "$D/disk.img" 2>&1 || true
    echo "== host memory"; (vm_stat 2>/dev/null || free -m 2>/dev/null || true) | head -8
    echo "== vmrun.log (bridge connects that failed or hung are here)"; tail -40 "$W/vmrun.log" 2>/dev/null
    echo "== guest units that failed or timed out (journal on the console)"
    perl -pe 's/\r//g; s/\e\[[0-9;?]*[A-Za-z]//g' "$W/console.log" 2>/dev/null \
      | grep -aE 'Failed|failed|timed out|wizard-ctl|wizard-dev|socat|vsock' | tail -40 || true
    echo "== last console lines"; tail -60 "$W/console.log" 2>/dev/null | perl -pe 's/\r//g' || true
  } > "$W/why.txt" 2>&1
  # Where vmrun's threads are (a hung vsock connect shows here); macOS only.
  command -v sample >/dev/null 2>&1 && kill -0 "$VM" 2>/dev/null && sample "$VM" 3 -file "$W/vmrun-sample.txt" >/dev/null 2>&1 || true
  echo "== why the guest did not answer ($W/why.txt):"; sed -n '1,8p' "$W/why.txt"
}
wait_up() {   # the control channel (wizard-ctl ping) and the developer root shell
  local s=$(date +%s) p r t=${FG_PROBE_WAIT:-10}
  while :; do
    kill -0 "$VM" 2>/dev/null || { echo "VM stopped"; tail -40 "$W/vmrun.log"; why_silent $(( $(date +%s) - s )); return 1; }
    p=$(ctl ping "$t" 2>/dev/null | tr -d '\r\n' || true); r=$(echo 'echo up' | GSH_TIMEOUT=$t gsh 2>/dev/null | tr -d '\r\n' || true)
    [ "$p" = pong ] && [ "$r" = up ] && break
    (( $(date +%s) - s < ${1:-1800} )) || { echo "after ${1:-1800}s: control channel '${p:0:40}', root shell '${r:0:40}'"; why_silent $(( $(date +%s) - s )); return 1; }
    sleep "${FG_POLL:-10}"
  done
  echo "control channel and root shell up after $(( $(date +%s) - s ))s"
}
put_overlay() {   # copy next/guest/overlay/<path> into the guest at /<path> (what this repo's code-only update installs)
  local rel=$1 mode; mode=$(stat -f %Lp "$HERE/overlay/$rel" 2>/dev/null || stat -c %a "$HERE/overlay/$rel")
  { echo "mkdir -p \"\$(dirname /$rel)\"; base64 -d > /$rel <<'B64'"; base64 < "$HERE/overlay/$rel"; echo B64; echo "chmod $mode /$rel; echo put /$rel"; } | gsh
}
echo "== scenario $SCENARIO"
. "$SCENARIO"
