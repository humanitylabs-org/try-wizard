#!/bin/bash
# Fresh Mac check (.github/workflows/fresh-mac.yml): set up a candidate Wizard.app on a real Mac (Thales) the way a new
# owner does, end to end, and write a verdict. Miguel, 6 Dec 2026: most Mac fixes merged "could not be tried on the test
# machine" (the Builder's tester runs on Linux) and fresh Macs broke (#306 bundled guest update rolls back, #307 brain
# step times out, #308 App Store can't reach the index). James, 9 Dec 2026 (try-wizard#387): advisory, never a merge
# gate; it runs once a day on the newest tester build and on demand. This is the one full fresh-Mac test (README in
# next/mac/tools/FRESH-MAC.md): a PR that changes the setup flow changes it in the same PR.
#
#   fresh-mac-check.sh <Wizard-x.dmg> <evidence dir>
#
# Waits like a person (fresh-mac-wait.sh): every step waits until its screen reports ready (setup /api/state 200 and its
# field shown in the window), acts, and when the action does not take, waits for ready again and retries. Only a step
# still not done at its time limit decides. A step that fails because of the test itself (the window's QA hook does
# not answer, an answer the test can't read) is TEST-FAULT, never a product failure.
#
# Starts from a saved installed Mac (SNAPSHOT_DIR, try-wizard#387): the data home of an earlier from-zero run, saved
# right after its disk downloaded, booted and took the bundled guest update, keyed by the disk version. A run goes
# from zero (and saves a new snapshot) when there is none for the feed's disk version, when it is older than
# SNAPSHOT_MAX_DAYS (default 7: one true from-zero run a week), or when FULL=true.
#
# Env: FEED_URL (default os-beta/latest.json: the disk a fresh Mac gets with a tester app), WIZARD_QA_ANTHROPIC_KEY or
# WIZARD_QA_OPENROUTER_KEY (setup's brain step: a `claude setup-token` connects as the owner's Claude sign-in, an API
# key through "Use an API key"; read from the env, never argv; fresh-mac-first-chat.py), STORE_APP (default
# wizard-notes), QA_TIMEOUT (seconds for the disk download + first boot, default 2400), ADVISORY (comma list of step ids
# that are reported but do not fail), SNAPSHOT_DIR (where saved installed Macs live; unset = always from zero),
# SNAPSHOT_MAX_DAYS, FULL (true = from zero).
#
# Steps (ids are what VERDICT.md, results.json and the Builder read):
#   install    DMG installs, codesign --verify --deep --strict passes
#   boot       the disk downloads from the feed, WizardOS boots, the window leaves "Setting up", /wizard/health 200
#   guest      the bundled guest update does not roll back or fail (transaction.json phase), no rollback screen
#   name       setup's name saves (POST /api/name 200, /api/state shows it)
#   brain      Claude connects (Claude sign-in hand-over, or the API key) and the wake-up check gets a reply
#   phone      the phone step's Connect shows a pairing (Tailscale sign-in link or wizard://connect link)
#   chat       setup finishes (Start chatting) and one message sent into the first chat gets the agent's reply
#   store      the window's App Store lists apps from the App Index
#   install-app one Store app installs (App Manager, as the Store's Get does) and shows as installed in the window
#   messenger  Messenger is installed on the fresh Wizard
#   panes      each setup pane (Importer, Messages, the phone steps) and the installed Store app opens in the window
#              styled and running: no CSP refusal of its own files, not unstyled, ready signal within 20 s (#468)
# Exit 0 PASS: every non-advisory step passed. 1 FAIL: a step failed. 2 BLOCKED: nothing failed, but a step could not be
# tried for a reason outside the change (no brain key on this runner, or macOS waiting for a disk permission nobody on
# the runner can give: the data home on an external disk, try-wizard#404). 3 TEST-FAULT: nothing failed in the product, but
# the test itself could not drive a step (never filed as a product bug). Never prints the key.
set -u
DMG=${1:?usage: fresh-mac-check.sh <dmg> <evidence dir>}; EV=${2:?evidence dir}
HERE="$(cd "$(dirname "$0")/.." && pwd)"          # next/mac (qa.sh, qa-guest.sh)
# Its own data home (the app's DataHome preference, its internal-test identity): never the daily "Wizard MVP" VM.
AS=${FRESH_MAC_DATA_HOME:-"$HOME/Library/Application Support/Wizard Fresh Mac Check"}
APP="$HOME/Applications/WizardOS.app"         # its own copy (the daily /Applications one is left alone)
FEED_URL=${FEED_URL:-https://downloads.aiwizards.com/os-beta/latest.json}
STORE_APP=${STORE_APP:-wizard-notes}
ADVISORY=",${ADVISORY:-},"
B=http://127.0.0.1:48030      # setup front door
U=http://127.0.0.1:48023      # the window's door (Wizard UX, Store data)
mkdir -p "$EV"; exec > >(tee "$EV/fresh-mac-check.log") 2>&1
RES="$EV/results.jsonl"; : > "$RES"
T_START=$(date +%s)
# shellcheck source=fresh-mac-wait.sh
. "$HERE/tools/fresh-mac-wait.sh"
START_MODE="from zero"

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
QA_POST=${QA_POSTER:-/tmp/wizard-mvp-qa-post}   # the poster qa.sh builds (tests point it elsewhere)
qa() { bash "$HERE/qa.sh" "$1"; }
state_json() { "$QA_POST" state >/dev/null 2>&1; sleep 0.3; cat /tmp/wizard-mvp-qa-state.json 2>/dev/null || echo '{}'; }
state() { state_json | python3 -c "import json,sys;d=json.load(sys.stdin);print(d.get('overlayHidden'),'|',d.get('title',''),'|',d.get('subtitle',''),'|',d.get('url',''))" 2>/dev/null; }
# snap <name>: the window's own picture (QA hook); when the window can't take one (frozen, or the hook unreachable), a
# picture of the whole screen that does not go through the app (try-wizard#404: 9 runs left no picture at all).
snap() {
  qa "snapshot /tmp/fmc-$1.png"; sleep 2
  mv -f "/tmp/fmc-$1.png" "$EV/$1.png" 2>/dev/null || screencapture -x "$EV/$1-screen.png" 2>/dev/null || true
}
app_pid() { pgrep -f '/WizardOS.app/Contents/MacOS/Wizard$' | head -1; }
# The QA poster itself works (built and able to post): without it the test can't see the window (a TEST-FAULT).
poster_ok() { [ -x "$QA_POST" ] && "$QA_POST" ping >/dev/null 2>&1; }
# diagnose <name>: what a person would look at when the window does not answer (try-wizard#404): the whole screen, where
# the app's main thread is (sample), which Wizard processes run from where, and what the data home holds.
diagnose() {
  mkdir -p "$EV/support"
  caffeinate -u -t 3 >/dev/null 2>&1 & sleep 2   # wake the display, so a macOS prompt shows in the picture (#404: black)
  screencapture -x "$EV/$1-screen.png" 2>/dev/null || echo "screencapture failed" >> "$EV/support/$1-diagnose.txt"
  local pid; pid=$(app_pid)
  { echo "== $(date -u +%FT%TZ) $1"; echo "HOME=$HOME; account home: $(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
    echo "app pid: ${pid:-none}"; echo "== Wizard processes"; ps -axo pid,ppid,etime,stat,command | grep -i '[W]izard'
    echo "== QA poster"; ls -la "$QA_POST"* 2>&1; poster_ok && echo "poster runs: yes" || echo "poster runs: NO"
    echo "== QA state file"; ls -la /tmp/wizard-mvp-qa-state.json 2>&1
    echo "== data home $AS"; ls -laR "$AS" 2>&1 | grep -v '^total' | head -80
    echo "== data home volume"; df -P "$AS" 2>&1 | tail -1; diskutil info "$(df -P "$AS" 2>/dev/null | awk 'NR==2{print $NF}')" 2>&1 | grep -E 'Device Location|Removable Media|Protocol|Volume Name'
    echo "== privacy (TCC) log, last 15 min"; log show --last 15m --style compact --predicate 'subsystem == "com.apple.TCC"' 2>/dev/null | grep -iE 'wizard|RemovableVolumes' | tail -40
  } >> "$EV/support/$1-diagnose.txt" 2>&1
  [ -n "$pid" ] && sample "$pid" 5 -file "$EV/support/$1-sample.txt" >/dev/null 2>&1
  echo "diagnosed $1: $(ls "$EV/$1-screen.png" "$EV/support/$1-sample.txt" 2>/dev/null | xargs -n1 basename 2>/dev/null | tr '\n' ' ')"
}
# disk_wait <sample file>: prints the stuck call when the app's main thread spent the whole sample in one file-system
# call (mkdir, open, stat ...) while its data home is on a disk that is not the Mac's own. That is macOS holding the
# app's first write behind its "WizardOS would like to access files on a removable volume" prompt, which nobody on the
# runner can answer (try-wizard#404: 40 minutes in mkdirat, black screen). An owner's data home is on the internal disk.
data_home_external() {
  local mnt info; mnt=$(df -P "$AS" 2>/dev/null | awk 'NR==2{print $NF}'); [ -n "$mnt" ] || return 1
  info=$(diskutil info "$mnt" 2>/dev/null)
  if [ -n "$info" ]; then printf '%s\n' "$info" | grep -qE 'Device Location: *External|Removable Media: *(Removable|Yes)'
  else case "$mnt" in /Volumes/*) return 0;; *) return 1;; esac; fi
}
disk_wait() {
  [ -s "$1" ] && data_home_external || return 1
  python3 - "$1" <<'PY'
import re, sys
text = open(sys.argv[1], errors='replace').read()
m = re.search(r'^ +(\d+) Thread_\S+ +DispatchQueue_1: com\.apple\.main-thread.*$', text, re.M)
if not m:
    sys.exit(1)
total, body = int(m.group(1)), text[m.end():]
nxt = re.search(r'^ {4}\d+ Thread_', body, re.M)
body = body[:nxt.start()] if nxt else body
calls = r'(mkdirat|mkdir|openat|open|__open\w*|open\$NOCANCEL|stat\w*|fstatat\w*|lstat\w*|getattrlist\w*|access|faccessat|rename\w*|unlinkat)'
for line in body.splitlines():
    f = re.match(r'^[ +!:|]*(\d+) ' + calls + r'  \(in libsystem_kernel\.dylib\)', line)
    if f and int(f.group(1)) >= total * 0.95:
        print(f.group(2)); sys.exit(0)
sys.exit(1)
PY
}
guest() { bash "$HERE/qa-guest.sh" "$1"; }
# Is the setup field <id> shown in the window? Asks the page through the app's QA hook (qa.sh eval). 0 shown, 1 not,
# 2 can't tell; a JavaScript error or no answer from the hook counts in QA_FAULTS (a test-side problem).
QA_FAULTS=0
QA_EVAL=${QA_EVAL:-/tmp/wizard-mvp-qa-eval.txt}   # where the window's QA hook writes an eval's answer
# qa_eval <js> [tries]: the window's answer to one eval in its main frame (empty when the QA hook did not answer within
# tries x 0.3 s, default 10).
qa_eval() {
  rm -f "$QA_EVAL"; qa "eval $1"
  local a="" i; for ((i = 0; i < ${2:-10}; i++)); do a=$(cat "$QA_EVAL" 2>/dev/null); [ -n "$a" ] && break; sleep 0.3; done
  printf '%s' "$a"
}
fmc_field() {
  local a; a=$(qa_eval "(()=>{const e=document.getElementById('$1');return !!(e&&e.offsetParent!==null)})()")
  case "$a" in 1|true) return 0;; 0|false) return 1;; esac
  QA_FAULTS=$((QA_FAULTS + 1)); return 2
}
FMW_FIELD_CHECK=fmc_field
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
  # Every log the app and its Host wrote (host.log, console.log, app-hang.log and its samples), try-wizard#404.
  if [ -d "$AS/logs" ]; then
    mkdir -p "$EV/support/logs"; cp -R "$AS/logs/." "$EV/support/logs/" 2>/dev/null
    tail -400 "$AS/logs/host.log" > "$EV/support/host.log.tail" 2>/dev/null || echo "no $AS/logs/host.log" > "$EV/support/host.log.tail"
  else
    echo "no logs folder in the data home $AS (the app and its Host wrote no log there)" > "$EV/support/host.log.tail"
  fi
  ls -laR "$AS" 2>&1 | grep -v '^total' | head -200 > "$EV/support/data-home.txt"
  # The guest's private updater log (#295: it was lost with the disk at cleanup).
  guest 'tail -300 /var/log/wizard/updater.log 2>/dev/null; ls -la /var/log/wizard 2>/dev/null' > "$EV/support/guest-updater.log" 2>/dev/null
}
finish() {
  keep_files
  python3 - "$RES" "$EV" "$ADVISORY" "$T_START" <<'PY'
import json, sys, time
res, ev, advisory, t0 = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
rows = [json.loads(l) for l in open(res) if l.strip()]
order = ['install', 'boot', 'guest', 'name', 'brain', 'phone', 'chat', 'store', 'install-app', 'messenger', 'panes']
by = {r['step']: r for r in rows}
for s in order:
    by.setdefault(s, {'step': s, 'verdict': 'NOT RUN', 'detail': 'an earlier step stopped the check'})
failed = [s for s in order if by[s]['verdict'] != 'PASS' and f',{s},' not in advisory]
# A product failure wins; a step the test itself could not drive (TEST-FAULT) is never filed as a product bug.
# Steps that never ran (NOT RUN) take the verdict of the step that stopped the check: they are not failures of their
# own, so they stay out of product_failed (the daily bug's title and dedupe marker). NOT RUN with nothing that stopped
# the check means the test itself ended early: TEST-FAULT.
hard = [s for s in failed if by[s]['verdict'] == 'FAIL']
faults = [s for s in failed if by[s]['verdict'] == 'TEST-FAULT']
blocked = [s for s in failed if by[s]['verdict'] == 'BLOCKED']
verdict = ('PASS' if not failed else 'FAIL' if hard else 'TEST-FAULT' if faults else 'BLOCKED' if blocked
           else 'TEST-FAULT')
mins = round((time.time() - t0) / 60, 1)
start = open(f'{ev}/start-mode.txt').read().strip() if __import__('os').path.exists(f'{ev}/start-mode.txt') else 'from zero'
out = {'verdict': verdict, 'failed': failed, 'product_failed': hard, 'test_faults': faults, 'minutes': mins,
       'start': start, 'steps': [by[s] for s in order]}
json.dump(out, open(f'{ev}/results.json', 'w'), indent=1)
lines = [f'# Fresh Mac check: {verdict}', '', f'{mins} min, started {start}. Failed: {", ".join(failed) or "none"}', '',
         '| Step | Result | Detail |', '|---|---|---|']
for s in order:
    v = by[s]['verdict'] + (' (advisory)' if f',{s},' in advisory else '')
    lines.append(f"| {s} | {v} | {by[s]['detail'].replace('|', '/').replace(chr(10), ' ')} |")
open(f'{ev}/VERDICT.md', 'w').write('\n'.join(lines) + '\n')
print('\n'.join(lines))
sys.exit({'PASS': 0, 'FAIL': 1, 'BLOCKED': 2, 'TEST-FAULT': 3}[verdict])
PY
  RC=$?
  echo "== clean up: stop Wizard, remove the disk (evidence stays)"
  stop_wizard; rm -rf "$AS/os" "$AS/os-staging"
  defaults delete org.humanitylabs.wizard.mvp >/dev/null 2>&1 || true
  exit $RC
}

echo "== Fresh Mac check $(date -u +%FT%TZ) on $(hostname -s), macOS $(sw_vers -productVersion), feed $FEED_URL"
bash "$HERE/qa.sh" state >/dev/null 2>&1   # builds the QA poster once (qa.sh rebuilds it only when its source changes)
QA_TOOL=yes; poster_ok || QA_TOOL=no   # without it the test can't see the window (a TEST-FAULT)

# The disk a fresh Mac gets (the feed), read first: it picks the saved installed Mac to start from.
curl -fsS -m 30 "$FEED_URL" > "$EV/feed.json" && python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("disk feed:",{k:d.get(k) for k in ("version","bytes","minAppBuild")})' "$EV/feed.json"
DISK_VERSION=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("version") or "")' "$EV/feed.json" 2>/dev/null)
SNAP=""; [ -n "${SNAPSHOT_DIR:-}" ] && [ -n "$DISK_VERSION" ] && SNAP="$SNAPSHOT_DIR/disk-$DISK_VERSION"
snap_fresh() {   # the saved installed Mac for this disk exists and is younger than SNAPSHOT_MAX_DAYS
  [ -n "$SNAP" ] && [ -f "$SNAP/ready" ] && [ "${FULL:-false}" != true ] || return 1
  python3 -c "import os,sys,time;sys.exit(0 if time.time()-os.path.getmtime('$SNAP/ready')<${SNAPSHOT_MAX_DAYS:-7}*86400 else 1)"
}
clone_tree() { rm -rf "$2"; mkdir -p "$(dirname "$2")"; cp -cR "$1" "$2" 2>/dev/null || ditto "$1" "$2"; }   # APFS clone, else copy

# ---- install ----
echo "== stop any Wizard; wipe WizardOS, logs, prefs and the files-folder choice (a brand-new Mac)"
stop_wizard
rm -rf "$AS"
defaults delete org.humanitylabs.wizard.mvp >/dev/null 2>&1 || true
if snap_fresh; then
  START_MODE="from the saved installed Mac (disk $DISK_VERSION, saved $(date -u -r "$SNAP/ready" +%F 2>/dev/null))"
  echo "== start $START_MODE"; clone_tree "$SNAP/home" "$AS"
else
  START_MODE="from zero$([ "${FULL:-false}" = true ] && echo ' (asked for)')"
  mkdir -p "$AS"
fi
echo "$START_MODE" > "$EV/start-mode.txt"
touch "$AS/dev-shell"     # QA only: root shell into the guest (qa-guest.sh)
defaults write org.humanitylabs.wizard.mvp DataHome "$AS"
MNT=$(hdiutil attach -nobrowse -readonly "$DMG" | awk -F'\t' '/\/Volumes\//{print $NF}')
# WizardOS.app in the DMG (0.8.40-0.8.86: the hidden .WizardOS.app beside Install WizardOS.pkg).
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

# ---- boot ----
ROLLBACK_SEEN=""
# answer_prompts: answer On this Mac and Use ~/Wizard. files-folder is setFilesFolder in the app, which restarts an
# installed WizardOS, so it is sent without looking only to a Mac that has none yet (ASK_FOLDER=yes).
ASK_FOLDER=no; [[ "$START_MODE" == "from zero"* ]] && ASK_FOLDER=yes
answer_prompts() { qa choose-this-mac; [ "$ASK_FOLDER" = yes ] || return 0; sleep 2; qa files-folder; }
# prompt_title <state>: the overlay's title when it asks something ("Choose your shared folder", the welcome screen),
# else nothing. Only the title: the boot line under "Waking up your Wizard…" says "If macOS asks about a folder, click
# Allow.", and answering that restarted WizardOS every ~95 s for 40 min (try-wizard#424).
prompt_title() {
  local title; title=$(printf '%s' "$1" | awk -F' [|] ' 'NR==1{print $2}')
  case "$title" in *"Choose"*|*"folder"*|*"Where"*|*"Welcome"*) echo "$title";; esac
}
# launch_window <tag>: open the app, answer On this Mac and Use ~/Wizard, and wait until the window leaves "Setting up".
# Sets BOOT_OK (yes/no) and BOOT_WHY. Each prompt is answered once it can be (the overlay asks, then the next).
launch_window() {
  local tag=$1 seen="" s
  # Each launch starts without a state file, so "the window answered" means this launch's app answered, also after a
  # relaunch (try-wizard#404).
  rm -f /tmp/wizard-mvp-qa-state.json
  open "$APP"
  fmw_until 60 1 sh -c 'pgrep -f "/WizardOS.app/Contents/MacOS/Wizard$" >/dev/null' || true
  # A relaunch (tag 9) has its answers already, as on a person's Mac: nothing is asked, so nothing is answered.
  sleep 2
  if [ "$tag" = 1 ]; then
    qa choose-this-mac; sleep 2; snap 0-files-folder-prompt
    [ "$ASK_FOLDER" = no ] || qa files-folder
  else
    ASK_FOLDER=no
  fi
  T0=$(now)
  BOOT_OK=no; BOOT_WHY=""; DISK_WAIT=""; local silent_diag="" last_poke=$T0
  while :; do
    s=$(state); [ "$s" != "$seen" ] && { echo "$(since "$T0")s $s"; seen="$s"; }
    # The window has not answered its QA hook (no state file): once after 60 s, look at the screen and the main thread;
    # every 2 min answer the two prompts again, as a person clicks again on a window that seems stuck.
    if [ ! -s /tmp/wizard-mvp-qa-state.json ]; then
      python3 -c "import time,sys;sys.exit(0 if time.time()-$T0>${QA_SILENT:-60} else 1)" && [ -z "$silent_diag" ] && { silent_diag=1; diagnose "$tag-silent-60s"
        # macOS is holding the app's first write behind a permission prompt nobody here can answer: say so now
        # instead of waiting 40 minutes and filing it as a WizardOS bug (try-wizard#404).
        if DISK_WAIT=$(disk_wait "$EV/support/$tag-silent-60s-sample.txt"); then
          BOOT_WHY="macOS is waiting for permission for WizardOS to use the disk its data home is on ($(df -P "$AS" 2>/dev/null | awk 'NR==2{print $NF}')): the app's main thread sat in $DISK_WAIT for the whole sample. On this runner, allow WizardOS once in System Settings > Privacy & Security > Files & Folders (Removable Volumes) or Full Disk Access"
          return
        fi; }
      python3 -c "import time,sys;sys.exit(0 if time.time()-$last_poke>120 else 1)" && { last_poke=$(now); answer_prompts; }
    fi
    case "$s" in *"didn't go in"*|*"Putting WizardOS back"*) [ -n "$ROLLBACK_SEEN" ] || { ROLLBACK_SEEN="$s"; snap "$tag-rollback-screen"; };; esac
    case "$s" in *"Setting up"*) [ -f "$EV/$tag-download.png" ] || snap "$tag-download";; esac
    case "$s" in True*) BOOT_OK=yes; return;; *"Get WizardOS"*|*"Couldn"*) BOOT_WHY="the window stopped at: $s"; snap "$tag-boot-failure"; diagnose "$tag-boot-failure"; return;; esac
    # Still on the folder or Mac prompt after a minute: answer it again, as a person would click it again.
    if [ -n "$(prompt_title "$s")" ] && python3 -c "import time,sys;sys.exit(0 if time.time()-$T0>60 else 1)"; then
      qa choose-this-mac; case "$(prompt_title "$s")" in *"Welcome"*) ;; *) qa files-folder;; esac
    fi
    python3 -c "import time,sys;sys.exit(0 if time.time()-$T0<${QA_TIMEOUT:-2400} else 1)" || { BOOT_WHY="no setup page in the window after ${QA_TIMEOUT:-2400}s (last: $s)"; snap "$tag-boot-timeout"; diagnose "$tag-boot-timeout"; return; }
    sleep 1
  done
}
echo "== launch, On this Mac, Use ~/Wizard ($START_MODE)"
if [ "$QA_TOOL" = no ]; then result boot TEST-FAULT "the QA poster (qa.sh) could not be built on this runner, so the test cannot see the window"; finish; fi
launch_window 1
if [ "$BOOT_OK" != yes ]; then
  # The window never answered its QA hook (no state file all run). It used to be compared with an empty string while
  # state prints "None | | |", so it was never seen (try-wizard#404). A poster that can't run is the test's fault; a
  # working poster and an app that never answers is a window that does not respond: a product FAIL, with the screen
  # and the main thread's sample in the evidence. A main thread held in a file-system call on an external data home is
  # macOS waiting for a permission on the runner: BLOCKED, not a WizardOS bug.
  if [ -n "$DISK_WAIT" ]; then result boot BLOCKED "$BOOT_WHY"
  elif [ ! -s /tmp/wizard-mvp-qa-state.json ]; then
    if ! poster_ok; then result boot TEST-FAULT "the QA poster stopped working, so the test could not reach the window: $BOOT_WHY"
    elif [ -z "$(app_pid)" ]; then result boot FAIL "the app quit during first launch (no Wizard process left): $BOOT_WHY"
    else result boot FAIL "the window never answered (QA hook silent while the app ran; screen and main-thread sample in support/): $BOOT_WHY"; fi
  else
    result boot FAIL "$BOOT_WHY"
  fi
  finish
fi
# Setup shows in the window as soon as the app starts (the page the app carries, try-wizard#341) while the disk still
# downloads and boots, so /wizard/health gets the rest of the boot budget, not 2 min (try-wizard#404: from zero it
# never could pass).
HEALTH_LEFT=$(python3 -c "import time;print(max(120,int(${QA_TIMEOUT:-2400}-(time.time()-$T0))))")
fmw_until "$HEALTH_LEFT" 5 sh -c "[ \"\$(curl -s -o /dev/null -m 20 -w '%{http_code}' '$U/wizard/health')\" = 200 ]"
H=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "$U/wizard/health")
DISK=$(python3 -c "import json;d=json.load(open('$AS/os/manifest.json'));print(d.get('version'),d.get('wizardos_release') or d.get('release') or '')" 2>/dev/null)
snap 2-setup-in-window
[ "$H" = 200 ] && result boot PASS "disk $DISK booted ($START_MODE); setup in the window after $(since "$T0")s; /wizard/health 200" \
               || { result boot FAIL "setup showed but /wizard/health still answered $H after $(since "$T0")s (waited ${HEALTH_LEFT}s for it)"; diagnose 2-no-health; }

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

# ---- save the installed Mac (from-zero runs whose disk booted and took its guest update) ----
if [[ "$START_MODE" == "from zero"* ]] && [ -n "$SNAP" ] && grep -q '"step": "guest", "verdict": "PASS"' "$RES"; then
  echo "== save this installed Mac as the start for the next runs ($SNAP)"
  stop_wizard
  if clone_tree "$AS" "$SNAP.saving/home" && rm -rf "$SNAP" && mv "$SNAP.saving" "$SNAP" && touch "$SNAP/ready"; then
    find "$SNAPSHOT_DIR" -mindepth 1 -maxdepth 1 -name 'disk-*' ! -name "disk-$DISK_VERSION" -exec rm -rf {} + 2>/dev/null
    echo "saved; older disks' snapshots removed"
  else
    rm -rf "$SNAP.saving"; echo "::warning::could not save the installed Mac; the next run starts from zero again"
  fi
  # Back up like a person who restarted the Mac: launch again and wait for setup (a slow restart is waited out).
  launch_window 9
  [ "$BOOT_OK" = yes ] || { [ -n "$DISK_WAIT" ] && result name BLOCKED "$BOOT_WHY" || result name FAIL "after saving the installed Mac the window did not come back: $BOOT_WHY"; finish; }
fi

# ---- name ----
# Waits for setup to be ready and the name field shown, types it, and retries while setup restarts (r5, 6 Dec 2026).
name_saved() { [ "$(jget "$B/api/state" | tee "$EV/state-after-name.json" | python3 -c "import json,sys;print(json.load(sys.stdin).get('name') or '')" 2>/dev/null)" = Merlin ]; }
QF=$QA_FAULTS
fmw_post "${NAME_TIMEOUT:-900}" /api/name '{"name":"Merlin"}' "$EV/name.json" name; rc=$?
if [ $rc = 0 ] && fmw_until 120 3 name_saved; then
  result name PASS "name saved after ${FMW_WAITED}s, $FMW_TRIES try(s) (POST /api/name 200, state name=Merlin; field shown: $FMW_FIELD_SEEN)"
elif [ $rc = 1 ]; then
  result name FAIL "setup never became ready in ${FMW_WAITED}s (/api/state did not answer 200 twice in a row)"; snap 4-name-failure
elif [ $rc = 0 ]; then
  result name FAIL "POST /api/name answered 200 but /api/state never showed name=Merlin in 2 min"; snap 4-name-failure
elif [ "$FMW_FIELD_SEEN" = unknown ] && [ "$QA_FAULTS" -gt "$QF" ]; then
  result name TEST-FAULT "POST /api/name answered HTTP $FMW_CODE after $FMW_TRIES tries and the window's QA hook could not say whether the name field is shown"
else
  result name FAIL "POST /api/name answered HTTP $FMW_CODE after $FMW_TRIES tries in ${FMW_WAITED}s (name field shown: $FMW_FIELD_SEEN)"; snap 4-name-failure
fi

# ---- brain ----
# Claude connects the way an owner connects it (try-wizard#425): a Claude subscription sign-in (`claude setup-token` on
# a test Claude account, in the secret WIZARD_QA_ANTHROPIC_KEY; several, one per line, and the one with most usage left
# is used) goes through setup's Claude sign-in hand-over, the path the Mac app takes after the owner signs in; an API key still goes through "Use an API key".
FIRST_CHAT="$HERE/tools/fresh-mac-first-chat.py"
BREQ=$(python3 "$FIRST_CHAT" brain-request 2>"$EV/brain-request.err"); BREQ_RC=$?
if [ $BREQ_RC = 0 ]; then
  t=$(now)
  BPATH=$(printf '%s' "$BREQ" | python3 -c 'import json,sys;print(json.load(sys.stdin)["path"])')
  BHOW=$(printf '%s' "$BREQ" | python3 -c 'import json,sys;print(json.load(sys.stdin)["how"])')
  BODY=$(printf '%s' "$BREQ" | python3 -c 'import json,sys;print(json.dumps(json.load(sys.stdin)["body"]))'); unset BREQ
  echo "== brain: $BHOW"
  FMW_MAX_TIME=200 fmw_post 600 "$BPATH" "$BODY" "$EV/brain.json"; unset BODY
  BL=$(python3 -c "import json;d=json.load(open('$EV/brain.json'));print((d.get('brain') or {}).get('label') or 'ERROR '+str(d.get('error','')))" 2>/dev/null)
  RP=""; VE=""
  for try in 1 2; do   # a person who sees no reply presses Check again once
    FMW_MAX_TIME=300 fmw_post 600 /api/verify '{}' "$EV/verify.json"
    RP=$(python3 -c "import json;d=json.load(open('$EV/verify.json'));print((d.get('reply') or '').replace(chr(10),' ')[:160])" 2>/dev/null)
    VE=$(python3 -c "import json;d=json.load(open('$EV/verify.json'));print(d.get('error') or '')" 2>/dev/null)
    [ -n "$RP" ] && break
  done
  [ -n "$RP" ] && result brain PASS "brain '$BL' ($BHOW) answered the wake-up check in $(since "$t")s: $RP" \
               || { result brain FAIL "brain '$BL' ($BHOW): no wake-up reply after $(since "$t")s ${VE:+($VE)}"; snap 5-brain-failure; }
elif [ $BREQ_RC = 3 ]; then
  result brain BLOCKED "$(head -c 300 "$EV/brain-request.err"): sign in again with \`claude setup-token\` on an account with usage left and add it as a line in the repository secret WIZARD_QA_ANTHROPIC_KEY"
else
  result brain BLOCKED "no brain key on this runner: put a test Claude account's \`claude setup-token\` (or an API key) in the repository secret WIZARD_QA_ANTHROPIC_KEY (or WIZARD_QA_OPENROUTER_KEY), so setup's brain step could not be tried"
fi

# ---- phone ----
phone_verdict() { python3 - "$EV/phone.json" <<'PY'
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
}
t=$(now); PHONE="FAIL not tried"
while :; do   # Connect, and press it again while no pairing shows (the sign-in link can take a while)
  fmw_post 300 /api/phone/start '{}' "$EV/phone.json" || true
  PHONE=$(phone_verdict); [ "${PHONE%% *}" = PASS ] && break
  python3 -c "import time,sys;sys.exit(0 if time.time()-$t<${PHONE_TIMEOUT:-300} else 1)" || break
  sleep 15
done
result phone "${PHONE%% *}" "${PHONE#* } (after $(since "$t")s)"; snap 6-phone

# ---- chat ----
# Start chatting like the owner, then the owner's first message into that chat and the agent's reply to it
# (try-wizard#425). Since chat onboarding (wizard-setup, 10 Dec 2026) Start chatting opens a scripted welcome and starts
# no agent run, so waiting for a reply nobody asked for could never pass; a run that ends "Needs retry"
# (wizard-agent-service#964) is a FAIL that names the run's own error.
# chat_send <session>: the message goes in from inside the guest (fresh-mac-first-chat.py send, as Wizard UX sends it).
chat_send() {
  { printf "cat > /tmp/fmc-first-chat.py <<'FMC_FIRST_CHAT_PY'\n"; cat "$FIRST_CHAT"; printf 'FMC_FIRST_CHAT_PY\n'
    printf 'python3 /tmp/fmc-first-chat.py send %q %q\n' "$1" "${CHAT_TIMEOUT:-300}"; } | bash "$HERE/qa-guest.sh"
}
# first_chat_update: the installed and the offered WizardOS at the first chat, and the update banner the window shows.
# Evidence only, no verdict: the App Manager's own answer (update-status.json) and the banner's text, empty when none
# (update-banner.json). A release cut while first setup was updating can be on offer here.
first_chat_update() {
  guest 'echo update-status | timeout 120 /opt/wizard/bin/wizard-ctl 2>/dev/null' > "$EV/update-status.json" 2>/dev/null
  qa_eval "JSON.stringify({banner:(document.getElementById('dvOsu')||{}).innerText||''})" > "$EV/update-banner.json"
  python3 - "$EV" <<'PY' || echo "first chat: the installed and offered WizardOS could not be read"
import json, sys
st = json.load(open(sys.argv[1] + '/update-status.json'))
try: banner = repr(json.load(open(sys.argv[1] + '/update-banner.json'))['banner'])
except (ValueError, KeyError, TypeError): banner = 'not read'
print(f"first chat: WizardOS {st.get('installed')} installed, {st.get('latest')} offered (channel {st.get('channel')}), "
      f"update available {st.get('update_available')}, prompt {(st.get('prompt') or {}).get('show')}, banner {banner}")
PY
}
SID=""
if grep -q '"step": "brain", "verdict": "PASS"' "$RES"; then
  fmw_post 300 /api/finish '{}' "$EV/finish.json"
  SID=$(python3 -c "import json;print(json.load(open('$EV/finish.json')).get('firstSessionId') or '')" 2>/dev/null)
  if [ -z "$SID" ]; then
    result chat FAIL "Start chatting (POST /api/finish, HTTP $FMW_CODE) opened no first chat: $(head -c 300 "$EV/finish.json" 2>/dev/null)"
  else
    chat_send "$SID" > "$EV/first-chat.log" 2>&1
    CH=$(grep '^{.*"verdict"' "$EV/first-chat.log" | tail -1); printf '%s\n' "$CH" > "$EV/first-chat.json"
    CV=$(printf '%s' "$CH" | python3 -c 'import json,sys;print(json.load(sys.stdin)["verdict"])' 2>/dev/null)
    CD=$(printf '%s' "$CH" | python3 -c 'import json,sys;print(json.load(sys.stdin)["detail"])' 2>/dev/null)
    case "$CV" in
      PASS) result chat PASS "setup finished (first chat $SID); the first message $CD" ;;
      FAIL) result chat FAIL "setup finished (first chat $SID); the first message got no reply: $CD" ;;
      *) result chat TEST-FAULT "could not send the first message from inside the guest (no answer from fresh-mac-first-chat.py; see first-chat.log)" ;;
    esac
  fi
  qa reload; sleep 8; snap 7-wizard-ux
  first_chat_update
elif grep -q '"step": "brain", "verdict": "BLOCKED"' "$RES"; then
  result chat BLOCKED "not tried: no usable brain key on this runner"
else
  result chat FAIL "not tried: setup cannot finish without a working brain"
fi

# ---- store ----
# Count the Store's apps; 'shape' when the answer is 200 but not a shape this test knows (a test-side problem).
store_count() {
  SC=$(curl -s -o "$EV/store-index.json" -w '%{http_code}' -m 60 "$U/wizard-os-home/store-data/wizard/v1/index/search?limit=100&offset=0")
  NAPPS=$(python3 -c "
import json
d=json.load(open('$EV/store-index.json'))
items=d if isinstance(d,list) else next((d[k] for k in ('apps','items','results','data') if isinstance(d,dict) and k in d), None)
print(len(items) if isinstance(items,list) else 'shape')" 2>/dev/null || echo 0)
  [ "$SC" = 200 ] && [ "$NAPPS" != shape ] && [ "${NAPPS:-0}" -gt 0 ]
}
if fmw_until "${STORE_TIMEOUT:-300}" 10 store_count; then
  result store PASS "the window's App Store lists $NAPPS apps from the App Index"
elif [ "$SC" = 200 ] && [ "$NAPPS" = shape ]; then
  result store TEST-FAULT "the App Index answered 200 in a shape this test does not read (see store-index.json)"
else
  result store FAIL "App Index through the window: HTTP $SC, ${NAPPS:-0} apps after ${STORE_TIMEOUT:-300}s"
fi

# ---- install-app ----
# The window's list is {"shell": [...], "wam": [...], ...} (fresh-mac-installed.py); an answer in no shape it reads is
# "shape" (TEST-FAULT below), never "nothing installed" (try-wizard#419: the old reader missed "shell"/"wam").
installed_ids() { curl -s -m 30 "$U/wizard-os-home/store-data/wizard/v1/installed-apps" | tee "$EV/installed-apps.json" \
  | python3 "$HERE/tools/fresh-mac-installed.py" 2>/dev/null; }
shows_installed() { IDS=$(installed_ids); [[ " $IDS " == *" $1 "* ]]; }
not_installed() {   # not_installed <step> <detail>: FAIL, or TEST-FAULT when the window's list was unreadable
  if [ "$IDS" = shape ]; then result "$1" TEST-FAULT "the window's installed-apps answered in a shape this test does not read (see installed-apps.json)"
  else result "$1" FAIL "$2"; fi
}
t=$(now); IE=""
for try in 1 2; do   # Get, and once more if it did not take
  as_wizard "/home/wizard/.local/bin/wam install $STORE_APP; echo install_exit=\$?" >> "$EV/install-app.log" 2>&1
  IE=$(grep -o 'install_exit=[0-9]*' "$EV/install-app.log" | tail -1 | cut -d= -f2)
  [ "$IE" = 0 ] && break; sleep 30
done
if [ "$IE" = 0 ] && fmw_until 180 5 shows_installed "$STORE_APP"; then
  result install-app PASS "$STORE_APP installed in $(since "$t")s and shows as installed in the window"
else
  not_installed install-app "wam install $STORE_APP exit ${IE:-none}; installed in the window: ${IDS:-nothing}"
fi

# ---- messenger ----
fmw_until 300 10 shows_installed messenger && result messenger PASS "Messenger is installed on the fresh Wizard" \
  || not_installed messenger "Messenger is not installed on the fresh Wizard after 5 min (installed: ${IDS:-nothing})"
# ---- panes ----
# Each setup pane opened in the real Mac window, plus one ordinary installed app (try-wizard#468: Robert's fresh Mac drew
# the Importer and Messages panes as unstyled, dead HTML, WebKit refusing each app's own files in its sandboxed frame,
# while this check passed: it never opened a pane). fresh-mac-panes.js opens a pane through the window's QA hook and
# watches for the app's ready signal; the app's own frame report (`qa frames`, App/WizardQAFrames.swift) says what the
# pane itself logged and drew; fresh-mac-panes.py judges both. A pane fails on a CSP refusal of its own files, an
# unstyled body, or scripts that did not run within 20 s (no ready signal and none of its own script files ran inside
# the frame). One picture per pane: 9-pane-<pane>.png.
PANES_JS="$HERE/tools/fresh-mac-panes.js"; PANES_PY="$HERE/tools/fresh-mac-panes.py"
pane_eval() { qa_eval "($(grep -v '^ *//' "$PANES_JS"))('$1', '$2')" 20; }   # <cmd> <pane>: the probe's answer
shell_up() { PUP=$(pane_eval ready -); [[ "$PUP" == *'"host":true'* ]]; }
if ! fmw_until 120 5 shell_up; then
  if [ -z "$PUP" ]; then result panes TEST-FAULT "the window's QA hook did not answer the pane probe"
  else result panes FAIL "Wizard UX's desktop shell never came up in the window, so no pane could open: $PUP"; fi
else
  PANES_OK=yes; PDETAIL=""; mkdir -p "$EV/panes"
  # The window read its app list before Messages and the Store app were installed: read it again first.
  apps_read() { [ "$(pane_eval refresh -)" = done ]; }
  fmw_until 30 2 apps_read || echo "panes: the window's app list was not read again within 30 s"
  for PANE in importer phone messenger "$STORE_APP"; do   # the onboarding's own order, then the Store app
    qa frames-clear
    PO=$(pane_eval open "$PANE")
    if [ "$PO" = not-installed ]; then fmw_until 20 2 apps_read; sleep 2; PO=$(pane_eval open "$PANE"); fi   # once more, read again
    if [ "$PO" = opening ]; then
      for _ in $(seq 1 12); do   # up to about 24 s: 20 s for its ready signal, then the frame's load+3s report
        sleep 2; pane_eval status "$PANE" > "$EV/panes/$PANE-status.json"
        python3 -c "import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if d.get('readyMs') is not None and d.get('ms',0)>4000 else 1)" "$EV/panes/$PANE-status.json" 2>/dev/null && break
      done
      sleep 3; pane_eval status "$PANE" > "$EV/panes/$PANE-status.json"
      # The app writes its report to /tmp like every other QA file: writing into the runner's folder on Thales blocked
      # the app's main thread in open() (Thales run 51375299960: app-hang in WizardQAFrames.write, every later probe
      # unanswered). The check moves it into the evidence folder itself.
      PFR="/tmp/fmc-pane-$PANE-frames.json"; rm -f "$PFR" "$EV/panes/$PANE-frames.json"; qa "frames $PFR"
      for _ in $(seq 1 10); do [ -s "$PFR" ] && break; sleep 0.5; done   # a build without the hook writes none
      [ -s "$PFR" ] && mv -f "$PFR" "$EV/panes/$PANE-frames.json"
      PV=$(python3 "$PANES_PY" judge "$PANE" "$EV/panes/$PANE-status.json" "$EV/panes/$PANE-frames.json")
    elif [ -z "$PO" ]; then PV="TEST-FAULT $PANE: the window's QA hook did not answer the pane probe"
    else PV="FAIL $PANE: the pane could not be opened ($PO)"; fi
    snap "9-pane-$PANE"
    echo "pane $PV"
    case "$PV" in PASS*) ;; TEST-FAULT*) [ "$PANES_OK" = yes ] && PANES_OK=fault;; *) PANES_OK=no;; esac
    case "$PV" in PASS*) PDETAIL="$PDETAIL${PDETAIL:+ | }$PV";; *) PDETAIL="$PV${PDETAIL:+ | }$PDETAIL";; esac   # failures first
    pane_eval close "$PANE" >/dev/null
  done
  case "$PANES_OK" in yes) result panes PASS "$PDETAIL";; fault) result panes TEST-FAULT "$PDETAIL";; *) result panes FAIL "$PDETAIL";; esac
fi
snap 8-end
# Robert's onboarding screens 01 and 02 (27 Dec 2026) as the window draws them, at his 1120x780. Evidence only, no
# verdict; an older app without the install-ready-preview hook just snaps the welcome twice.
qa "window-size 1120x780"; sleep 1
qa chooser-preview; sleep 2; snap 10-onboarding-welcome
qa install-ready-preview; sleep 6; snap 11-onboarding-install-ready
qa reload; sleep 2
finish
