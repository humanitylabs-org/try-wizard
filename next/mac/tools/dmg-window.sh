#!/bin/bash
# Makes the WizardOS DMG with a designed Finder window: a branded background (next/mac/assets/dmg, made by
# assets/render-dmg-background.cjs) with an arrow to Install WizardOS, a sized window without toolbar or sidebar, and
# the icons placed. Usage: dmg-window.sh STAGE_DIR OUT.dmg
#
# How: a read-write image of STAGE_DIR (plus .background/) is mounted, Finder arranges its window over AppleScript
# and writes the volume's .DS_Store, then the image is compressed to UDZO. Finder can't always be scripted (no GUI
# session, Automation not allowed, AppleEvent timeouts on busy CI Macs): the layout is retried, and if it still fails
# the DMG is made anyway, plain like before, with a warning. A release never fails on the window's looks.
# DMG_WINDOW=0 skips Finder (plain DMG). The notarize job in .github/workflows/release.yml runs no project code; it
# keeps this layout because it copies the whole volume (.DS_Store and .background included) into its rebuild.
set -euo pipefail

stage=${1:?usage: dmg-window.sh STAGE_DIR OUT.dmg}; out=${2:?usage: dmg-window.sh STAGE_DIR OUT.dmg}
[[ -d $stage && $out == *.dmg ]] || { echo "dmg-window: STAGE_DIR must be a folder and OUT end in .dmg" >&2; exit 64; }
here=$(cd "$(dirname "$0")" && pwd -P); assets="$here/../assets/dmg"
VOLNAME=WizardOS
# LAYOUT (points). Keep in step with assets/render-dmg-background.cjs (W, H, ICON, PKG_X, PKG_Y);
# next/mac/Tests/test_dmg_layout.py checks both.
WIN_W=660 WIN_H=440 ICON=96 PKG_X=170 PKG_Y=220 HELP_X=540 HELP_Y=352
PKG_NAME="Install WizardOS.pkg" HELP_NAME="How to install WizardOS.txt"

warn() { echo "::warning::dmg-window: $*" >&2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/dmg-window.XXXXXX"); mnt="$work/mnt"; mounted=0
cleanup() {
  (( mounted )) && { hdiutil detach "$mnt" -quiet || hdiutil detach "$mnt" -force -quiet || true; }
  rm -rf "$work"
}
trap cleanup EXIT

# Background: one multi-resolution TIFF (1x + Retina 2x) when tiffutil can make it, else the 1x PNG.
rm -rf "$stage/.background"; mkdir -p "$stage/.background"
bgname=background.tiff
if ! tiffutil -cathidpicheck "$assets/background.png" "$assets/background@2x.png" -out "$stage/.background/$bgname" >/dev/null 2>&1; then
  bgname=background.png; cp "$assets/background.png" "$stage/.background/$bgname"
fi

rw="$work/rw.dmg"
# hdiutil create fails intermittently on busy machines (seen on GitHub-hosted macos-15); retry before giving up.
for attempt in 1 2 3; do
  hdiutil create -quiet -volname "$VOLNAME" -srcfolder "$stage" -fs HFS+ -format UDRW -ov "$rw" && break
  (( attempt < 3 )) || { echo "hdiutil create failed $attempt times" >&2; exit 1; }
  echo "hdiutil create failed (attempt $attempt); retrying in 15s" >&2; rm -f "$rw"; sleep 15
done

layout() { # $1 mount point. Finder arranges the window and writes .DS_Store; at most 90 s per try.
  perl -e 'alarm shift; exec @ARGV' 90 osascript - "$1" "$bgname" <<OSA
on run argv
  set mountPath to item 1 of argv
  set bgName to item 2 of argv
  set mountedFolder to (POSIX file mountPath) as alias
  tell application "Finder"
    -- Its own window on the mounted folder, never whatever Finder window is frontmost.
    set w to make new Finder window to mountedFolder
    set current view of w to icon view
    set toolbar visible of w to false
    set statusbar visible of w to false
    try
      set pathbar visible of w to false
    end try
    try
      set sidebar width of w to 0
    end try
    -- Bounds include the title bar (about 28 points).
    set bounds of w to {200, 120, 200 + $WIN_W, 120 + $WIN_H + 28}
    set o to icon view options of w
    set arrangement of o to not arranged
    set icon size of o to $ICON
    set text size of o to 12
    set shows item info of o to false
    set shows icon preview of o to false
    set label position of o to bottom
    set background picture of o to ((POSIX file (mountPath & "/.background/" & bgName)) as alias)
    set f to target of w
    set position of item "$PKG_NAME" of f to {$PKG_X, $PKG_Y}
    set position of item "$HELP_NAME" of f to {$HELP_X, $HELP_Y}
    update f without registering applications
    delay 2
    -- Reopen once so Finder flushes the view settings to .DS_Store.
    close w
    set w to make new Finder window to mountedFolder
    set toolbar visible of w to false
    set statusbar visible of w to false
    set bounds of w to {200, 120, 200 + $WIN_W, 120 + $WIN_H + 28}
    delay 2
    close w
  end tell
end run
OSA
}

arranged=0
if [[ ${DMG_WINDOW:-1} != 0 ]]; then
  mkdir -p "$mnt"
  if hdiutil attach -readwrite -noverify -noautoopen -mountpoint "$mnt" "$rw" >/dev/null; then
    mounted=1
    for attempt in 1 2 3; do
      if layout "$mnt"; then
        for _ in $(seq 1 20); do [[ -s "$mnt/.DS_Store" ]] && break; sleep 0.5; done
        if [[ -s "$mnt/.DS_Store" ]]; then arranged=1; break; fi
        warn "Finder wrote no .DS_Store (attempt $attempt)"
      else
        rc=$?
        warn "Finder could not arrange the window (attempt $attempt, exit $rc)"
        # 142 = killed by the alarm: Finder is waiting on something nobody answers (an Automation prompt). Stop.
        (( rc == 142 )) && break
      fi
      sleep 5
    done
    sync
    for attempt in 1 2 3; do
      hdiutil detach "$mnt" -quiet && { mounted=0; break; }
      sleep 5; (( attempt < 3 )) || { hdiutil detach "$mnt" -force -quiet; mounted=0; }
    done
  else
    warn "could not mount the read-write image to arrange it"
  fi
fi
if (( arranged )); then
  echo "dmg-window: Finder window arranged (background, sized window, icons placed)"
else
  [[ ${DMG_WINDOW:-1} == 0 ]] && echo "dmg-window: DMG_WINDOW=0, plain window" \
    || warn "the DMG opens as a plain Finder window this time (no background or placed icons); its contents are unchanged"
fi

# The compressed DMG is made from a copy of the arranged volume with `hdiutil create -srcfolder`, the same way the
# notarize job rebuilds it around the notarized app (it copies the mounted DMG with ditto, dot files included). So
# this build's DMG already proves the window survives that rebuild: .DS_Store finds its background by volume name and
# path, and the volume name stays WizardOS.
final="$work/final"; rm -rf "$final"; mkdir -p "$final"
mkdir -p "$mnt"
if hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mnt" "$rw" >/dev/null; then
  mounted=1
  ditto "$mnt" "$final/root"
  hdiutil detach "$mnt" -quiet || hdiutil detach "$mnt" -force -quiet; mounted=0
else
  warn "could not mount the arranged image again; making a plain DMG"
  arranged=0; ditto "$stage" "$final/root"
fi
rm -rf "$final/root/.fseventsd" "$final/root/.Trashes" "$final/root/.Spotlight-V100" "$final/root/.TemporaryItems"
(( arranged )) || rm -rf "$final/root/.background" "$final/root/.DS_Store"
rm -f "$out"
for attempt in 1 2 3; do
  hdiutil create -quiet -volname "$VOLNAME" -srcfolder "$final/root" -fs HFS+ -format UDZO -ov "$out" && break
  (( attempt < 3 )) || { echo "hdiutil create failed $attempt times" >&2; exit 1; }
  echo "hdiutil create failed (attempt $attempt); retrying in 15s" >&2; rm -f "$out"; sleep 15
done
rm -rf "$stage/.background"
