#!/bin/bash
# Fresh Mac check (.github/workflows/fresh-mac.yml): set up a candidate Wizard.app on a real Mac (Thales) the way a new
# owner does, end to end, and write a verdict. Miguel, 6 Dec 2026: most Mac fixes merged "could not be tried on the test
# machine" (the Builder's tester runs on Linux) and fresh Macs broke (#306 bundled guest update rolls back, #307 brain
# step times out, #308 App Store can't reach the index). This is the gate those changes now pass before they merge.
#
#   fresh-mac-check.sh <Wizard-x.dmg> <evidence dir>
#
# Env: FEED_URL (default os-beta/latest.json: the disk a fresh Mac gets with a tester app), WIZARD_QA_ANTHROPIC_KEY or
# WIZARD_QA_OPENROUTER_KEY (setup's brain step, "Use an API key"; read from the env, never argv), STORE_APP (default
# wizard-notes), QA_TIMEOUT (seconds for the disk download + first boot, default 2400), ADVISORY (comma list of step ids
# that are reported but do not fail).
#
# Steps (ids are what VERDICT.md, results.json and the Builder read):
#   install    DMG installs, codesign --verify --deep --strict passes
#   boot       the disk downloads from the feed, WizardOS boots, the window leaves "Setting up", /wizard/health 200
#   guest      the bundled guest update does not roll back or fail (transaction.json phase), no rollback screen
#   name       setup's name saves (POST /api/name 200, /api/state shows it)
#   brain      Claude connects with the key and the wake-up check gets a reply
#   phone      the phone step's Connect shows a pairing (Tailscale sign-in link or wizard://connect link)
#   chat       setup finishes and the first chat gets the agent's reply
#   store      the window's App Store lists apps from the App Index
#   install-app one Store app installs (App Manager, as the Store's Get does) and shows as installed in the window
#   messenger  Messenger is installed on the fresh Wizard
# Exit 0 PASS: every non-advisory step passed. 1 FAIL: a step failed. 2 BLOCKED: nothing failed, but a step could not be
# tried for a reason outside the change (no brain key on this runner). Never prints the key.
set -u
DMG=${1:?usage: fresh-mac-check.sh <dmg> <evidence dir>}; EV=${2:?evidence dir}
HERE="$(cd "$(dirname "$0")/.." && pwd)"          # next/mac (qa.sh, qa-guest.sh)
# Its own data home (the app's DataHome preference, its internal-test identity): never the daily "Wizard MVP" VM.
AS=${FRESH_MAC_DATA_HOME:-"$HOME/Library/Application Support/Wizard Fresh Mac Check"}
APP="$HOME/Applications/WizardOS.app"         # where the DMG's Install WizardOS package puts it (try-wizard#250)
FEED_URL=${FEED_URL:-https://downloads.aiwizards.com/os-beta/latest.json}
STORE_APP=${STORE_APP:-wizard-notes}
ADVISORY=",${ADVISORY:-},"
B=http://127.0.0.1:48030      # setup front door
U=http://127.0.0.1:48023      # the window's door (Wizard UX, Store data)
mkdir -p "$EV"; exec > >(tee "$EV/fresh-mac-check.log") 2>&1
RES="$EV/results.jsonl"; : > "$RES"
T_START=$(date +%s)

now() { python3 -c 'import time;print(time.time())'; }
since() { python3 -c "import time;print('%.1f'%(time.time()-$1))"; }
# result <id> PASS|FAIL|SKIP "<plain detail>"
result() {
  python3 - "$1" "$2" "$3" "$RES" <<'PY'
import json, sys
step, verdict, detail, out = sys.argv[1:5]
with open(out, 'a') as f:
    f.write(json.dumps({'step': step, 'verdict': verdict, 'detail': detail[:600]}) + '\n')
PY
  echo "RESULT $1 $2 $3"
}
qa() { bash "$HERE/qa.sh" "$1"; }
state_json() { /tmp/wizard-mvp-qa-post state >/dev/null 2>&1; sleep 0.3; cat /tmp/wizard-mvp-qa-state.json 2>/dev/null || echo '{}'; }
state() { state_json | python3 -c "import json,sys;d=json.load(sys.stdin);print(d.get('overlayHidden'),'|',d.get('title',''),'|',d.get('subtitle',''),'|',d.get('url',''))" 2>/dev/null; }
snap() { qa "snapshot /tmp/fmc-$1.png"; sleep 2; mv -f "/tmp/fmc-$1.png" "$EV/$1.png" 2>/dev/null || true; }
guest() { bash "$HERE/qa-guest.sh" "$1"; }
as_wizard() { guest "sudo -iu wizard env XDG_RUNTIME_DIR=/run/user/1000 bash -lc $(printf '%q' "$1")"; }
jget() { curl -s -m "${2:-20}" "$1"; }
stop_wizard() {
  pkill -f '/WizardOS.app/Contents/MacOS/Wizard$' 2>/dev/null; pkill -x Wizard 2>/dev/null
  pkill -TERM -f "Wizard Host.app/Contents/MacOS" 2>/dev/null
  for _ in $(seq 1 90); do pgrep -f "Wizard Host.app/Contents/MacOS" >/dev/null || return 0; sleep 1; done
  pkill -KILL -f "Wizard Host.app/Contents/MacOS" 2>/dev/null; return 0
}
keep_files() {
  mkdir -p "$EV/support"
  cp "$AS/updates/"*.json "$EV/support/" 2>/dev/null
  cp "$AS/host-status.json" "$EV/support/" 2>/dev/null
  cp "$AS/os/manifest.json" "$EV/support/disk-manifest.json" 2>/dev/null
  tail -400 "$AS/logs/host.log" > "$EV/support/host.log.tail" 2>/dev/null
  # The guest's private updater log (#295: it was lost with the disk at cleanup).
  guest 'tail -300 /var/log/wizard/updater.log 2>/dev/null; ls -la /var/log/wizard 2>/dev/null' > "$EV/support/guest-updater.log" 2>/dev/null
}
finish() {
  keep_files
  python3 - "$RES" "$EV" "$ADVISORY" "$T_START" <<'PY'
import json, sys, time
res, ev, advisory, t0 = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
rows = [json.loads(l) for l in open(res) if l.strip()]
order = ['install', 'boot', 'guest', 'name', 'brain', 'phone', 'chat', 'store', 'install-app', 'messenger']
by = {r['step']: r for r in rows}
for s in order:
    by.setdefault(s, {'step': s, 'verdict': 'NOT RUN', 'detail': 'an earlier step stopped the check'})
failed = [s for s in order if by[s]['verdict'] != 'PASS' and f',{s},' not in advisory]
hard = [s for s in failed if by[s]['verdict'] != 'BLOCKED']
verdict = 'PASS' if not failed else 'FAIL' if hard else 'BLOCKED'
mins = round((time.time() - t0) / 60, 1)
out = {'verdict': verdict, 'failed': failed, 'minutes': mins, 'steps': [by[s] for s in order]}
json.dump(out, open(f'{ev}/results.json', 'w'), indent=1)
lines = [f'# Fresh Mac check: {verdict}', '', f'{mins} min. Failed: {", ".join(failed) or "none"}', '',
         '| Step | Result | Detail |', '|---|---|---|']
for s in order:
    v = by[s]['verdict'] + (' (advisory)' if f',{s},' in advisory else '')
    lines.append(f"| {s} | {v} | {by[s]['detail'].replace('|', '/').replace(chr(10), ' ')} |")
open(f'{ev}/VERDICT.md', 'w').write('\n'.join(lines) + '\n')
print('\n'.join(lines))
sys.exit({'PASS': 0, 'FAIL': 1, 'BLOCKED': 2}[verdict])
PY
  RC=$?
  echo "== clean up: stop Wizard, remove the disk (evidence stays)"
  stop_wizard; rm -rf "$AS/os" "$AS/os-staging"
  defaults delete org.humanitylabs.wizard.mvp >/dev/null 2>&1 || true
  exit $RC
}

echo "== Fresh Mac check $(date -u +%FT%TZ) on $(hostname -s), macOS $(sw_vers -productVersion), feed $FEED_URL"
bash "$HERE/qa.sh" state >/dev/null 2>&1   # compiles the QA poster once

# ---- install ----
echo "== stop any Wizard; wipe WizardOS, logs, prefs and the files-folder choice (a brand-new Mac)"
stop_wizard
rm -rf "$AS"
defaults delete org.humanitylabs.wizard.mvp >/dev/null 2>&1 || true
mkdir -p "$AS"; touch "$AS/dev-shell"     # QA only: root shell into the guest (qa-guest.sh)
defaults write org.humanitylabs.wizard.mvp DataHome "$AS"
MNT=$(hdiutil attach -nobrowse -readonly "$DMG" | awk -F'\t' '/\/Volumes\//{print $NF}')
# The DMG keeps the app under the hidden name .WizardOS.app since the Install WizardOS package (try-wizard#250).
SRC=$(find "${MNT:-/nonexistent}" -maxdepth 1 -name '*.app' -print -quit 2>/dev/null)
rm -rf "$APP"; mkdir -p "$(dirname "$APP")"
if [ -n "$SRC" ] && ditto "$SRC" "$APP"; then
  hdiutil detach -quiet "$MNT"
  if codesign --verify --deep --strict "$APP" 2>"$EV/codesign.txt"; then
    V=$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null); BLD=$(defaults read "$APP/Contents/Info.plist" CFBundleVersion 2>/dev/null)
    result install PASS "WizardOS $V (build $BLD) installed from the DMG; codesign --verify --deep --strict ok"
  else
    result install FAIL "codesign --verify failed: $(tail -2 "$EV/codesign.txt" | tr '\n' ' ')"; finish
  fi
else
  result install FAIL "the DMG did not mount or has no app"; finish
fi
defaults write org.humanitylabs.wizard.mvp QAHooks -bool true
defaults write org.humanitylabs.wizard.mvp osFeedURL "$FEED_URL"
curl -fsS -m 30 "$FEED_URL" > "$EV/feed.json" && python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("disk feed:",{k:d.get(k) for k in ("version","bytes","minAppBuild")})' "$EV/feed.json"

# ---- boot ----
echo "== launch, On this Mac, Use ~/Wizard"
open "$APP"; sleep 4
qa choose-this-mac; sleep 2; snap 0-files-folder-prompt
T0=$(now); qa files-folder
seen=""; ROLLBACK_SEEN=""
while :; do
  s=$(state); [ "$s" != "$seen" ] && { echo "$(since "$T0")s $s"; seen="$s"; }
  case "$s" in *"didn't go in"*|*"Putting WizardOS back"*) [ -n "$ROLLBACK_SEEN" ] || { ROLLBACK_SEEN="$s"; snap 1-rollback-screen; };; esac
  case "$s" in *"Setting up"*) [ -f "$EV/1-download.png" ] || snap 1-download;; esac
  case "$s" in True*) break;; *"Get WizardOS"*|*"Couldn"*) result boot FAIL "the window stopped at: $s"; snap 1-boot-failure; finish;; esac
  python3 -c "import time,sys;sys.exit(0 if time.time()-$T0<${QA_TIMEOUT:-2400} else 1)" || { result boot FAIL "no setup page in the window after ${QA_TIMEOUT:-2400}s (last: $s)"; snap 1-boot-timeout; finish; }
  sleep 1
done
H=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "$U/wizard/health")
DISK=$(python3 -c "import json;d=json.load(open('$AS/os/manifest.json'));print(d.get('version'),d.get('wizardos_release') or d.get('release') or '')" 2>/dev/null)
snap 2-setup-in-window
[ "$H" = 200 ] && result boot PASS "disk $DISK booted; setup in the window after $(since "$T0")s; /wizard/health 200" \
               || result boot FAIL "setup showed after $(since "$T0")s but /wizard/health answered $H"

# ---- guest ----
echo "== bundled guest update: wait for it to finish (transaction.json)"
TJ="$AS/updates/transaction.json"; PH=""
for i in $(seq 1 180); do      # up to 15 min
  PH=$(python3 -c "import json;print(json.load(open('$TJ')).get('phase',''))" 2>/dev/null)
  case "$PH" in guest-activated|guest-rolled-back|install-failed|native-activated) break;; esac
  [ -z "$PH" ] && [ -f "$AS/updates/guest-receipt.json" ] && break
  s=$(state); case "$s" in *"didn't go in"*|*"Putting WizardOS back"*) [ -n "$ROLLBACK_SEEN" ] || { ROLLBACK_SEEN="$s"; snap 3-rollback-screen; };; esac
  # No transaction at all after 3 min of setup: nothing bundled to apply (the disk already carries it).
  [ -z "$PH" ] && [ "$i" -ge 36 ] && break
  sleep 5
done
cp "$TJ" "$EV/guest-transaction.json" 2>/dev/null
ERR=$(python3 -c "import json;print(json.load(open('$TJ')).get('error') or '')" 2>/dev/null)
if [ "$PH" = guest-rolled-back ] || [ "$PH" = install-failed ] || [ -n "$ROLLBACK_SEEN" ]; then
  result guest FAIL "bundled guest update phase '${PH:-?}'${ERR:+: $ERR}${ROLLBACK_SEEN:+; window showed: $ROLLBACK_SEEN}"
elif [ "$PH" = guest-activated ] || [ "$PH" = native-activated ]; then
  result guest PASS "bundled guest update applied (phase $PH)"
elif [ -z "$PH" ]; then
  result guest PASS "no bundled guest update was needed (no transaction; receipt $( [ -f "$AS/updates/guest-receipt.json" ] && echo present || echo absent))"
else
  result guest FAIL "bundled guest update did not finish in 15 min (phase $PH)"
fi
for _ in $(seq 1 60); do curl -fsS -m 5 -o /dev/null "$B/healthz" && break; sleep 5; done

# ---- name ----
J=(-H content-type:application/json)
NC=$(curl -s -o "$EV/name.json" -w '%{http_code}' -m 60 "${J[@]}" -XPOST "$B/api/name" -d '{"name":"Merlin"}')
SN=$(jget "$B/api/state" | tee "$EV/state-after-name.json" | python3 -c "import json,sys;print(json.load(sys.stdin).get('name') or '')" 2>/dev/null)
[ "$NC" = 200 ] && [ "$SN" = Merlin ] && result name PASS "name saved (POST /api/name 200, state name=Merlin)" \
  || { result name FAIL "POST /api/name answered HTTP $NC, state name='$SN'"; snap 4-name-failure; }

# ---- brain ----
if [ -n "${WIZARD_QA_ANTHROPIC_KEY:-}${WIZARD_QA_OPENROUTER_KEY:-}" ]; then
  t=$(now)
  python3 -c 'import json,os;a=os.environ.get("WIZARD_QA_ANTHROPIC_KEY");print(json.dumps({"kind":"apikey","provider":"anthropic" if a else "openrouter","key":a or os.environ["WIZARD_QA_OPENROUTER_KEY"]}))' \
    | curl -s -m 200 "${J[@]}" -XPOST "$B/api/brain" -d @- > "$EV/brain.json"
  BL=$(python3 -c "import json;d=json.load(open('$EV/brain.json'));print((d.get('brain') or {}).get('label') or 'ERROR '+str(d.get('error','')))" 2>/dev/null)
  curl -s -m 300 -XPOST "$B/api/verify" > "$EV/verify.json"
  RP=$(python3 -c "import json;d=json.load(open('$EV/verify.json'));print((d.get('reply') or '').replace(chr(10),' ')[:160])" 2>/dev/null)
  VE=$(python3 -c "import json;d=json.load(open('$EV/verify.json'));print(d.get('error') or '')" 2>/dev/null)
  [ -n "$RP" ] && result brain PASS "brain '$BL' answered the wake-up check in $(since "$t")s: $RP" \
               || { result brain FAIL "brain '$BL': no wake-up reply after $(since "$t")s ${VE:+($VE)}"; snap 5-brain-failure; }
else
  result brain BLOCKED "no brain key on this runner (repository secret WIZARD_QA_ANTHROPIC_KEY or WIZARD_QA_OPENROUTER_KEY), so setup's brain step could not be tried"
fi

# ---- phone ----
curl -s -m 60 "${J[@]}" -XPOST "$B/api/phone/start" -d '{}' > "$EV/phone.json"
PHONE=$(python3 - "$EV/phone.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    print(f'FAIL no answer ({e})'); sys.exit()
step = d.get('step')
if d.get('connect_url'):
    print(f"PASS step {step}: pairing link {d['connect_url'][:20]}… for {d.get('address')}")
elif d.get('signin') and d.get('signin_url'):
    print(f'PASS step {step}: Tailscale sign-in link shown for {d.get("this_device")}')
else:
    print(f"FAIL step {step}: no pairing shown{(' (' + str(d.get('error')) + ')') if d.get('error') else ''}")
PY
)
result phone "${PHONE%% *}" "${PHONE#* }"; snap 6-phone

# ---- chat ----
SID=""
if grep -q '"step": "brain", "verdict": "PASS"' "$RES"; then
  TF=$(now); FIN=$(curl -s -m 60 -XPOST "$B/api/finish"); echo "$FIN" > "$EV/finish.json"
  SID=$(echo "$FIN" | python3 -c "import json,sys;print(json.load(sys.stdin).get('firstSessionId') or '')" 2>/dev/null)
  R=""
  for _ in $(seq 1 150); do
    [ -n "$SID" ] || break
    R=$(curl -s -m 10 "$U/wizard/hermes/api/sessions/$SID/messages?limit=50" | python3 -c "
import json,sys
d=json.load(sys.stdin); ms=(d.get('data') or d.get('messages')) if isinstance(d,dict) else d
txt=[m.get('content') for m in ms or [] if m.get('role')=='assistant' and isinstance(m.get('content'),str) and m.get('content').strip()]
print(txt[-1].replace(chr(10),' ')[:160] if txt else '')" 2>/dev/null)
    [ -n "$R" ] && break; sleep 2
  done
  [ -n "$R" ] && result chat PASS "setup finished; first chat replied in $(since "$TF")s: $R" \
              || result chat FAIL "setup finish ${SID:+made chat $SID but it got}${SID:-gave no first chat; }no reply in 300s"
  qa reload; sleep 8; snap 7-wizard-ux
elif grep -q '"step": "brain", "verdict": "BLOCKED"' "$RES"; then
  result chat BLOCKED "not tried: no brain key on this runner"
else
  result chat FAIL "not tried: setup cannot finish without a working brain"
fi

# ---- store ----
SC=$(curl -s -o "$EV/store-index.json" -w '%{http_code}' -m 60 "$U/wizard-os-home/store-data/wizard/v1/index/search?limit=100&offset=0")
NAPPS=$(python3 -c "
import json
d=json.load(open('$EV/store-index.json'))
items=d if isinstance(d,list) else (d.get('apps') or d.get('items') or d.get('results') or d.get('data') or [])
print(len(items) if isinstance(items,list) else 0)" 2>/dev/null || echo 0)
[ "$SC" = 200 ] && [ "${NAPPS:-0}" -gt 0 ] && result store PASS "the window's App Store lists $NAPPS apps from the App Index" \
  || result store FAIL "App Index through the window: HTTP $SC, $NAPPS apps"

# ---- install-app ----
installed_ids() { curl -s -m 30 "$U/wizard-os-home/store-data/wizard/v1/installed-apps" | tee "$EV/installed-apps.json" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items=d if isinstance(d,list) else (d.get('apps') or d.get('items') or d.get('installed') or d.get('data') or [])
print(' '.join(str(a.get('id') or a.get('app_id') or a.get('appId') or '') if isinstance(a,dict) else str(a) for a in items))" 2>/dev/null; }
t=$(now)
as_wizard "/home/wizard/.local/bin/wam install $STORE_APP; echo install_exit=\$?" > "$EV/install-app.log" 2>&1
IE=$(grep -o 'install_exit=[0-9]*' "$EV/install-app.log" | tail -1 | cut -d= -f2)
IDS=$(installed_ids)
if [ "$IE" = 0 ] && [[ " $IDS " == *"$STORE_APP"* ]]; then
  result install-app PASS "$STORE_APP installed in $(since "$t")s and shows as installed in the window"
else
  result install-app FAIL "wam install $STORE_APP exit ${IE:-none}; installed in the window: ${IDS:-nothing}"
fi

# ---- messenger ----
[[ " $IDS " == *messenger* ]] && result messenger PASS "Messenger is installed on the fresh Wizard" \
  || result messenger FAIL "Messenger is not installed on the fresh Wizard (installed: ${IDS:-nothing})"
snap 8-end
finish
