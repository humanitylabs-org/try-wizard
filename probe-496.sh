set +e
T=$RUNNER_TEMP/p; mkdir -p $T/bin $T/old/next/mac/tools
curl -fsSL https://downloads.aiwizards.com/mac/appcast.xml > $T/feed.xml
url=$(grep -o 'url="[^"]*Wizard-[^"]*\.zip"' $T/feed.xml | head -1 | cut -d'"' -f2); echo "app: $url"
curl -fsSL "$url" -o $T/app.zip; ditto -x -k $T/app.zip $T/x
app=$(find $T/x -maxdepth 2 -name '*.app' | head -1)
codesign --force --deep --sign - "$app"
git fetch -q --depth 1 origin main; git archive FETCH_HEAD next/mac/tools next/mac/assets | tar x -C $T/old
# HOLD=<nth image>:<seconds>:<disk|file>: as its first detach starts, something has the disk (or a file on it) open.
cat > $T/bin/hdiutil <<'W'
#!/bin/bash
if [[ $1 == attach ]]; then
  echo x >> $CNT; /usr/bin/hdiutil "$@" > $CNT.out; rc=$?; cat $CNT.out
  IFS=: read n secs kind <<<"${HOLD:-0:0:x}"
  if (( $(wc -l < $CNT) == n )); then
    d=$(awk '/^\/dev\/disk/{print $1;exit}' $CNT.out); m=$(grep -o '/var/folders.*\|/private.*' $CNT.out | tail -1)
    echo "$d $m $secs $kind" > $CNT.hold
  fi
  exit $rc
fi
if [[ $1 == detach && -f $CNT.hold ]]; then
  read d m secs kind < $CNT.hold; rm $CNT.hold
  [[ $kind == disk ]] && f=/dev/r${d#/dev/} || f="$m/WizardOS.app/Contents/Info.plist"
  ( exec 9<"$f" && exec sleep $secs ) >/dev/null 2>&1 & 
  sleep 0.3
fi
exec /usr/bin/hdiutil "$@"
W
chmod +x $T/bin/hdiutil; export CNT=$T/cnt
go() { # name script hold
  rm -rf $T/stage $T/cnt* $T/out.dmg; mkdir $T/stage; ditto "$app" $T/stage/WizardOS.app; ln -s /Applications $T/stage/Applications
  cp "$app/Contents/Resources/Wizard.icns" $T/stage/.VolumeIcon.icns; s=$(date +%s)
  HOLD=$3 PATH=$T/bin:$PATH $2/next/mac/tools/dmg-window.sh $T/stage $T/out.dmg > $T/o.log 2>&1; rc=$?
  echo "======== $1 hold=$3 exit=$rc $(( $(date +%s)-s ))s"; cat $T/o.log
  pkill -x sleep; sleep 1
  for d in $(/usr/bin/hdiutil info | awk '/^image-path/{w=/dmg-window/} w&&/^\/dev\/disk[0-9]+\t/{print $1}'); do echo "left attached: $d"; /usr/bin/hdiutil detach $d -force; done
  if [[ -f $T/out.dmg ]]; then
    /usr/bin/hdiutil verify -quiet $T/out.dmg; echo "verify=$?"; mkdir -p $T/m; /usr/bin/hdiutil attach -readonly -nobrowse -mountpoint $T/m $T/out.dmg >/dev/null
    echo "dmg: $(ls -A $T/m | tr '\n' ' ') flag=$(xattr -px com.apple.FinderInfo $T/m 2>/dev/null | tr -d ' \n' | cut -c17-20) codesign=$(codesign --verify --deep --strict $T/m/WizardOS.app 2>&1; echo $?)"
    /usr/bin/hdiutil detach $T/m >/dev/null || /usr/bin/hdiutil detach $T/m -force
  else echo "NO DMG"; fi
}
if [[ $N == 1 ]]; then
  go old $T/old 1:8:disk; go old $T/old 3:8:disk
  for h in 1:8:disk 2:8:disk 3:8:disk 1:8:file 1:900:file 1:900:disk 2:900:disk 3:900:disk; do go new . $h; done
else for i in $(seq 1 15); do go new . 0:0:x; done; fi
