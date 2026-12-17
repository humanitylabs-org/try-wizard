#!/bin/bash
# Build Wizard.app (front end) with Wizard Host.app (back-end runner) embedded as a login item.
# Runs on an Apple Silicon Mac: the Mac release workflow (macos-15) or by hand. Output: dist/Wizard.app, dist/Wizard-<ver>.dmg
set -euo pipefail
VER=${VER:-0.7.0}
BUILD=${BUILD:?Set BUILD to a new monotonic positive release build number}
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { printf 'Invalid BUILD: positive decimal required\n' >&2; exit 2; }
cd "$(dirname "$0")"
SRC=$PWD
SPARKLE_DIR=${SPARKLE_DIR:?Set SPARKLE_DIR to the verified Sparkle 2.10.0 distribution}
SPARKLE_PUBLIC_KEY=${SPARKLE_PUBLIC_KEY:?Set the public Ed25519 key; private key must stay on signer}
SPARKLE_FEED=${SPARKLE_FEED:-https://downloads.aiwizards.com/mac/appcast.xml}
SIGN_IDENTITY=${SIGN_IDENTITY:--}
RELEASE_ID=${RELEASE_ID:-$(git rev-parse HEAD)}
OUT=$SRC/dist
rm -rf "$OUT/Wizard.app" "$OUT/obj"; mkdir -p "$OUT/obj"

TARGET="arm64-apple-macos14.0"
SWIFTC=(xcrun swiftc -O -target "$TARGET" -swift-version 5)

APP=$OUT/Wizard.app
HOST=$APP/Contents/Library/LoginItems/"Wizard Host.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$HOST/Contents/MacOS" "$HOST/Contents/Resources"

mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
"${SWIFTC[@]}" Shared/Shared.swift Shared/LoopbackOwner.swift Shared/DiskIdentity.swift Shared/Brand.swift Shared/UpdateContract.swift Shared/StandardAdmission.swift Shared/LeaseRetry.swift Shared/GuestPatchCommand.swift Shared/HostTermination.swift Shared/ResetPlan.swift Shared/ResetFlow.swift Shared/VMResources.swift Shared/BringFromMac.swift Shared/MediaHelper.swift Shared/OSUpdateVerdict.swift Host/OSUpdates.swift Host/main.swift -framework Virtualization -framework AppKit -framework IOKit -o "$HOST/Contents/MacOS/Wizard Host"
"${SWIFTC[@]}" Shared/Shared.swift Shared/LoopbackOwner.swift Shared/DiskIdentity.swift Shared/Brand.swift Shared/UpdateContract.swift Shared/ShellToken.swift Shared/OSDownload.swift Shared/AppUpdateStatus.swift Shared/ReadyUpdate.swift Shared/BackupContract.swift Shared/DownloadDestinations.swift Shared/FrontDoorHandoff.swift Shared/RollbackRetirement.swift Shared/DragRegions.swift Shared/BundledGuestUpdate.swift Shared/FreshGuestCode.swift Shared/GuestUpdateNotice.swift Shared/LaunchSafety.swift Shared/ResetPlan.swift Shared/ResetFlow.swift Shared/InstallLocation.swift Shared/LocalVoiceBar.swift Shared/FirstInstallProgress.swift Shared/EarlySetup.swift Shared/VMResources.swift Shared/SignInWindow.swift Shared/BundleName.swift Shared/DockApps.swift Shared/NowPlaying.swift Shared/AppLocation.swift Shared/HostHandover.swift App/WizardBackup.swift App/WizardEarlySetupPage.swift App/WizardSignIn.swift App/WizardKeys.swift App/WizardVMResources.swift App/MeetingCapture.swift App/MeetingUI.swift App/WizardGuestActivation.swift App/WizardRollbackCleanup.swift App/WizardDockApps.swift App/WizardUpdater.swift App/WizardNowPlaying.swift App/main.swift -F "$SPARKLE_DIR" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks -framework Security -framework UniformTypeIdentifiers -framework CryptoKit -framework WebKit -framework AppKit -framework ServiceManagement -framework Carbon -framework AVFoundation -framework CoreAudio -framework CoreMedia -framework ScreenCaptureKit -framework ApplicationServices -framework CoreLocation -framework MediaPlayer -o "$APP/Contents/MacOS/Wizard"
# Stop here rather than ship an app that macOS 14 kills at launch (a required symbol it doesn't have).
python3 check-launch-symbols.py "$APP/Contents/MacOS/Wizard" "$HOST/Contents/MacOS/Wizard Host"


plist() { # $1 path $2 name $3 bundle id $4 exec $5 extra
cat > "$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$2</string>
<key>CFBundleDisplayName</key><string>$2</string>
<key>CFBundleIdentifier</key><string>$3</string>
<key>CFBundleExecutable</key><string>$4</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VER</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>CFBundleIconFile</key><string>Wizard</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/><key>NSAllowsArbitraryLoads</key><true/></dict>
$5
</dict></plist>
EOF
}
plist "$APP/Contents/Info.plist" "WizardOS" org.humanitylabs.wizard.mvp Wizard \
  '<key>LSApplicationCategoryType</key><string>public.app-category.productivity</string><key>NSMicrophoneUsageDescription</key><string>Wizard uses the microphone for voice messages, dictation and recording your side of meetings.</string><key>NSAudioCaptureUsageDescription</key><string>Wizard records the other side of your calls (the audio your Mac plays) when you start a meeting recording.</string><key>NSScreenCaptureUsageDescription</key><string>Wizard can use screen audio to record calls if direct call audio is unavailable.</string><key>NSCameraUsageDescription</key><string>Wizard uses the camera when you share a photo.</string><key>NSLocationUsageDescription</key><string>Wizard lets the Maps app show where you are, only after you say yes.</string><key>NSLocationWhenInUseUsageDescription</key><string>Wizard lets the Maps app show where you are, only after you say yes.</string><key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>org.humanitylabs.wizard.app-link</string><key>CFBundleURLSchemes</key><array><string>wizard</string></array></dict></array>'
plist "$HOST/Contents/Info.plist" "Wizard Host" org.humanitylabs.wizard.mvp.host "Wizard Host" '<key>LSUIElement</key><true/>'

# Public metadata only. A private GitHub feed fails visibly; no embedded login/token.
export APP SPARKLE_PUBLIC_KEY SPARKLE_FEED RELEASE_ID BUILD
/usr/bin/python3 - <<'PY'
import hashlib,json,os,pathlib,plistlib,struct
a=pathlib.Path(os.environ['APP']); p=a/'Contents/Info.plist'
import urllib.parse
feed=urllib.parse.urlsplit(os.environ['SPARKLE_FEED'])
assert feed.scheme=='https' or (feed.scheme=='http' and feed.hostname in ('127.0.0.1','::1','localhost')), 'Only HTTPS distribution or loopback developer feeds are allowed'
d=plistlib.loads(p.read_bytes()); d.update(SUFeedURL=os.environ['SPARKLE_FEED'],SUPublicEDKey=os.environ['SPARKLE_PUBLIC_KEY'],SUEnableAutomaticChecks=True,SUAutomaticallyUpdate=False,SUSendProfileInfo=False,SUVerifyUpdateBeforeExtraction=True,SURequireSignedFeed=True,SUUpdateCheckInterval=3600)
p.write_bytes(plistlib.dumps(d))
files=['Contents/MacOS/Wizard','Contents/Library/LoginItems/Wizard Host.app/Contents/MacOS/Wizard Host']
guest=os.environ.get('GUEST_UPDATE_PAYLOAD')
if guest:
 import shutil
 shutil.copytree(guest,a/'Contents/Resources/GuestUpdate',symlinks=False)
 files += [str(p.relative_to(a)) for p in (a/'Contents/Resources/GuestUpdate').rglob('*') if p.is_file()]
def digest(f):
 if '/Contents/MacOS/' in '/'+f:
  data=(a/f).read_bytes()
  assert struct.unpack_from('<I',data)[0]==0xfeedfacf
  at=32
  for _ in range(struct.unpack_from('<I',data,16)[0]):
   cmd,size=struct.unpack_from('<II',data,at)
   if cmd==0x19:
    for i in range(struct.unpack_from('<I',data,at+64)[0]):
     s=at+72+i*80
     if data[s:s+16].split(b'\0')[0]==b'__text':
      length=struct.unpack_from('<Q',data,s+40)[0]; start=struct.unpack_from('<I',data,s+48)[0]
      return hashlib.sha256(data[start:start+length]).hexdigest()
   at+=size
  raise RuntimeError('Missing native text section')
 h=hashlib.sha256()
 with (a/f).open('rb') as stream:
  while True:
   chunk=stream.read(1024*1024)
   if not chunk:break
   h.update(chunk)
 return h.hexdigest()
r=dict(schema=1,releaseID=os.environ['RELEASE_ID'],build=os.environ['BUILD'],arch='arm64',minimumOS='14.0',hostProtocol=1,minimumPeer=1,files={f:digest(f) for f in files},guestPatch='mac-stack-v1' if guest else None)
(a/'Contents/Resources/wizard-release.json').write_text(json.dumps(r,sort_keys=True)+'\n')
PY

# "Bring My Hermes into Wizard": backs up the Mac's Hermes and posts it to WizardOS's front door (127.0.0.1:48030).
mkdir -p "$APP/Contents/Resources/bring-hermes"
install -m 755 bring-hermes/wizard-bring-hermes "$APP/Contents/Resources/bring-hermes/wizard-bring-hermes"

# The app icon is the PWA/phone-app icon (try-wizard#86): dark Void tile, glowing hat. The hat marks stay in brand/.
python3 assets/build-icon.py assets/brand/pwa "$OUT/obj/Wizard.icns" --no-marks
for bundle in "$APP" "$HOST"; do
  cp "$OUT/obj/Wizard.icns" "$bundle/Contents/Resources/Wizard.icns"
  cp assets/brand/wizard-mark-{purple,white}.png "$bundle/Contents/Resources/"
  cp assets/brand/provenance.json "$bundle/Contents/Resources/WizardBrandProvenance.json"
done


cat > "$OUT/obj/host.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.virtualization</key><true/></dict></plist>
EOF
codesign --force --sign "$SIGN_IDENTITY" --options runtime --entitlements "$OUT/obj/host.entitlements" "$HOST"
cat > "$OUT/obj/app.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/><key>com.apple.security.device.camera</key><true/><key>com.apple.security.personal-information.location</key><true/></dict></plist>
EOF
if [[ "$SIGN_IDENTITY" == - ]]; then
  /usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.disable-library-validation bool true' "$OUT/obj/app.entitlements"
fi
# Explicit inside-out signing: retain no implicit --deep signing repair.
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
for x in "$FRAMEWORK"/Versions/B/XPCServices/*.xpc "$FRAMEWORK"/Versions/B/Updater.app "$FRAMEWORK"/Versions/B/Autoupdate; do
  [[ ! -e "$x" ]] || codesign --force --sign "$SIGN_IDENTITY" --options runtime "$x"
done
codesign --force --sign "$SIGN_IDENTITY" --options runtime "$FRAMEWORK"
codesign --force --sign "$SIGN_IDENTITY" --options runtime --entitlements "$OUT/obj/app.entitlements" "$APP"
codesign --verify --deep --strict "$APP"
du -sh "$APP"

if [[ "${DMG:-1}" == 1 ]]; then
  STAGE=$OUT/obj/dmg; rm -rf "$STAGE"; mkdir -p "$STAGE"
  # try-wizard#250: no /Applications shortcut and no app to double-click. Some Macs (macOS 26/27) hold an ad-hoc, not
  # yet notarized app at _dyld_start in /Applications and when it is opened from the DMG, before any of our code
  # runs; the same bytes start from ~/Applications when something else put them there without quarantine. So the DMG
  # offers "Install WizardOS": a package Apple's Installer runs (for this user only, no admin password) that writes
  # WizardOS.app into ~/Applications and opens it (install/postinstall). The app bundle stays in the DMG under the
  # hidden name .WizardOS.app for what reads it there: the release checks (codesign of the DMG's app, the launch
  # test's /Applications passes) and the aiwizards.com/mac Terminal installer. Not `chflags hidden`: on HFS+ that is
  # a com.apple.FinderInfo xattr, which `codesign --verify --strict` rejects and every copy would carry.
  ditto "$APP" "$STAGE/.WizardOS.app"
  PKGROOT=$OUT/obj/pkgroot; PKGSCRIPTS=$OUT/obj/pkgscripts; PKGS=$OUT/obj/pkgs
  rm -rf "$PKGROOT" "$PKGSCRIPTS" "$PKGS"; mkdir -p "$PKGROOT" "$PKGSCRIPTS" "$PKGS"
  ditto "$APP" "$PKGROOT/WizardOS.app"
  install -m 755 "$SRC/install/postinstall" "$PKGSCRIPTS/postinstall"
  # Installer must write ~/Applications/WizardOS.app, never "relocate" onto another copy with the same bundle id
  # (one in /Applications, or the DMG itself): every bundle in the package is marked not relocatable.
  pkgbuild --analyze --root "$PKGROOT" "$OUT/obj/component.plist"
  python3 - "$OUT/obj/component.plist" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, 'rb') as f:
    bundles = plistlib.load(f)
assert bundles and any(b.get('RootRelativeBundlePath') == 'WizardOS.app' for b in bundles), bundles
for b in bundles:
    b['BundleIsRelocatable'] = False
with open(p, 'wb') as f:
    plistlib.dump(bundles, f)
PY
  pkgbuild --root "$PKGROOT" --component-plist "$OUT/obj/component.plist" --scripts "$PKGSCRIPTS" \
    --identifier org.humanitylabs.wizard.mvp.install --version "$VER" --install-location /Applications \
    "$PKGS/WizardOS-app.pkg"
  sed "s/@VERSION@/$VER/g" "$SRC/install/distribution.xml" > "$OUT/obj/distribution.xml"
  productbuild --distribution "$OUT/obj/distribution.xml" --package-path "$PKGS" "$STAGE/Install WizardOS.pkg"
  cat > "$STAGE/How to install WizardOS.txt" <<'TXT'
To install WizardOS, double-click Install WizardOS in this window, then Continue and Install.

The first time, macOS may say it can't check "Install WizardOS": open System Settings > Privacy & Security, choose
Open Anyway, then confirm. No admin password is needed.

It installs WizardOS for you only, into the Applications folder in your home folder (~/Applications), and opens it.
Next time, open WizardOS from there (or from the Dock).
Please don't copy WizardOS into the main Applications folder: on some Macs (macOS 26 and 27) an app that is not yet
notarized by Apple never opens from there.
TXT
  rm -f "$OUT/Wizard-$VER.dmg"
  # hdiutil create fails intermittently on busy machines (seen on GitHub-hosted macos-15); retry before giving up.
  for attempt in 1 2 3; do
    hdiutil create -volname "WizardOS" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$OUT/Wizard-$VER.dmg" && break
    (( attempt < 3 )) || { echo "hdiutil create failed $attempt times" >&2; exit 1; }
    echo "hdiutil create failed (attempt $attempt); retrying in 15s" >&2; rm -f "$OUT/Wizard-$VER.dmg"; sleep 15
  done
  shasum -a 256 "$OUT/Wizard-$VER.dmg"; ls -la "$OUT/Wizard-$VER.dmg"
fi
echo BUILD_OK
