#!/bin/bash
# Makes the WizardOS DMG: the classic drag-to-install Finder window (Miguel, 18 Dec 2026). WizardOS.app on the left,
# an Applications shortcut on the right, an arrow and "Drag WizardOS to Applications" between them on a calm branded
# background (next/mac/assets/dmg, made by assets/render-dmg-background.cjs), a sized window without toolbar or
# sidebar, 128 pt icons, nothing selected, and the app icon as the mounted disk's icon (.VolumeIcon.icns).
# Usage: dmg-window.sh STAGE_DIR OUT.dmg   (STAGE_DIR holds WizardOS.app, the Applications link and .VolumeIcon.icns)
#
# How: a read-write image of STAGE_DIR (plus .background/) is mounted, Finder arranges its window over AppleScript
# and writes the volume's .DS_Store, then the image is compressed to UDZO. Finder can't always be scripted (no GUI
# session, Automation not allowed, AppleEvent timeouts on busy CI Macs): the layout is retried, and if it still fails
# the DMG is made anyway, plain, with a warning. A release never fails on the window's looks.
# DMG_WINDOW=0 skips Finder (plain DMG). The notarize job in .github/workflows/release.yml runs no project code; it
# keeps this layout because it copies the whole volume (.DS_Store, .background, .VolumeIcon.icns and the Applications
# link) into its rebuild and makes the DMG the same way as make_dmg below (UDRW, custom-icon flag, convert to UDZO).
set -euo pipefail

stage=${1:?usage: dmg-window.sh STAGE_DIR OUT.dmg}; out=${2:?usage: dmg-window.sh STAGE_DIR OUT.dmg}
[[ -d $stage && $out == *.dmg ]] || { echo "dmg-window: STAGE_DIR must be a folder and OUT end in .dmg" >&2; exit 64; }
here=$(cd "$(dirname "$0")" && pwd -P); assets="$here/../assets/dmg"
VOLNAME=WizardOS
# LAYOUT (points). Keep in step with assets/render-dmg-background.cjs (W, H, ICON, APP_X, APPS_X, ROW_Y);
# next/mac/Tests/test_dmg_layout.py checks both.
WIN_W=640 WIN_H=400 ICON=128 APP_X=160 APPS_X=480 ROW_Y=190
APP_NAME="WizardOS.app" APPS_NAME="Applications"
# FinderInfo with kHasCustomIcon (0x0400) set: makes a volume show its .VolumeIcon.icns. Used when SetFile (Xcode
# command line tools) is missing; the notarize job writes the same bytes.
CUSTOM_ICON_FINDERINFO=0000000000000000040000000000000000000000000000000000000000000000

warn() { echo "::warning::dmg-window: $*" >&2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/dmg-window.XXXXXX"); mnt="$work/mnt"; mounted=0
cleanup() {
  (( mounted )) && { hdiutil detach "$mnt" -quiet || hdiutil detach "$mnt" -force -quiet || true; }
  rm -rf "$work"
}
trap cleanup EXIT

[[ -d "$stage/$APP_NAME" ]] || { echo "dmg-window: no $APP_NAME in $stage" >&2; exit 64; }
[[ -L "$stage/$APPS_NAME" ]] || { echo "dmg-window: no $APPS_NAME link in $stage" >&2; exit 64; }

# Background: one multi-resolution TIFF (1x + Retina 2x) when tiffutil can make it, else the 1x PNG.
rm -rf "$stage/.background"; mkdir -p "$stage/.background"
bgname=background.tiff
if ! tiffutil -cathidpicheck "$assets/background.png" "$assets/background@2x.png" -out "$stage/.background/$bgname" >/dev/null 2>&1; then
  bgname=background.png; cp "$assets/background.png" "$stage/.background/$bgname"
fi

custom_icon() { # $1 mounted volume, $2 icon file: put it in as .VolumeIcon.icns and show it as the disk's icon
  # Copied into the mounted image, not left to `hdiutil create -srcfolder`: 0.8.87's DMG lost it in the final image
  # although Finder had seen it on the arranged one.
  [[ -f "$1/.VolumeIcon.icns" ]] || { [[ -n "${2:-}" && -f "$2" ]] && cp "$2" "$1/.VolumeIcon.icns"; } || return 0
  SetFile -a C "$1" 2>/dev/null || xattr -wx com.apple.FinderInfo "$CUSTOM_ICON_FINDERINFO" "$1" \
    || warn "could not set the volume's custom icon flag"
}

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
    set text size of o to 13
    set shows item info of o to false
    set shows icon preview of o to false
    set label position of o to bottom
    set background picture of o to ((POSIX file (mountPath & "/.background/" & bgName)) as alias)
    set f to target of w
    set position of item "$APP_NAME" of f to {$APP_X, $ROW_Y}
    set position of item "$APPS_NAME" of f to {$APPS_X, $ROW_Y}
    -- Hidden files, for anyone who shows them: placed outside the window, never over the drawing.
    repeat with n in {".background", ".VolumeIcon.icns", ".fseventsd", ".Trashes"}
      try
        set position of item (n as text) of f to {$WIN_W + 200, 100}
      end try
    end repeat
    -- Nothing selected when the window opens.
    try
      select {}
    end try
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
    custom_icon "$mnt" "$stage/.VolumeIcon.icns"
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

# The compressed DMG is made from a copy of the arranged volume, the same way the notarize job rebuilds it around the
# notarized app (it copies the mounted DMG with ditto, dot files and the Applications link included, then runs the
# same steps as make_dmg). So this build's DMG already proves the window survives that rebuild: .DS_Store finds its
# background by volume name and path, and the volume name stays WizardOS.
make_dmg() { # $1 root folder, $2 out.dmg: UDRW image, custom-icon flag on the volume, then UDZO
  local root=$1 dest=$2 tmp="$work/final-rw.dmg" m="$work/final-mnt" attempt icon="$work/volume-icon.icns"
  [[ -f "$stage/.VolumeIcon.icns" ]] && cp "$stage/.VolumeIcon.icns" "$icon" || icon=""
  for attempt in 1 2 3; do
    hdiutil create -quiet -volname "$VOLNAME" -srcfolder "$root" -fs HFS+ -format UDRW -ov "$tmp" && break
    (( attempt < 3 )) || { echo "hdiutil create failed $attempt times" >&2; exit 1; }
    echo "hdiutil create failed (attempt $attempt); retrying in 15s" >&2; rm -f "$tmp"; sleep 15
  done
  mkdir -p "$m"
  if hdiutil attach -readwrite -noverify -noautoopen -nobrowse -mountpoint "$m" "$tmp" >/dev/null; then
    custom_icon "$m" "$icon"; sync
    [[ -z "$icon" || -f "$m/.VolumeIcon.icns" ]] || warn "the DMG has no .VolumeIcon.icns (generic disk icon)"
    hdiutil detach "$m" -quiet || hdiutil detach "$m" -force -quiet
  else
    warn "could not mount the final image to set its disk icon"
  fi
  rm -f "$dest"
  hdiutil convert -quiet "$tmp" -format UDZO -o "$dest"
  rm -f "$tmp"
}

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
make_dmg "$final/root" "$out"
rm -rf "$stage/.background"
