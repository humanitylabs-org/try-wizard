#!/bin/bash
# Fresh-install check of a built WizardOS disk for Mac, the way a new Mac gets it (try-wizard#266). Apple Silicon only.
#
#   os-boot-test.sh <wizard-os-<ver>.tar.xz> <work dir>
#
#   1. unpack the archive with the app's own tar arguments (OSInstaller.tarArguments: bsdtar -xJSf, zero blocks as holes)
#   2. check manifest.json like OSInstaller.verifyManifest: version 0.6.0+, the Runtipi stack, every file's SHA-256
#   3. disk.img grown to 64 GB sparse like OSInstaller.finish, then boot it in a real VM (mac/tools/vmrun) with the
#      manifest's command line plus the Host's DNS servers, the setup and Wizard ports bridged over vsock like the Host
#   4. pass when the front door (guest 8930) answers 200 and the Wizard shell answers (2xx/3xx) through the window's
#      door (guest 8923) when asked with the Mac window's Host (127.0.0.1:48023), within
#      BOOT_WAIT seconds (default 1500); the console log is kept as <work dir>/boot-console.log either way.
#   5. on a fail it keeps watching up to BOOT_WAIT_MAX seconds (default 3600) to measure when the doors do open, and
#      prints what the boot spent its time on: the test boots with journald forwarded to the console (timestamps for
#      every unit), and names the file system the disk file sits on (a sparse 64 GB file behaves differently on APFS
#      and on an external exFAT drive).
# Where the disk is installed (try-wizard#266): a Mac keeps its WizardOS disk in Application Support on its internal
# APFS disk, where the 64 GB disk file is sparse. The build runner's work folder sits on an external drive that keeps
# no holes (the first 0.6.0 test unpacked 12.1 of 12.3 GB as real blocks), so the first boot's file system grow
# had to write out the whole file and the front door took 1502 s. So the disk goes into BOOT_DISK_DIR (default: a
# fresh folder in the boot volume's /private/var/tmp, removed afterwards), and only the logs stay in <work dir>.
# Host ports: BOOT_SETUP_PORT (48730) and BOOT_UX_PORT (48723), away from a Wizard running on the same Mac.
set -euo pipefail
ARCHIVE=${1:?wizard-os tar.xz}; W=${2:?work dir}
HERE="$(cd "$(dirname "$0")" && pwd)"
VMRUN=${BOOT_VMRUN:-$HERE/../mac/tools/vmrun}
# The Mac window's own address (wizard-env WIZARD_PUBLIC_UX_ORIGIN): the window door serves only this Host.
WINDOW_HOST=127.0.0.1:48023
SETUP_PORT=${BOOT_SETUP_PORT:-48730}; UX_PORT=${BOOT_UX_PORT:-48723}; WAIT=${BOOT_WAIT:-1500}
WAIT_MAX=${BOOT_WAIT_MAX:-3600}; (( WAIT_MAX >= WAIT )) || WAIT_MAX=$WAIT
mkdir -p "$W"
D=${BOOT_DISK_DIR:-}
if [[ -z "$D" ]]; then
  base=/private/var/tmp; [[ -d "$base" ]] || base=${TMPDIR:-/tmp}
  free_k=$(df -k "$base" | awk 'NR==2{print $4}')
  # The unpacked disk plus what the first boot writes, with room to spare.
  if (( free_k > 40 * 1024 * 1024 )); then D=$(mktemp -d "$base/wizard-os-boot-test.XXXXXX")
  else echo "::warning::only $(( free_k / 1024 / 1024 )) GB free on $base: the disk stays in $W (may not keep holes)"; D=$W/os; fi
fi
rm -rf "$D" "$W/os"; mkdir -p "$D"
trap '[[ "$D" == "$W/os" ]] || rm -rf "$D"' EXIT
[[ "$D" == "$W/os" ]] || ln -s "$D" "$W/os"
echo "== unpack like the Mac app"
s=$(date +%s)
# -T0: the archive is in 24 MiB blocks, decoded on every core like the app (WizardXZ) does.
xz -T0 -dc "$ARCHIVE" | tar -xSf - -C "$D"
echo "unpacked in $(( $(date +%s) - s ))s; on disk: $(du -sk "$D" | cut -f1) KiB"
python3 - "$D" <<'PY'
import hashlib, json, re, sys
from pathlib import Path
d = Path(sys.argv[1]); m = json.loads((d / "manifest.json").read_text())
v = m.get("version", "")
assert re.fullmatch(r"\d+\.\d+\.\d+", v) and tuple(map(int, v.split("."))) >= (0, 6, 0), f"version {v!r}: the app accepts 0.6.0+ for new disks"
assert m.get("stack") == "wizard-os-0.2-runtipi", f"stack {m.get('stack')!r}"
for rel, want in m["files"].items():
    assert ".." not in rel
    h = hashlib.sha256()
    with open(d / rel, "rb") as f:
        for b in iter(lambda: f.read(8 << 20), b""): h.update(b)
    assert h.hexdigest() == want.lower(), f"{rel}: sha256 differs from manifest.json"
rel = (m.get("provision") or {}).get("wizardos_release")
assert rel, "provision.json names no WizardOS release: the disk was not installed from a WizardOS release"
print(f"MANIFEST_OK version {v}, WizardOS release {rel}")
open(d / "cmdline", "w").write(m["cmdline"])
PY
mv "$D/rootfs.img" "$D/disk.img"
# OSInstaller.finish: a sparse 64 GB disk; wizard-grow grows the file system into it on first boot.
truncate -s 64g "$D/disk.img"
# Where the disk file lives: a new Mac keeps it on its internal APFS disk.
dev=$(df "$D" | awk 'NR==2{print $1}')
echo "disk file in $D on $dev: $( (diskutil info "$dev" 2>/dev/null || true) | grep -E '^ *(File System Personality|Protocol|Solid State|Device Location):' | awk -F': *' '{print $2}' | paste -sd, - )"
python3 -c 'import os,sys;st=os.stat(sys.argv[1]);print(f"disk file: {st.st_blocks*512>>20} MiB in use of {st.st_size>>20} MiB")' "$D/disk.img"
[ -x "$VMRUN" ] || bash "$HERE/../mac/tools/build-vmrun.sh"
CMDLINE="$(cat "$D/cmdline") nameserver=1.1.1.1 nameserver=9.9.9.9"
# Test only (the app boots without it): every journal line on the console with its boot time, so a slow boot shows
# which unit it waited on.
CMDLINE="$CMDLINE systemd.journald.forward_to_console=1 systemd.journald.max_level_console=info"
echo "== boot: $CMDLINE"
"$VMRUN" --kernel "$D/boot/vmlinux" --initrd "$D/boot/initrd" --disk "$D/disk.img" --cmdline "$CMDLINE" \
  --cpus 4 --mem "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("memoryMiB",6144))' "$D/manifest.json")" \
  --bridge "$SETUP_PORT:8930" --bridge "$UX_PORT:8923" --console "$W/boot-console.log" --timeout $(( WAIT_MAX + 120 )) \
  > "$W/vmrun.log" 2>&1 &
VM=$!
trap 'kill -TERM $VM 2>/dev/null || true; wait $VM 2>/dev/null || true; [[ "$D" == "$W/os" ]] || rm -rf "$D"' EXIT
s=$(date +%s); setup=000; ux=000; up=""; first_setup=""
while (( $(date +%s) - s < WAIT_MAX )); do
  kill -0 $VM 2>/dev/null || { echo "the VM stopped early:"; tail -20 "$W/vmrun.log"; tail -40 "$W/boot-console.log"; exit 1; }
  setup=$(curl -s -o "$W/front-door.html" -w '%{http_code}' --max-time 10 "http://127.0.0.1:$SETUP_PORT/" || true)
  # Ask the way the Mac window does: its Host is 127.0.0.1:48023, and the door answers any other Host with 421, which
  # proves only that nginx is up, not that the Wizard shell answers behind it (the first 0.6.0 disk passed on a 421).
  ux=$(curl -s -o "$W/window.html" -w '%{http_code}' --max-time 10 -H "Host: $WINDOW_HOST" "http://127.0.0.1:$UX_PORT/" || true)
  [[ -z "$first_setup" && "$setup" == 200 ]] && first_setup=$(( $(date +%s) - s ))
  [[ "$setup" == 200 && "$ux" =~ ^[23][0-9][0-9]$ ]] && { up=$(( $(date +%s) - s )); break; }
  sleep 10
done
echo "front door HTTP $setup (first 200 after ${first_setup:-never}s), Wizard shell HTTP $ux after $(( $(date +%s) - s ))s"
echo "window page: $(wc -c < "$W/window.html" 2>/dev/null || echo 0) bytes, title: $(grep -o '<title>[^<]*' "$W/window.html" 2>/dev/null | head -1 | cut -c8- || true)"
# The front door must be WizardOS's copy of the setup page (wizard-setup, installed by `wam setup-page` from the
# release pin), not a copy this repo baked into the disk: onboarding fixes ship as WizardOS updates.
if [[ -n "$up" ]]; then
  version=$(curl -s --max-time 10 "http://127.0.0.1:$SETUP_PORT/api/version" || true)
  echo "setup page: $version"
  python3 -c 'import json,sys; v=json.loads(sys.argv[1]); assert v.get("from")=="wizardos" and v.get("commit"), v' \
    "$version" 2>/dev/null || { echo "BOOT_FAIL: the front door is not WizardOS's setup page (/api/version above)"; exit 1; }
fi
if [[ -n "$up" ]] && (( up <= WAIT )); then echo BOOT_OK; exit 0; fi
# What the boot waited on: every unit start/finish with its boot time (journald on the console, see CMDLINE).
echo "== units by boot time (seconds):"
perl -pe 's/\r//g; s/\e\][^\a]*\a//g; s/\e\[[0-9;?]*[A-Za-z]//g' "$W/boot-console.log" \
  | grep -oE '\[ *[0-9]+\.[0-9]+\] systemd\[1\]: (Start|Finish|Reached target|Failed|.*Job .* timed out|.*failed).*' | tail -120 || true
echo "== last console lines:"
tail -60 "$W/boot-console.log"
[[ -n "$up" ]] && echo "BOOT_FAIL: the doors opened only after ${up}s (limit ${WAIT}s)" || echo "BOOT_FAIL: the doors were not open after ${WAIT_MAX}s"
exit 1
