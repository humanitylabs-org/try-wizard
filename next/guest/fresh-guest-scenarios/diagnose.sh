#!/bin/bash
# fresh-guest.sh scenario: what a brand-new Mac's guest does by itself, before and after its first setup.
# Evidence for: the first-setup WizardOS update (what update-check / update-status answer on a fresh box), Messenger
# (messenger.json, the unit, Runtipi), and the phone banner's condition (Phone Setup through the window's door).
wait_up 2400
snap() {   # $1: label
  echo "===== $1 ($(date -u +%H:%M:%S))"
  gsh <<'EOF' 2>&1 | tee -a "$W/snap.log"
echo "--- release"; cat /home/wizard/.wizard-os/release-pins.json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("wizardos_release") or d.get("version") or list(d)[:8])' 2>&1
echo "--- setup.json"; cat /var/lib/wizard/setup.json 2>&1 | head -c 600; echo
echo "--- messenger.json"; cat /var/lib/wizard/messenger.json 2>&1; echo
echo "--- wizard-messenger.service"; systemctl is-enabled wizard-messenger.service; systemctl is-active wizard-messenger.service
systemctl show -p ExecMainStatus,NRestarts,ActiveEnterTimestamp,ConditionResult wizard-messenger.service
journalctl -b -u wizard-messenger.service --no-pager | tail -25
echo "--- runtipi apps"; docker ps --format '{{.Names}} {{.Status}}' | grep -i -E 'messenger|wizard-ux|agent' | head
echo "--- setup page"; readlink /home/wizard/.local/share/wizard-setup/current; curl -s --max-time 5 http://127.0.0.1:8930/api/version; echo
echo "--- update-check (fresh box)"; echo update-check | timeout 150 /opt/wizard/bin/wizard-ctl | head -c 900; echo
echo "--- update-status"; echo update-status | timeout 150 /opt/wizard/bin/wizard-ctl | python3 -c 'import json,sys;d=json.load(sys.stdin);print({k:d.get(k) for k in ("mode","channel","installed","latest","stable","update_available","by_host")})' 2>&1
echo "--- phone setup (agent service, owner ingress)"; curl -s --max-time 10 http://127.0.0.1:8924/wizard/v1/setup/phone; echo
ls -la /run/wizard-private-access* /run/wizard/ 2>&1 | head
systemctl is-active wizard-private-access.service tailscaled.service 2>&1
EOF
  echo "--- phone setup through the Mac window door"; door /wizard/v1/setup/phone | head -c 600; echo
}
snap "first boot up"
for i in $(seq 1 ${FG_POLLS:-20}); do
  sleep 60
  st=$(echo 'cat /var/lib/wizard/messenger.json' | GSH_TIMEOUT=20 gsh 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("state"))' 2>/dev/null || true)
  echo "minute $i: messenger $st"
  [ "$st" = done ] && break
done
snap "after waiting"
