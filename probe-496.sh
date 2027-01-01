set +e
T=$RUNNER_TEMP/p; mkdir -p $T/bin $T/stage0
curl -fsSL https://downloads.aiwizards.com/mac/appcast.xml > $T/feed.xml
url=$(grep -o 'url="[^"]*Wizard-[^"]*\.zip"' $T/feed.xml | head -1 | cut -d'"' -f2); echo "app: $url"
curl -fsSL "$url" -o $T/app.zip; ditto -x -k $T/app.zip $T/x
app=$(find $T/x -maxdepth 2 -name '*.app' | head -1)
codesign --force --deep --sign - "$app"
cat > $T/bin/hdiutil <<'W'
#!/bin/bash
a=(); for x in "$@"; do [[ $1 == detach && $x == -quiet ]] || a+=("$x"); done
t0=$(date +%s)
if [[ $1 == detach ]]; then
  out=$(/usr/bin/hdiutil "${a[@]}" 2>&1); rc=$?
  { echo "### $(date +%T) hdiutil ${a[*]} rc=$rc took=$(( $(date +%s)-t0 ))s: $out"
  if (( rc )); then
    echo "--- mount"; mount | grep -v "^map\|devfs"; echo "--- info"; /usr/bin/hdiutil info
    echo "--- lsof"; sudo lsof +f -- "$2" 2>&1 | head -30; sudo lsof 2>/dev/null | grep -E "rw.dmg|dmg-window|/dev/r?disk[4-9]" | head -30
    echo "--- ps"; ps axo pid,etime,%cpu,command | sort -k3 -rn | head -12
    echo "--- syslog"; log show --last 20s --style compact --predicate 'process == "diskarbitrationd" OR process CONTAINS "diskimages"' 2>/dev/null | tail -40
  fi; } >> "$PLOG"
  exit $rc
fi
exec /usr/bin/hdiutil "$@"
W
chmod +x $T/bin/hdiutil; export PLOG=$T/plog
for i in $(seq 1 6); do
  rm -rf $T/stage; mkdir $T/stage; ditto "$app" $T/stage/WizardOS.app; ln -s /Applications $T/stage/Applications
  cp "$app/Contents/Resources/Wizard.icns" $T/stage/.VolumeIcon.icns
  : > $PLOG; s=$(date +%s)
  PATH=$T/bin:$PATH next/mac/tools/dmg-window.sh $T/stage $T/out.dmg > $T/o.log 2>&1; rc=$?
  echo "======== run $i exit=$rc $(( $(date +%s)-s ))s"; cat $T/o.log; cat $PLOG
done
