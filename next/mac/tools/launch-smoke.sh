#!/bin/bash
# Fresh-Mac launch smoke test (try-wizard#241): does WizardOS open from its DMG on a clean Mac and stay responsive?
#
#   next/mac/tools/launch-smoke.sh <Wizard-x.y.z.dmg | https://...dmg> [evidence-dir]
#   next/mac/tools/launch-smoke.sh --self-test [evidence-dir]
#
# Like a person installing the public download: mount the DMG, copy WizardOS.app to /Applications, mark it downloaded
# by a browser (com.apple.quarantine), approve it, launch it with `open` with no Wizard data and no app preferences,
# and within LAUNCH_WAIT seconds (default 60) require, then hold for HOLD seconds (default 20):
#   - the app's process is alive (and stays alive),
#   - it has a normal on-screen window (CGWindowList, layer 0, at least 200x150),
#   - its main thread answers: an Accessibility request and an Apple event sent by pid come back within 5 s (each is
#     used when this Mac lets the script send it; CI grants Accessibility), and the window server does not flag it
#     "not responding" (the flag behind Force Quit's "(Not Responding)"). Hung = two failed checks in a row.
# It runs these passes, from a fresh state each time:
#   approved       quarantine flags as after Privacy & Security > Open Anyway (user-approved bit 0x40; also
#                  `spctl --add` where macOS still accepts it), Gatekeeper left as the machine has it
#   unquarantined  quarantine attribute removed (`xattr -dr com.apple.quarantine`), the usual workaround
#   dmg            what the DMG tells owners to do (Miguel, 18 Dec 2026: drag to Applications). A browser-style
#                  quarantined copy of the DMG is mounted and Finder itself copies WizardOS.app onto /Applications
#                  (AppleScript `duplicate`, like a drag); an older WizardOS waits in ~/Applications, as a Mac installed
#                  before 0.8.87 has it. The copy is opened and must run from /Applications (not translocated, not
#                  ~/Applications), and the older ~/Applications copy must be gone (moved to the Trash at first
#                  launch). A DMG with "Install WizardOS.pkg" (0.8.40-0.8.86): the package is installed for this user
#                  and must put WizardOS into ~/Applications and open it. Skipped for a DMG from before #250, and on a
#                  Mac whose ~/Applications already has WizardOS unless CI=true.
# Stuck in dyld (try-wizard#250): a process that is still held before its first instruction DYLD_WAIT seconds after
# open (default 20; `vmmap` says "launched-suspended", or every main-thread sample is `_dyld_start`) fails at once,
# named as such: that is macOS refusing to start the app (Gatekeeper), not the app hanging.
#
# The VM does not have to boot (GitHub's macOS runners have no nested virtualisation): a first-run screen, an error
# overlay or a Host that can't start a VM all pass, as long as the window is up and the app's main thread answers.
#
# --self-test runs the same checks on a control app that opens a window and then blocks its main thread
# (launch-smoke-hang.swift) and passes only if they call it hung, then on a copy of it marked as an unapproved
# download (macOS holds that one at `_dyld_start` behind Gatekeeper's dialog) and passes only if they call it stuck in
# dyld; so a detector broken by a macOS update can't pass a hanging release. CI runs it before the real test.
#
# On failure it saves `sample <pid> 10` (app and Wizard Host), `log show --last 5m` for Wizard processes, a screenshot
# and the probe timeline in the evidence dir, and exits 1. Exit 2 = the test itself could not run (bad DMG, no swiftc).
#
# Safety: it replaces /Applications/WizardOS.app and needs a Mac without Wizard data. On a Mac that has
# ~/Library/Application Support/Wizard MVP or org.humanitylabs.wizard.mvp preferences it stops, unless
# LAUNCH_SMOKE_MOVE_ASIDE=1, which moves both aside for the test and puts them back afterwards (quit WizardOS first).
# Meant for CI runners and spare test Macs; see next/mac/DOWNLOADS.md "Launch test".
set -uo pipefail

DMG_IN=${1:?usage: launch-smoke.sh <dmg path or URL> | --self-test [evidence dir]}
EVIDENCE=${2:-$PWD/launch-smoke-evidence}
LAUNCH_WAIT=${LAUNCH_WAIT:-60}
DYLD_WAIT=${DYLD_WAIT:-20}
HOLD=${HOLD:-20}
PASSES=${PASSES:-approved unquarantined dmg}
BUNDLE_ID=org.humanitylabs.wizard.mvp
HOST_ID=org.humanitylabs.wizard.mvp.host
DEST=/Applications/WizardOS.app
DATA="$HOME/Library/Application Support/Wizard MVP"
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/launch-smoke.XXXXXX")
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}
mkdir -p "$EVIDENCE"
EVIDENCE=$(cd "$EVIDENCE" && pwd)
TIMELINE="$EVIDENCE/timeline.jsonl"
: > "$TIMELINE"

say() { printf '[launch-smoke %s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$EVIDENCE/launch-smoke.log" >&2; }
die() { say "ERROR: $*"; exit 2; }
SUDO=""; sudo -n true 2>/dev/null && SUDO="sudo -n"

[[ "$(uname -s)" == Darwin ]] || die "macOS only"
command -v xcrun >/dev/null || die "needs the Xcode command line tools (xcrun swiftc)"
say "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)) $(uname -m); Gatekeeper: $(spctl --status 2>&1)"

# ---- the probe ------------------------------------------------------------------------------------------------------
PROBE="$WORK/launch-probe"
xcrun swiftc -O -o "$PROBE" "$HERE/launch-probe.swift" 2> "$EVIDENCE/probe-build.log" \
  || { cat "$EVIDENCE/probe-build.log" >&2; die "couldn't compile launch-probe.swift"; }

SELF_TEST=0; [[ "$DMG_IN" == --self-test ]] && SELF_TEST=1
MNT="$WORK/mnt"; mkdir -p "$MNT"
ASIDE=""
PREFS_ASIDE=""

quit_all() { # every WizardOS and Wizard Host process, and the self-test's control app
  local pids
  pids=$(pgrep -f '/WizardOS.app/Contents/MacOS/|/Wizard.app/Contents/MacOS/|Wizard Host|LaunchSmokeHang.app/' 2>/dev/null || true)
  [[ -n "$pids" ]] && kill -9 $pids 2>/dev/null
  sleep 1
}
restore() {
  quit_all
  hdiutil detach "$MNT" -force > /dev/null 2>&1 || true
  if [[ -n "$ASIDE" ]]; then
    rm -rf "$DATA"; mv "$ASIDE" "$DATA" && say "put your Wizard data back"
  fi
  if [[ -n "$PREFS_ASIDE" ]]; then
    defaults import "$BUNDLE_ID" "$PREFS_ASIDE" && say "put your WizardOS preferences back"
  fi
  rm -rf "$WORK"
}
trap restore EXIT

if (( SELF_TEST == 0 )); then
# ---- the DMG ----------------------------------------------------------------------------------------------------------
if [[ "$DMG_IN" =~ ^https?:// ]]; then
  DMG="$WORK/$(basename "${DMG_IN%%\?*}")"
  say "downloading $DMG_IN"
  curl -fsSL --retry 3 -o "$DMG" "$DMG_IN" || die "download failed: $DMG_IN"
else
  DMG=$DMG_IN
fi
[[ -f "$DMG" ]] || die "no DMG at $DMG"
say "DMG $(basename "$DMG") sha256 $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$DMG" > /dev/null || die "couldn't mount the DMG"
# WizardOS.app (drag to Applications, 0.8.87 on); 0.8.40-0.8.86 kept it as .WizardOS.app beside Install WizardOS.pkg.
SRC=$(find "$MNT" -maxdepth 1 -name '*.app' -print -quit)
PKG="$MNT/Install WizardOS.pkg"
[[ -d "$SRC" ]] || die "no .app in the DMG"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SRC/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SRC/Contents/Info.plist")
say "app $(basename "$SRC") $VERSION (build $BUILD)"

# ---- a fresh Mac ------------------------------------------------------------------------------------------------------
if [[ -e "$DATA" ]] || defaults read "$BUNDLE_ID" > /dev/null 2>&1; then
  [[ "${LAUNCH_SMOKE_MOVE_ASIDE:-}" == 1 ]] || die "this Mac has Wizard data or preferences; set LAUNCH_SMOKE_MOVE_ASIDE=1 to move them aside for the test"
  pgrep -qf '/WizardOS.app/Contents/MacOS/' && die "quit WizardOS first"
  if [[ -e "$DATA" ]]; then ASIDE="$DATA.launch-smoke-$$"; mv "$DATA" "$ASIDE" || die "couldn't move $DATA aside"; fi
  if defaults read "$BUNDLE_ID" > /dev/null 2>&1; then
    PREFS_ASIDE="$WORK/prefs.plist"; defaults export "$BUNDLE_ID" "$PREFS_ASIDE"
  fi
fi
fi  # SELF_TEST == 0

fresh() { # no app, no data, no preferences, nothing running
  quit_all
  rm -rf "$DATA" "$HOME/Library/Caches/$BUNDLE_ID" "$HOME/Library/WebKit/$BUNDLE_ID" "$HOME/Library/HTTPStorages/$BUNDLE_ID"
  defaults delete "$BUNDLE_ID" > /dev/null 2>&1 || true
  defaults delete "$HOST_ID" > /dev/null 2>&1 || true
  if [[ -e "$DEST" ]]; then rm -rf "$DEST" 2>/dev/null || $SUDO rm -rf "$DEST" || die "couldn't remove $DEST"; fi
  # On CI every pass starts without a ~/Applications copy (a translocated pass installs itself there).
  [[ "${CI:-}" != true ]] || rm -rf "$HOME/Applications/WizardOS.app"
}

install_app() { # $1 pass: copy like a drag from the DMG, then mark it a browser download
  local pass=$1 now uuid flags
  ditto "$SRC" "$DEST" 2>/dev/null || $SUDO ditto "$SRC" "$DEST" || die "couldn't copy to $DEST"
  [[ -w "$DEST" ]] || $SUDO chown -R "$(id -u):$(id -g)" "$DEST"
  now=$(printf '%x' "$(date +%s)"); uuid=$(uuidgen)
  # 0083 = quarantined download from a browser (Safari writes this); Gatekeeper checks it on first launch.
  xattr -drs com.apple.quarantine "$DEST" 2>/dev/null
  xattr -w com.apple.quarantine "0083;$now;Safari;$uuid" "$DEST"
  case $pass in
    approved)
      # What Open Anyway leaves behind: the user-approved bit (0x40) in the quarantine flags. macOS 15 also records
      # the approval in syspolicyd's own database, which only the Privacy & Security button writes; `spctl --add` was
      # the scriptable way and newer macOS may refuse it (logged either way).
      flags=$(printf '%04x' $(( 0x0083 | 0x40 )))
      xattr -w com.apple.quarantine "$flags;$now;Safari;$uuid" "$DEST"
      $SUDO spctl --add --label WizardOS-launch-smoke "$DEST" > "$EVIDENCE/$pass-spctl-add.log" 2>&1 \
        && say "spctl --add accepted" || say "spctl --add not accepted: $(tr '\n' ' ' < "$EVIDENCE/$pass-spctl-add.log")"
      ;;
    unquarantined) xattr -dr com.apple.quarantine "$DEST" ;;
    *) die "unknown pass $pass" ;;
  esac
  say "$pass: quarantine=$(xattr -p com.apple.quarantine "$DEST" 2>/dev/null || echo none)"
  spctl --assess --type execute -vv "$DEST" > "$EVIDENCE/$pass-spctl-assess.log" 2>&1
  say "$pass: Gatekeeper assessment: $(tr '\n' ' ' < "$EVIDENCE/$pass-spctl-assess.log")"
}

app_pid() { "$PROBE" status "$BUNDLE_ID" | /usr/bin/python3 -c 'import json,sys; a=json.load(sys.stdin)["apps"]; print(a[0]["pid"] if a else "")'; }

collect() { # $1 pass $2 reason: what the builder needs to see why it hung
  local pass=$1 pid host
  pid=$(app_pid)
  say "$pass FAILED: $2"
  echo "$2" > "$EVIDENCE/$pass-FAILED.txt"
  screencapture -x "$EVIDENCE/$pass-screen.png" 2>/dev/null || true
  "$PROBE" onscreen > "$EVIDENCE/$pass-onscreen.json" 2>&1 || true
  if [[ -n "$pid" ]]; then
    say "sampling pid $pid for 10 s"
    sample "$pid" 10 -file "$EVIDENCE/$pass-sample-WizardOS.txt" > /dev/null 2>&1 \
      || $SUDO sample "$pid" 10 -file "$EVIDENCE/$pass-sample-WizardOS.txt" > /dev/null 2>&1 || true
  fi
  for host in $(pgrep -f 'Wizard Host.app/Contents/MacOS/' 2>/dev/null); do
    sample "$host" 5 -file "$EVIDENCE/$pass-sample-WizardHost-$host.txt" > /dev/null 2>&1 || true
  done
  ps -axo pid,ppid,stat,etime,%cpu,rss,command | grep -iE 'wizard|syspolicy|CoreServicesUIAgent|XprotectService' \
    | grep -v grep > "$EVIDENCE/$pass-ps.txt" || true
  $SUDO log show --last 5m --style compact --predicate "process CONTAINS \"$LOG_PROCESS\"" > "$EVIDENCE/$pass-log-wizard.txt" 2>&1 \
    || log show --last 5m --style compact --predicate "process CONTAINS \"$LOG_PROCESS\"" > "$EVIDENCE/$pass-log-wizard.txt" 2>&1 || true
  $SUDO log show --last 5m --style compact \
    --predicate 'process == "syspolicyd" OR process == "CoreServicesUIAgent" OR subsystem == "com.apple.launchservices"' \
    > "$EVIDENCE/$pass-log-gatekeeper.txt" 2>&1 || true
  if [[ -f "$EVIDENCE/$pass-sample-WizardOS.txt" ]]; then
    # The main thread's first frames, for the run summary.
    awk '/^Call graph:/{on=1;next} on&&/Thread_/{n++} on&&n==1{print} n>1{exit}' "$EVIDENCE/$pass-sample-WizardOS.txt" \
      | head -40 > "$EVIDENCE/$pass-main-thread.txt"
  fi
}

USER_APP="$HOME/Applications/WizardOS.app"
drag_install() { # the dmg pass: an older copy in ~/Applications, then Finder drags WizardOS.app from a downloaded DMG
  local dl="$WORK/download/$(basename "$DMG")" dmnt="$WORK/dl-mnt" now uuid
  # The older install a Mac from before 0.8.87 has: the same app with a lower build in ~/Applications. Never run, so
  # its broken signature (Info.plist edited) doesn't matter; the new copy only reads its bundle id and build.
  mkdir -p "$(dirname "$USER_APP")"; ditto "$SRC" "$USER_APP"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $((BUILD - 1))" "$USER_APP/Contents/Info.plist"
  # The DMG as a browser leaves it (quarantined), so what Finder copies out of it carries the quarantine too.
  mkdir -p "$(dirname "$dl")" "$dmnt"; cp "$DMG" "$dl"
  now=$(printf '%x' "$(date +%s)"); uuid=$(uuidgen)
  xattr -w com.apple.quarantine "0083;$now;Safari;$uuid" "$dl"
  hdiutil attach -readonly -noautoopen -mountpoint "$dmnt" "$dl" > /dev/null || die "couldn't mount the downloaded DMG"
  if ! perl -e 'alarm shift; exec @ARGV' 90 osascript - "$dmnt/WizardOS.app" /Applications > "$EVIDENCE/dmg-finder.log" 2>&1 <<'OSA'
on run argv
  tell application "Finder" to duplicate (POSIX file (item 1 of argv) as alias) to (POSIX file (item 2 of argv) as alias) with replacing
end run
OSA
  then
    hdiutil detach "$dmnt" -force > /dev/null 2>&1
    echo "Finder could not be scripted to drag WizardOS to Applications ($(tr '\n' ' ' < "$EVIDENCE/dmg-finder.log")); inconclusive" > "$EVIDENCE/dmg-FAILED.txt"
    return 3
  fi
  hdiutil detach "$dmnt" -force > /dev/null 2>&1
  [[ -d "$DEST" ]] || die "Finder reported a copy but $DEST is missing"
  say "dmg: Finder copied WizardOS.app to /Applications (quarantine: $(xattr -p com.apple.quarantine "$DEST" 2>/dev/null || echo none))"
  spctl --assess --type execute -vv "$DEST" > "$EVIDENCE/dmg-spctl-assess.log" 2>&1
  # The first open of anything downloaded asks once, "WizardOS is an app downloaded from the Internet. Are you sure
  # you want to open it?", and macOS holds the app at _dyld_start until a person clicks Open (release 0.8.87's first
  # run: both legs held there; nobody clicks on a runner). Record that click the way macOS does (the user-approved
  # bit, 0x40, in the copy's quarantine flags); everything after it, the launch from /Applications and the older
  # copy's retirement, is what this pass checks. A pull request's build (not notarized) gets the same approval,
  # as Open Anyway would.
  local q; q=$(xattr -p com.apple.quarantine "$DEST" 2>/dev/null || true)
  [[ -z "$q" ]] || xattr -w com.apple.quarantine "$(printf '%04x' $(( 0x${q%%;*} | 0x40 )));${q#*;}" "$DEST"
  say "dmg: first-open confirmation recorded like a person clicking Open (quarantine now: $(xattr -p com.apple.quarantine "$DEST" 2>/dev/null || echo none))"
  say "dmg: Gatekeeper assessment: $(tr '\n' ' ' < "$EVIDENCE/dmg-spctl-assess.log")"
}
run_pass() { # $1 pass; 0 pass, 1 fail, 3 inconclusive, 4 skipped
  say "---- pass: $1 ----"
  fresh
  if [[ "$1" == dmg ]]; then
    if [[ -e "$MNT/Applications" && ! -L "$MNT/Applications" ]]; then
      echo "skipped: this DMG's Applications is not a shortcut" > "$EVIDENCE/dmg-FAILED.txt"
      return 4
    fi
    if [[ -e "$USER_APP" && "${CI:-}" != true ]]; then
      echo "skipped: this Mac already has $USER_APP (the pass would replace it; runs on CI)" > "$EVIDENCE/dmg-FAILED.txt"
      return 4
    fi
    rm -rf "$USER_APP"
    local rc how
    if [[ -L "$MNT/Applications" ]]; then
      drag_install || return $?
      how="dragged to Applications by Finder"
      watch_launch dmg; rc=$?
      (( rc == 0 )) || return $rc
      if [[ "$RUNNING_PATH" != "$DEST" ]]; then
        collect dmg "$how, $APP_LABEL runs from ${RUNNING_PATH:-?}, not $DEST"
        return 1
      fi
      local t
      for t in $(seq 1 15); do [[ -e "$USER_APP" ]] || break; sleep 1; done
      if [[ -e "$USER_APP" ]]; then
        collect dmg "$how, but the older $USER_APP is still there (the first launch from /Applications must retire it)"
        return 1
      fi
      say "dmg: $how: $APP_LABEL runs from $DEST; the older $USER_APP went to the Trash (quarantine: $(xattr -p com.apple.quarantine "$DEST" 2>/dev/null || echo none))"
      return 0
    fi
    if [[ -f "$PKG" ]]; then
      # 0.8.40-0.8.86: the DMG's "Install WizardOS" package installs into ~/Applications and opens the app.
      how="installed by Install WizardOS.pkg"
      LAUNCH_PKG=$PKG watch_launch dmg; rc=$?
    else
      how="double-clicked in the DMG"
      OPEN_PATH=$SRC watch_launch dmg; rc=$?
    fi
    (( rc == 0 )) || return $rc
    if [[ "$RUNNING_PATH" != "$USER_APP" ]]; then
      collect dmg "$how, $APP_LABEL runs from ${RUNNING_PATH:-?}, not $USER_APP"
      return 1
    fi
    if [[ -e /Applications/WizardOS.app ]]; then
      collect dmg "$how, but /Applications/WizardOS.app exists too (the install must never put WizardOS there)"
      return 1
    fi
    say "dmg: $how: $APP_LABEL runs from $USER_APP (quarantine: $(xattr -p com.apple.quarantine "$USER_APP" 2>/dev/null || echo none))"
    return 0
  fi
  install_app "$1"
  watch_launch "$1"
}

held_in_dyld() { # $1 pid: 0 when macOS still holds the process before its first instruction (main thread at _dyld_start)
  local pid=$1 out
  out=$(vmmap -summary "$pid" 2>&1 || $SUDO vmmap -summary "$pid" 2>&1 || true)
  grep -q 'launched-suspended' <<< "$out" && return 0
  out=$(sample "$pid" 1 2>/dev/null || $SUDO sample "$pid" 1 2>/dev/null || true)
  grep -q '_dyld_start' <<< "$out" && ! grep -qE ' main  *\(in |NSApplicationMain|[[:space:]]start  *\(in dyld\)' <<< "$out"  # not _dyld_start itself
}

watch_launch() { # $1 label: open $DEST, watch $BUNDLE_ID; 0 pass, 1 fail, 3 inconclusive
  local pass=$1 t0 now pid="" lastpid="" window=0 answered=0 hung=0 flagged=0 state ping ax axstate status held_from=0
  local target=${OPEN_PATH:-$DEST}
  RUNNING_PATH=""
  t0=$(date +%s)
  # In the background: `open` itself waits while Gatekeeper shows a dialog.
  if [[ -n "${LAUNCH_PKG:-}" ]]; then
    # try-wizard#250: nothing but the package opens the app (its postinstall does, from ~/Applications).
    ( /usr/sbin/installer -pkg "$LAUNCH_PKG" -target CurrentUserHomeDirectory > "$EVIDENCE/$pass-installer.log" 2>&1 \
        || say "installer returned $?: $(tail -5 "$EVIDENCE/$pass-installer.log")" ) &
  else
    ( /usr/bin/open "$target" 2> "$EVIDENCE/$pass-open.log" || say "open returned $?: $(cat "$EVIDENCE/$pass-open.log")" ) &
  fi
  while :; do
    now=$(( $(date +%s) - t0 ))
    status=$("$PROBE" status "$BUNDLE_ID")
    pid=$(/usr/bin/python3 -c 'import json,sys; a=json.loads(sys.argv[1])["apps"]; print(a[0]["pid"] if a else "")' "$status")
    window=$(/usr/bin/python3 -c 'import json,sys; w=json.loads(sys.argv[1])["windows"]; print(sum(1 for x in w if x["layer"]==0 and x["width"]>=200 and x["height"]>=150 and x["alpha"]>0))' "$status")
    flagged=$(/usr/bin/python3 -c 'import json,sys; u=json.loads(sys.argv[1])["unresponsive"]; print(1 if any(v is True for v in u.values()) else 0)' "$status")
    ping='{"result":"none"}'; ax='{"result":"none"}'
    if [[ -n "$pid" ]]; then
      [[ -n "$lastpid" && "$pid" != "$lastpid" ]] && say "$pass: app pid changed $lastpid -> $pid (relaunched)"
      lastpid=$pid
      "$PROBE" activate "$BUNDLE_ID" > /dev/null 2>&1   # gives the window server events the app has to answer
      ax=$("$PROBE" ax "$pid" 5)
      ping=$("$PROBE" ping "$pid" 5)
    fi
    state=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["result"])' "$ping")
    axstate=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["result"])' "$ax")
    printf '{"pass":"%s","t":%d,"pid":"%s","windows":%s,"flagged":%s,"window_server":%s,"ax":%s,"ping":%s}\n' \
      "$pass" "$now" "$pid" "$window" "$flagged" \
      "$(/usr/bin/python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["unresponsive"]))' "$status")" \
      "$ax" "$ping" >> "$TIMELINE"
    if [[ "$state" == timeout || "$axstate" == timeout || "$flagged" == 1 ]]; then hung=$((hung + 1)); else hung=0; fi
    [[ "$state" == answered || "$axstate" == answered ]] && answered=1
    [[ "$axstate" == answered ]] && state="answered (accessibility)"

    # try-wizard#250: held before its first instruction = macOS (Gatekeeper / system policy) never started it.
    if [[ -n "$pid" && "$window" -lt 1 ]] && (( now >= DYLD_WAIT || hung >= 2 )) && held_in_dyld "$pid"; then
      collect "$pass" "$APP_LABEL (pid $pid) is stuck in dyld ${now}s after open: macOS still holds it before its first instruction (launched-suspended, main thread at _dyld_start), no window"
      return 1
    fi
    if [[ -n "$pid" && $hung -ge 2 ]]; then
      collect "$pass" "$APP_LABEL (pid $pid) is not responding ${now}s after launch (main thread didn't answer, or the window server flags it unresponsive, twice in a row: ax=$axstate apple-event=$state flagged=$flagged)"
      return 1
    fi
    if [[ -n "$pid" && "$window" -ge 1 && $hung -eq 0 ]]; then
      (( held_from == 0 )) && { held_from=$now; say "$pass: up at ${now}s (pid $pid, window on screen, main thread: $state); holding ${HOLD}s"
        # Runs from a random /private/var/folders/.../AppTranslocation/ path when macOS translocated the quarantined copy.
        RUNNING_PATH=$(/usr/bin/python3 -c 'import json,sys; a=json.loads(sys.argv[1])["apps"]; print(a[-1]["path"] if a else "")' "$status")
        say "$pass: running from ${RUNNING_PATH:-?}"
        screencapture -x "$EVIDENCE/$pass-up.png" 2>/dev/null || true; }
      if (( now - held_from >= HOLD )); then
        if (( answered == 0 )); then
          say "$pass: WARNING: neither Accessibility nor Apple events could reach the app (ax=$axstate apple-event=$state); responsiveness judged by the window-server flag only"
        fi
        say "$pass: PASS (alive, window on screen, responsive for ${HOLD}s)"
        echo "| $pass | pass | up at $((held_from))s, held ${HOLD}s, main thread $state |" >> "$EVIDENCE/summary.md"
        return 0
      fi
    elif (( held_from > 0 )) && [[ -z "$pid" ]]; then
      collect "$pass" "$APP_LABEL was up and then quit or crashed ${now}s after launch"
      return 1
    fi
    if (( now >= LAUNCH_WAIT + HOLD )) || { (( held_from == 0 )) && (( now >= LAUNCH_WAIT )); }; then
      if [[ -z "$pid" && -z "$lastpid" ]] && grep -q 'rejected' "$EVIDENCE/$pass-spctl-assess.log"; then
        # Gatekeeper still refuses the copy: CI cannot press Open Anyway, so this pass proves nothing either way.
        collect "$pass" "Gatekeeper blocked the launch (CI cannot press Open Anyway); inconclusive, not counted"
        return 3
      elif [[ -z "$pid" ]]; then
        collect "$pass" "$APP_LABEL is not running ${now}s after open (crashed or quit; see the screenshot and gatekeeper log)"
      elif [[ "$window" -lt 1 ]]; then
        collect "$pass" "$APP_LABEL (pid $pid) is running but has no window on screen ${now}s after launch (main thread: $state)"
      else
        collect "$pass" "$APP_LABEL (pid $pid) did not stay up and responsive (main thread: $state)"
      fi
      return 1
    fi
    sleep 2
  done
}

APP_LABEL=WizardOS
LOG_PROCESS=Wizard

if (( SELF_TEST == 1 )); then
  # The control: a window, then a main thread blocked for good. The checks must call it hung.
  say "---- self-test: a control app that hangs 3 s after opening its window ----"
  ctl="$WORK/LaunchSmokeHang.app"; mkdir -p "$ctl/Contents/MacOS"
  xcrun swiftc -O -o "$ctl/Contents/MacOS/LaunchSmokeHang" "$HERE/launch-smoke-hang.swift" 2>> "$EVIDENCE/probe-build.log" \
    || die "couldn't compile launch-smoke-hang.swift"
  /usr/bin/plutil -create xml1 "$ctl/Contents/Info.plist"
  for kv in CFBundleIdentifier=org.humanitylabs.launch-smoke.hang CFBundleExecutable=LaunchSmokeHang \
            CFBundleName=LaunchSmokeHang CFBundlePackageType=APPL CFBundleShortVersionString=1.0 CFBundleVersion=1; do
    /usr/bin/plutil -insert "${kv%%=*}" -string "${kv#*=}" "$ctl/Contents/Info.plist"
  done
  codesign -s - --force "$ctl" > /dev/null 2>&1
  DEST=$ctl BUNDLE_ID=org.humanitylabs.launch-smoke.hang APP_LABEL="the control app" LOG_PROCESS=LaunchSmokeHang
  LAUNCH_WAIT=40 HOLD=30
  watch_launch self-test; rc=$?
  quit_all
  if ! { (( rc == 1 )) && grep -q 'not responding' "$EVIDENCE/self-test-FAILED.txt" 2>/dev/null; }; then
    say "self-test FAILED: the checks did not call a hung app hung (result $rc); the launch test can't be trusted"
    echo "Launch test self-test **FAILED**: a hung control app was not caught; fix next/mac/tools/launch-smoke.sh" >> "$SUMMARY"
    exit 1
  fi
  mv "$EVIDENCE/self-test-FAILED.txt" "$EVIDENCE/self-test-detected.txt"
  say "self-test PASS: the checks caught the hung control app ($(cat "$EVIDENCE/self-test-detected.txt"))"
  echo "Launch test self-test: a hung control app is caught ($(sed 's/.*(main/(main/' "$EVIDENCE/self-test-detected.txt"))" >> "$SUMMARY"

  # try-wizard#250: the same control app marked as an unapproved browser download. macOS holds it before its first
  # instruction (launched-suspended at _dyld_start) behind Gatekeeper's dialog: the checks must call it stuck in dyld.
  say "---- self-test: the control app held at _dyld_start (unapproved download) ----"
  dyl="$WORK/LaunchSmokeDyld/LaunchSmokeHang.app"; mkdir -p "$(dirname "$dyl")"; ditto "$ctl" "$dyl"
  xattr -w com.apple.quarantine "0083;$(printf '%x' "$(date +%s)");Safari;$(uuidgen)" "$dyl"
  DEST=$dyl LAUNCH_WAIT=45
  watch_launch self-test-dyld; rc=$?
  quit_all
  if (( rc == 1 )) && grep -q 'stuck in dyld' "$EVIDENCE/self-test-dyld-FAILED.txt" 2>/dev/null; then
    mv "$EVIDENCE/self-test-dyld-FAILED.txt" "$EVIDENCE/self-test-dyld-detected.txt"
    say "self-test PASS: the checks caught the control app held in dyld ($(cat "$EVIDENCE/self-test-dyld-detected.txt"))"
    echo "Launch test self-test: an app held at _dyld_start is caught" >> "$SUMMARY"
    exit 0
  fi
  say "self-test FAILED: the checks did not call an app held at _dyld_start stuck in dyld (result $rc); the launch test can't be trusted"
  echo "Launch test self-test **FAILED**: an app held at _dyld_start was not caught; fix next/mac/tools/launch-smoke.sh" >> "$SUMMARY"
  exit 1
fi

printf '| pass | result | detail |\n|---|---|---|\n' > "$EVIDENCE/summary.md"
failed=0; passed=0
for pass in $PASSES; do
  run_pass "$pass"; rc=$?
  case $rc in
    0) passed=$((passed + 1)) ;;
    3) echo "| $pass | inconclusive | $(cat "$EVIDENCE/$pass-FAILED.txt") |" >> "$EVIDENCE/summary.md"
       rm -f "$EVIDENCE/$pass-FAILED.txt" ;;
    4) say "$pass: $(cat "$EVIDENCE/$pass-FAILED.txt")"
       echo "| $pass | skipped | $(cat "$EVIDENCE/$pass-FAILED.txt") |" >> "$EVIDENCE/summary.md"
       rm -f "$EVIDENCE/$pass-FAILED.txt" ;;
    *) failed=1; echo "| $pass | **FAIL** | $(cat "$EVIDENCE/$pass-FAILED.txt") |" >> "$EVIDENCE/summary.md" ;;
  esac
  quit_all
done
(( passed > 0 || failed > 0 )) || { failed=1; echo "| all | **FAIL** | no pass could launch the app |" >> "$EVIDENCE/summary.md"; }
fresh

{
  echo "### Launch test: WizardOS $VERSION (build $BUILD) on macOS $(sw_vers -productVersion) $(uname -m)"
  cat "$EVIDENCE/summary.md"
  for f in "$EVIDENCE"/*-main-thread.txt; do
    [[ -s "$f" ]] || continue
    echo; echo "Main thread while hung ($(basename "$f" -main-thread.txt)):"; echo '```'; head -25 "$f"; echo '```'
  done
} | tee -a "$SUMMARY" >&2
exit $failed
