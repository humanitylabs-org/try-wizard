#!/bin/bash
# Build-time only, incremental disk (build-image.sh incremental): runs in the build VM as /opt/wizard/bin/wizard-provision
# (kernel command line wizard.provision=1) on a copy of the PREVIOUS published disk. Instead of a fresh os.sh install it
# updates that disk to WizardOS $TARGET_RELEASE the way a new Mac does at first setup (wizard-update-to = the App
# Manager's updates.apply(target), the Mac's `wizard-ctl update-to`), then runs the same checks, factory trim and
# identity strip as the full build (wizard-provision), writes /var/lib/wizard/provision.json and powers off.
# build-image.sh put this repo's code-only guest files in first (the files a Mac's bundled guest update installs) and
# kept the real wizard-provision in /var/lib/wizard/build/; it goes back in place before power-off.
set -uo pipefail
exec > >(tee -a /var/log/wizard-provision.log) 2>&1
B=/var/lib/wizard/build
. "$B/update.env"                         # TARGET_RELEASE FROM_DISK FROM_RELEASE FACTORY HERMES_IMAGE
FACTORY="${FACTORY:-slim}"
HERMES_IMAGE="${HERMES_IMAGE:-}"
WIZARDOS_RELEASE=""
T0=$(date +%s.%N)
declare -A T
stamp() { T[$1]=$(python3 -c "import sys;print(round($(date +%s.%N)-$T0,1))"); echo "== [$(date -u +%T)] $1 at ${T[$1]}s"; }
restore_provision() { [ -f "$B/wizard-provision" ] && install -m 0755 -o root -g root "$B/wizard-provision" /opt/wizard/bin/wizard-provision; }
fail() { echo "PROVISION_FAIL: $*"; write_report fail "$*"; restore_provision; sync; systemctl poweroff; exit 1; }
write_report() {
  python3 - "$1" "${2:-}" <<PY
import json, sys
t = {$(for k in "${!T[@]}"; do printf '"%s": %s, ' "$k" "${T[$k]}"; done)}
json.dump({"result": sys.argv[1], "error": sys.argv[2], "seconds": t, "mode": "incremental",
           "from_disk": "$FROM_DISK", "from_release": "$FROM_RELEASE", "target_release": "$TARGET_RELEASE",
           "wam_commit": "$(sudo -u wizard git -C /home/wizard/wizard-app-manager rev-parse HEAD 2>/dev/null)",
           "wam_image": "", "wizardos_release": "$WIZARDOS_RELEASE"}, open("/var/lib/wizard/provision.json", "w"), indent=2)
PY
}
as_wizard() { sudo -iu wizard env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "$@"; }
wam() { as_wizard /home/wizard/.local/bin/wam "$@"; }
# Why an update did not land, for the evidence: an app that failed only makes the install "degraded" (rc 0), and its
# reason is in install-outcome.json alone. Then the end of the installer's log and Runtipi's own errors.
install_why() {
  local wos=${1:-/home/wizard/.wizard-os}
  echo "-- install-outcome.json"; cat "$wos/install-outcome.json" 2>&1; echo
  echo "-- install.log (end)"; tail -n 60 "$wos/install.log" 2>&1
  echo "-- runtipi errors"; docker logs runtipi 2>&1 | grep -iE 'error|fail' | tail -n 40
}

stamp start
[[ "$TARGET_RELEASE" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no target WizardOS release"
# The previous disk must be a never-onboarded factory disk (seal-factory-checkpoint.py's checks): no account, setup,
# chats or agents. A disk that has been used is never the start of another.
python3 - <<'PY' || fail "the previous disk is not a pristine factory disk"
import sqlite3, sys
from pathlib import Path
H = Path('/home/wizard/runtipi/app-data/wizardapps/hermes-agent/data')
OS = Path('/home/wizard/runtipi/app-data/wizard-os')
bad = [n for n in ('auth.json', 'anon_auth.json', 'guest_identity.json') if (H / n).exists() and (H / n).stat().st_size]
if Path('/var/lib/wizard/setup.json').exists(): bad.append('setup.json')
for p in H.glob('*.db'):
    c = sqlite3.connect('file:' + str(p) + '?mode=ro', uri=True)
    if c.execute("select name from sqlite_master where name='sessions'").fetchone() and \
            c.execute('select count(*) from sessions').fetchone()[0]:
        bad.append('sessions in ' + p.name)
    c.close()
bad += [str(p) for p in (OS / 'agents').glob('*/agent.json')]
print('pristine factory disk' if not bad else 'NOT pristine: ' + ', '.join(bad))
sys.exit(1 if bad else 0)
PY
# The same network setup as the full build (wizard-provision): public DNS if the Mac's NAT DNS doesn't answer, the MSS
# clamp, then wait for GitHub.
for _ in $(seq 1 10); do getent hosts github.com >/dev/null && break; sleep 2; done
if ! getent hosts github.com >/dev/null; then
  echo "NAT DNS not answering; using public DNS for the build"
  mkdir -p /etc/systemd/resolved.conf.d
  printf '[Resolve]\nDNS=1.1.1.1 8.8.8.8\n' > /etc/systemd/resolved.conf.d/90-wizard-provision.conf
  systemctl restart systemd-resolved
fi
for _ in $(seq 1 60); do curl -fsS -o /dev/null --max-time 5 https://github.com && break; sleep 2; done
systemctl daemon-reload
systemctl is-active -q wizard-net-mss.service || systemctl restart wizard-net-mss.service || true
systemctl is-active -q wizard-net-mss.service || fail "wizard-net-mss (the MSS clamp) is not running"
# Units whose files the code-only update just replaced are switched on like the full build and code-update.py do: every
# one with an [Install] section is enabled (again: its [Install] may differ), also one the previous disk didn't have
# yet. The hourly trim drop-in also needs fstrim.timer unmasked and enabled (try-wizard#377). Otherwise a new Mac would
# skip its own update on this disk while the unit stayed off (try-wizard#390; guest-code.py checks it on the disk).
while read -r u; do
  [ -n "$u" ] && grep -q '^\[Install\]' "/etc/systemd/system/$u" 2>/dev/null || continue
  systemctl reenable "$u" >/dev/null 2>&1 || fail "could not enable $u"
done < <(sed -n 's#^etc/systemd/system/\([^/]*\.\(service\|path\|timer\)\)$#\1#p' "$B/inject.txt" 2>/dev/null)
if grep -qx 'etc/systemd/system/fstrim.timer.d/50-wizard-hourly.conf' "$B/inject.txt" 2>/dev/null; then
  { systemctl unmask fstrim.timer && systemctl enable fstrim.timer; } >/dev/null 2>&1 || echo "fstrim.timer could not be turned on"
fi
# Units the code-only update brings new: the Importer's door to the Mac (wizard-mac-bridge) is on in every disk.
[ -f /etc/systemd/system/wizard-mac-bridge.service ] && { systemctl enable wizard-mac-bridge.service >/dev/null 2>&1 || true; }
stamp network
# The App Manager must answer before it can update (docker and its user units start at boot).
for _ in $(seq 1 90); do wam updates >/tmp/st.json 2>/dev/null && python3 -c 'import json;json.load(open("/tmp/st.json"))' 2>/dev/null && break; sleep 5; done
python3 -c 'import json;json.load(open("/tmp/st.json"))' 2>/dev/null || fail "the App Manager does not answer (wam updates)"
installed=$(python3 -c 'import json;print(json.load(open("/tmp/st.json")).get("installed") or "")')
echo "WizardOS installed ${installed:-none}, target $TARGET_RELEASE"
stamp ready
if [ "$installed" != "$TARGET_RELEASE" ]; then
  # A Mac's first setup: wizard-ctl update-to <release> -> wizard-update-to (as the owner).
  out=$(as_wizard /opt/wizard/bin/wizard-update-to "$TARGET_RELEASE" </dev/null)
  echo "update-to: $out"
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d.get("started") or d.get("installing") else 1)' "$out" \
    || fail "the update to $TARGET_RELEASE did not start: $out"
  # Like the Mac (Host/OSUpdates.swift monitor): poll until the installer is done, at most 90 minutes.
  # Done = not installing and either the target landed, it failed, or two minutes passed (the detached installer may
  # not have said "installing" yet on the first polls).
  started=$(date +%s); end=$(( started + 5400 ))
  while :; do
    sleep 15
    wam updates >/tmp/st.json 2>/dev/null || { (( $(date +%s) < end )) || fail "the App Manager stopped answering"; continue; }
    python3 - "$TARGET_RELEASE" "$(( $(date +%s) - started ))" <<'PY' && break
import json, sys
st = json.load(open("/tmp/st.json"))
done = not st.get("installing") and (st.get("installed") == sys.argv[1] or st.get("failed") or st.get("interrupted")
                                      or int(sys.argv[2]) > 120)
sys.exit(0 if done else 1)
PY
    (( $(date +%s) < end )) || fail "the update to $TARGET_RELEASE was still running after 90 minutes"
  done
  echo "update finished after $(( $(date +%s) - started ))s"
  python3 - "$TARGET_RELEASE" <<'PY' || { install_why; fail "the update to $TARGET_RELEASE did not land"; }
import json, sys
st = json.load(open("/tmp/st.json")); want = sys.argv[1]
print("update status:", {k: st.get(k) for k in ("installed", "failed", "interrupted", "failure_reason", "receipt")})
try:   # which checks the read-back is about (get.sh writes them): the log must name the app, not only "drift"
    for c in json.load(open("/home/wizard/.wizard-os/release.json")).get("checks") or []:
        if not c.get("ok"): print(f"read-back: {c.get('name')}: {c.get('observed')} (release: {c.get('expected')})")
except (OSError, ValueError, AttributeError) as e:
    print("read-back unreadable:", e)
ok = st.get("installed") == want and not st.get("failed") and not st.get("interrupted") \
    and st.get("receipt") in (None, "pinned")
sys.exit(0 if ok else 1)
PY
fi
stamp updated
# The setup page is WizardOS's, installed by every update (`wam setup-page`); make sure it is the target's.
wam setup-page || fail "wam setup-page (the setup page is not installed)"
S=/home/wizard/.local/share/wizard-setup/current
[ -f "$S/wizard-setup.json" ] && [ -f "$S/static/index.html" ] || fail "no setup page at $S"
python3 -m py_compile "$S/server.py" || fail "the setup page does not compile"
find "$S/" -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null || true
echo "setup page $(readlink "$S")"
stamp setup_page
WIZARDOS_RELEASE=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("version",""))' \
  /home/wizard/.wizard-os/release-pins.json 2>/dev/null || true)
echo "WizardOS release ${WIZARDOS_RELEASE:-none}"
[ "$WIZARDOS_RELEASE" = "$TARGET_RELEASE" ] || fail "release-pins.json says ${WIZARDOS_RELEASE:-nothing}, not $TARGET_RELEASE"
if docker ps -a --format '{{.Image}}' | grep -q 'wizard-shell:mac-mvp'; then fail "the old mac-mvp Wizard shell is installed"; fi
wam slots || true
wam doctor | tee /var/lib/wizard/provision-doctor.txt || true
stamp checked
# The same slim factory as the full build: whatever the update brought back that a new Mac fetches itself goes again.
if [ "$FACTORY" = slim ]; then
  as_wizard /opt/wizard/bin/wizard-apps factory ${HERMES_IMAGE:+--hermes-image "$HERMES_IMAGE"} || fail "factory trim"
  stamp factory
fi
# (The factory already pruned every image no container uses: the update's old images are gone.)
docker ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | tee /var/lib/wizard/provision-containers.txt
docker images --digests --format '{{.Repository}}:{{.Tag}}@{{.Digest}}\t{{.Size}}' | tee /var/lib/wizard/provision-images.txt
docker info --format 'storage driver: {{.Driver}}' | tee -a /var/lib/wizard/provision-images.txt
du -sh /var/lib/docker /var/lib/containerd 2>/dev/null | tee -a /var/lib/wizard/provision-images.txt
stamp images
/opt/wizard/bin/wizard-shell-port >/dev/null && echo "shell port $(/opt/wizard/bin/wizard-shell-port)"

# ---- strip per-box identity so every Mac gets its own (the full build's list) ----
systemctl stop tailscaled 2>/dev/null || true
rm -f /var/lib/tailscale/tailscaled.state /var/lib/tailscale/*.state
rm -f /home/wizard/.wizard-os/private-access.json
truncate -s 0 /etc/machine-id; rm -f /var/lib/dbus/machine-id
rm -f /etc/ssh/ssh_host_* 2>/dev/null || true
rm -f /etc/systemd/resolved.conf.d/90-wizard-provision.conf
rm -f /home/wizard/.bash_history /root/.bash_history
apt-get clean; rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
journalctl --rotate >/dev/null 2>&1; journalctl --vacuum-time=1s >/dev/null 2>&1 || true
stamp done
write_report ok
restore_provision || fail "could not put wizard-provision back"
rm -rf "$B"
touch /var/lib/wizard/provisioned
sync
echo PROVISION_OK
systemctl poweroff
