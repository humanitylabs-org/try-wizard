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
D=$(mktemp -d /private/var/tmp/fresh-guest.XXXXXX)
VM=
cleanup() { [ -n "$VM" ] && { kill -TERM "$VM" 2>/dev/null || true; wait "$VM" 2>/dev/null || true; }; rm -rf "$D"; }
trap cleanup EXIT
ls "$C"/*.part* | sort | xargs cat | xz -dc | tar -xSf - -C "$D"
mv "$D/rootfs.img" "$D/disk.img"; truncate -s 64g "$D/disk.img"
[ -x "$VMRUN" ] || bash "$HERE/../mac/tools/build-vmrun.sh"
CMDLINE="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["cmdline"])' "$D/manifest.json") nameserver=1.1.1.1 nameserver=9.9.9.9 wizard.dev=1"
MEM=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("memoryMiB",6144))' "$D/manifest.json")
"$VMRUN" --kernel "$D/boot/vmlinux" --initrd "$D/boot/initrd" --disk "$D/disk.img" --cmdline "$CMDLINE" --cpus 4 --mem "$MEM" \
  --bridge 48730:8930 --bridge 48723:8923 --bridge 49100:9100 --bridge 49200:9200 \
  --console "$W/console.log" --timeout 7200 > "$W/vmrun.log" 2>&1 &
VM=$!
_sock() {   # port, timeout: stdin to the socket, its answer to stdout
  python3 - "$1" "$2" <<'PY'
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
}
gsh() { { cat; printf '\nexit\n'; } | _sock 49200 "${GSH_TIMEOUT:-900}"; }
ctl() { printf '%s\n' "$1" | _sock 49100 "${2:-900}"; }
door() { curl -s --max-time 20 -H "Host: 127.0.0.1:48023" "http://127.0.0.1:48723$1"; }
setup_api() { curl -s --max-time 20 "http://127.0.0.1:48730$1"; }
wait_up() {   # the control channel (wizard-ctl ping) and the developer root shell
  local s=$(date +%s) p r
  while :; do
    kill -0 "$VM" 2>/dev/null || { echo "VM stopped"; tail -40 "$W/vmrun.log"; return 1; }
    p=$(ctl ping 10 2>/dev/null | tr -d '\r\n' || true); r=$(echo 'echo up' | GSH_TIMEOUT=10 gsh 2>/dev/null | tr -d '\r\n' || true)
    [ "$p" = pong ] && [ "$r" = up ] && break
    (( $(date +%s) - s < ${1:-1800} )) || { echo "after ${1:-1800}s: control channel '${p:0:40}', root shell '${r:0:40}'"; return 1; }
    sleep 10
  done
  echo "control channel and root shell up after $(( $(date +%s) - s ))s"
}
put_overlay() {   # copy next/guest/overlay/<path> into the guest at /<path> (what this repo's code-only update installs)
  local rel=$1 mode; mode=$(stat -f %Lp "$HERE/overlay/$rel" 2>/dev/null || stat -c %a "$HERE/overlay/$rel")
  { echo "mkdir -p \"\$(dirname /$rel)\"; base64 -d > /$rel <<'B64'"; base64 < "$HERE/overlay/$rel"; echo B64; echo "chmod $mode /$rel; echo put /$rel"; } | gsh
}
echo "== scenario $SCENARIO"
. "$SCENARIO"
