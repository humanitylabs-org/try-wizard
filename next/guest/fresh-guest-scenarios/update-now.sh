#!/bin/bash
# fresh-guest.sh scenario: a beta (For testers) Mac taps Update now on the disk's WizardOS, guest side, and the Host's
# own success checks (Host/OSUpdates.swift monitor + verify) are applied to the result: update-status not failed or
# interrupted, `installed` == the target (or newer), receipt == "pinned", and the window's /wizard/health answering 200
# within 5 minutes. Prints UPDATE_NOW_OK / UPDATE_NOW_FAIL with the reason the Mac would give, plus the installer log
# and the read-back checks, so a Mac's "update didn't finish" can be reproduced without the Mac. (The Mac also
# copies the disk first; that part is not reproduced here.) The verdict is update_verdict.py, the Python twin of
# next/mac/Shared/OSUpdateVerdict.swift; next/mac/UPDATE-CHECKS.md lists every Mac-only check and where it is covered.
wait_up 2400
echo "--- testers channel (mac.sh reset beta)"; ctl testers-channel 150 | head -c 400; echo
echo "--- update-check"; chk=$(ctl update-check 150); printf '%s\n' "$chk" | head -c 900; echo
TARGET=$(printf '%s' "$chk" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("latest") or "")' 2>/dev/null || true)
echo "target: ${TARGET:-?}"
echo "--- update-now"; ctl update-now 900 | head -c 900; echo
# The Mac's own wait (OSUpdateVerdict.finished): "not installing" ends it only once the install was seen running, the
# target already landed, or 3 minutes passed (the installer starts detached; try-wizard#412).
VERDICT="$HERE/fresh-guest-scenarios/update_verdict.py"
s=$(date +%s); st=; saw=0
while (( $(date +%s) - s < 2700 )); do
  sleep 15
  st=$(ctl update-status 120 2>/dev/null || true)
  printf '%s\n' "$st" > "$W/update-status.json"
  inst=$(printf '%s' "$st" | python3 -c 'import json,sys;d=json.load(sys.stdin);print("installing" if d.get("installing") else "idle", d.get("installed"), d.get("receipt"))' 2>/dev/null || echo "no answer")
  echo "$(( $(date +%s) - s ))s: $inst"
  [[ "$inst" == installing* ]] && saw=1
  [[ "$inst" == idle* ]] && python3 "$VERDICT" finished "$W/update-status.json" "$TARGET" "$saw" "$(( $(date +%s) - s ))" && break
done
echo "--- update-status"; printf '%s\n' "$st" | head -c 3000; echo
health=000; hs=$(date +%s)
while (( $(date +%s) - hs < 300 )); do
  health=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: 127.0.0.1:48023" "http://127.0.0.1:48723/wizard/health" || true)
  [ "$health" = 200 ] && break; sleep 10
done
echo "window /wizard/health: $health after $(( $(date +%s) - hs ))s"
gsh <<'EOF' 2>&1 | tee "$W/guest-after.log"
echo "--- release.json (read-back)"; python3 -c '
import json; r=json.load(open("/home/wizard/.wizard-os/release.json"))
print(r.get("release"), r.get("status"), "install_rc", r.get("install_rc"))
for c in r.get("checks", []):
    if not c.get("ok"): print("  NOT OK", "core" if c.get("core") else "drift", c.get("name"), "| observed:", c.get("observed"), "| release:", c.get("expected"))' 2>&1
echo "--- containers"; docker ps -a --format '{{.Names}} {{.Image}} {{.Status}}' | head -40
echo "--- install.log (tail)"; tail -n 150 /home/wizard/.wizard-os/install.log 2>&1
EOF
ctl update-log 30 > "$W/update-log.txt" 2>&1 || true
echo "--- result"
python3 "$VERDICT" judge "$W/update-status.json" "$TARGET" "$health"
