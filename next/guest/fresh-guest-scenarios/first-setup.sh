#!/bin/bash
# fresh-guest.sh scenario: a fresh Mac's first-setup WizardOS update, guest side (try-wizard#380). The Mac app records
# the release whose setup page it showed; the Host sends `wizard-ctl update-to <that release>`. Here: this checkout's
# wizard-ctl and wizard-update-to go in (as the Mac's bundled code-only update puts them), the shown release is
# wizard-os releases/stable now (what WizardSetupPageSource.fetch resolves), and the check is that the guest ends on
# exactly that release with exactly its pinned setup page.
wait_up 2400
SHOWN=$(curl -fsSL "https://raw.githubusercontent.com/humanitylabs-org/wizard-os/main/releases/stable" | tr -d '[:space:]')
PIN=$(curl -fsSL "https://raw.githubusercontent.com/humanitylabs-org/wizard-os/main/releases/$SHOWN.json" \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["components"]["wizard-setup"]["commit"])')
echo "setup page shown: WizardOS $SHOWN (wizard-setup $PIN)"
put_overlay opt/wizard/bin/wizard-ctl
put_overlay opt/wizard/bin/wizard-update-to
echo "--- before"; ctl update-status 120 | python3 -c 'import json,sys;d=json.load(sys.stdin);print({k:d.get(k) for k in ("mode","channel","installed","latest","stable")})'
echo "--- the old first-setup question (update-check)"; ctl update-check 150 | head -c 300; echo
echo "--- update-to $SHOWN"; ctl "update-to $SHOWN" 900 | head -c 600; echo
s=$(date +%s); installed=
while (( $(date +%s) - s < 2400 )); do
  sleep 30
  st=$(ctl update-status 120 2>/dev/null || true)
  installed=$(printf '%s' "$st" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("installed") or "", "installing" if d.get("installing") else "")' 2>/dev/null || true)
  echo "$(( $(date +%s) - s ))s: $installed"
  [[ "$installed" == "$SHOWN " ]] && break
done
echo "--- setup page"; ctl setup-page 600 | head -c 300; echo
sleep 40
page=$(setup_api /api/version); echo "$page"
echo "--- result"
python3 - "$SHOWN" "$PIN" "$installed" "$page" <<'PY'
import json, sys
shown, pin, installed, page = sys.argv[1], sys.argv[2], sys.argv[3].strip(), sys.argv[4]
try: commit = json.loads(page).get("commit", "")
except ValueError: commit = ""
ok = installed == shown and commit.startswith(pin[:8])
print(f"FIRST_SETUP_{'OK' if ok else 'FAIL'}: installed {installed or '?'} (shown {shown}), setup page {commit[:12] or '?'} (pin {pin[:12]})")
sys.exit(0 if ok else 1)
PY
