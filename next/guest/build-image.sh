#!/bin/bash
# Build the WizardOS image on an Apple Silicon Mac (Thales): Docker (colima) for the file system work,
# Virtualization.framework (mac/tools/vmrun) for the install itself.
#
#   1. base:      Debian 13 arm64 + kernel + Wizard overlay, as an ext4 disk (Docker)
#   2. provision: boot that disk in a real VM; it runs `curl -fsSL aiwizards.com/os.sh | bash` (fresh mode:
#                 Docker, Runtipi, Wizard App Manager, the default app in every spot, images pulled), checks it,
#                 strips per-box identity and powers off (guest/overlay/opt/wizard/bin/wizard-provision)
#   3. pack:      shrink + zero the free space, manifest with per-file SHA-256, wizard-os-<ver>.tar.xz
#
# `incremental` replaces 1 and 2 (then packs): the previous published disk (FROM_FEED, a feed key such as
# os/latest.json; disk-plan.py decides when that is safe) gets this repo's code-only guest files and is booted with
# provision-update.sh, which updates it to WizardOS TARGET_RELEASE the way a new Mac's first setup does, then runs the
# same checks, factory trim and identity strip as a full build. BUILD_MODE, BASE_INPUTS, FULL_BUILD_AT and CHAIN go
# into the manifest's `build` record (and latest.json) for the next build's decision.
#
# Output: $OUT/wizard-os-$VER.tar.xz (+ .sha256), $OUT/provision-$VER.json (timings, pins, doctor output).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# Optional machine-local Docker/PATH setup; other Macs can export their own environment.
if [ -n "${WIZARD_BUILD_ENV:-}" ]; then . "$WIZARD_BUILD_ENV"; fi
VER=${VER:-0.2.0}
W=${W:-$HERE/../../out/wizard-os-build}   # must be inside Docker/colima's shared mount
BUILD_SOURCE_SHA=${BUILD_SOURCE_SHA:-$(git -C "$HERE" rev-parse HEAD)}
COLIMA_PROFILE=${COLIMA_PROFILE:-wb}
OUT=$W/out; WORK=$W/work; mkdir -p "$OUT" "$WORK"
# Pins (WizardOS release 0.2.0 + wizard-app-manager main). Set both EMPTY (WAM_COMMIT= WAM_IMAGE=) to install today's
# WizardOS release exactly as os.sh does on a Linux box (its release pins, then it follows WizardOS updates like any
# box): .github/workflows/os-image.yml builds the Mac disk that way (try-wizard#266). Unset keeps the old pins.
WAM_COMMIT=${WAM_COMMIT-1eab0eb991e4031f3fd992c9745f0f9d9f4bfd7a}
WAM_IMAGE=${WAM_IMAGE-ghcr.io/humanitylabs-org/wizard-app-manager@sha256:8afef790d701d8bdd6728187f943c5d4de50cd09da5dc29f245f636af32c1117}
# WIZARD_RELEASE (full build; an incremental one uses TARGET_RELEASE): install exactly that WizardOS release, a
# promotion candidate built before releases/stable moves. Empty: os.sh takes releases/stable.
WIZARD_RELEASE=${WIZARD_RELEASE:-}
[[ -z "$WIZARD_RELEASE" || "$WIZARD_RELEASE" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "WIZARD_RELEASE must look like 0.3.780"; exit 1; }
BUILD_DISK_GB=${BUILD_DISK_GB:-48}
# Slim factory (default): voice, Browser and AI Accounts are left out of the download (voice installs itself after
# first launch). FACTORY=full keeps every default app. HERMES_IMAGE pins the Hermes engine image (slim build).
FACTORY=${FACTORY:-slim}
HERMES_IMAGE=${HERMES_IMAGE:-}
VMRUN=$HERE/../mac/tools/vmrun
STEP=${1:-all}
BUILD_MODE=${BUILD_MODE:-full}
PROVISION_CPUS=${PROVISION_CPUS:-4}
t() { date +%s; }

if [ "$STEP" = all ] || [ "$STEP" = base ]; then
echo "== 1. base image"
colima status -p "$COLIMA_PROFILE" >/dev/null 2>&1 || colima start -p "$COLIMA_PROFILE"
docker build -q -t wizard-os-base:$VER "$HERE"
cid=$(docker create wizard-os-base:$VER /bin/true)
docker export "$cid" > "$WORK/base.tar"; docker rm "$cid" >/dev/null
rm -rf "$WORK/g"; mkdir -p "$WORK/g"; cp -R "$HERE/overlay" "$WORK/g/overlay"; cp "$HERE/check-image.sh" "$WORK/g/"
# The Mac-only files the app's guest update installs (build-code-payload.py HOST_ONLY: host-capabilities.json, the app
# sends the shell token) go on the disk too (try-wizard#390), so a fresh Mac whose disk carries its code can skip that
# update. Safe on this disk: only Mac apps from build 354 accept a disk above 0.4.0, and every app since 319 sends it.
cp -R "$HERE/host-update" "$WORK/g/host-update"
# A locally built engine image (docker save) rides into the build disk and is loaded during provisioning.
if [ -n "${HERMES_IMAGE_TAR:-}" ]; then cp "$HERMES_IMAGE_TAR" "$WORK/g/hermes-image.tar"; fi
printf 'WAM_COMMIT=%s\nWAM_IMAGE=%s\nHERMES_IMAGE=%s\nFACTORY=%s\n' "$WAM_COMMIT" "$WAM_IMAGE" "$HERMES_IMAGE" "$FACTORY" > "$WORK/g/provision.env"
# A promotion candidate (os-image.yml input wizardos): os.sh installs that WizardOS release instead of releases/stable.
if [ -n "$WIZARD_RELEASE" ]; then printf 'export WIZARD_RELEASE=%s\n' "$WIZARD_RELEASE" >> "$WORK/g/provision.env"; fi
docker run --rm --privileged -e GB=$BUILD_DISK_GB -v "$WORK:/w" alpine:3.21 sh -eu -c '
apk add -q e2fsprogs tar coreutils shadow file >/dev/null
R=/r; rm -rf $R; mkdir -p $R
tar -xpf /w/base.tar -C $R
cp -a /w/g/overlay/. $R/
cp -a /w/g/host-update/. $R/
chmod 0755 $R/opt/wizard/bin/* $R/usr/local/bin/*; chmod 0644 $R/opt/wizard/bin/wizard-env
chmod 0440 $R/etc/sudoers.d/10-wizard; chown -R root:root $R/etc $R/opt/wizard $R/usr/local/bin
for f in hostname hosts; do cp /w/g/overlay/etc/$f $R/etc/$f; done
ln -sf /run/systemd/resolve/stub-resolv.conf $R/etc/resolv.conf
mount --bind /dev $R/dev; mount -t proc proc $R/proc; mount -t sysfs sys $R/sys
trap "umount $R/sys $R/proc $R/dev 2>/dev/null || true" EXIT
# uid 1000 `wizard`: the user os.sh installs WizardOS as, and the owner of the shared Mac folder.
chroot $R /usr/sbin/useradd -m -u 1000 -U -G sudo -s /bin/bash -c Wizard wizard
chroot $R /usr/bin/passwd -l wizard >/dev/null
chroot $R /usr/bin/passwd -l root >/dev/null
install -d -m 0750 -o 1000 -g 1000 $R/var/lib/wizard
chmod 0644 $R/etc/docker/daemon.json
install -m 0644 /w/g/provision.env $R/var/lib/wizard/provision.env
if [ -f /w/g/hermes-image.tar ]; then install -d -m 0755 $R/var/lib/wizard/images; mv /w/g/hermes-image.tar $R/var/lib/wizard/images/hermes.tar; fi
mkdir -p $R/home/wizard/runtipi/media && chown -R 1000:1000 $R/home/wizard
for m in vmw_vsock_virtio_transport virtio_blk virtio_net virtiofs; do echo $m >> $R/etc/initramfs-tools/modules; done
echo "MODULES=most" > $R/etc/initramfs-tools/conf.d/wizard
KV=$(ls $R/lib/modules | head -1); echo kernel $KV
M=$R/lib/modules/$KV/kernel
for d in drivers/gpu drivers/media drivers/net/wireless drivers/net/ethernet drivers/infiniband drivers/staging drivers/bluetooth drivers/iio drivers/input/touchscreen drivers/hid drivers/usb drivers/sound sound net/wireless net/mac80211 net/bluetooth drivers/scsi drivers/ata drivers/mmc drivers/mtd drivers/isdn drivers/platform drivers/thunderbolt drivers/nfc net/nfc drivers/net/can drivers/remoteproc drivers/leds drivers/spi drivers/i2c; do rm -rf $M/$d; done
chroot $R /usr/sbin/depmod $KV
rm -rf $R/usr/lib/firmware/* $R/lib/firmware/* 2>/dev/null || true
chroot $R /usr/sbin/update-initramfs -c -k $KV >/dev/null 2>&1 || chroot $R /usr/sbin/update-initramfs -u -k $KV
for u in systemd-networkd systemd-resolved systemd-timesyncd serial-getty@hvc0 wizard-grow wizard-firstboot wizard-media \
         wizard-local-proxy wizard-local-routes.path wizard-local-routes.timer wizard-app-trust.service wizard-app-trust.path fstrim.timer \
         wizard-setup wizard-vsock@8930 wizard-ux-bridge wizard-ctl wizard-dev wizard-mac-bridge wizard-provision wizard-messenger wizard-messenger.path wizard-voice wizard-net-mss wizard-zram; do
  chroot $R /usr/bin/systemctl enable $u >/dev/null 2>&1 || { echo "enable failed: $u"; exit 1; }
done
# nginx.service: the Debian nginx site would take port 80 from Runtipi; only wizard-local-proxy runs nginx (try-wizard#266).
# fstrim.timer stays on (overlay drop-in: hourly): freed space must go back to the Mac disk.img (try-wizard#377).
for u in apt-daily.timer apt-daily-upgrade.timer e2scrub_all.timer e2scrub_reap.service getty@tty1.service nginx.service; do
  chroot $R /usr/bin/systemctl mask $u >/dev/null 2>&1 || true
done
chroot $R /usr/bin/systemctl set-default multi-user.target >/dev/null
# The setup page is not part of this base: WizardOS installs it during provisioning (wam setup-page, wizard-provision).
for f in $R/opt/wizard/bin/*; do head -1 $f | grep -q bash && { chroot $R bash -n /opt/wizard/bin/$(basename $f) || exit 1; }; done; echo scripts-parse
mkdir -p /w/boot
cp $R/boot/initrd.img-$KV /w/boot/initrd
K=$R/boot/vmlinuz-$KV
if file $K | grep -q gzip; then gunzip -c $K > /w/boot/vmlinux; else cp $K /w/boot/vmlinux; fi
file /w/boot/vmlinux
umount $R/sys $R/proc $R/dev; trap - EXIT
rm -rf $R/boot/*.old $R/tmp/* $R/var/tmp/* $R/var/log/*.log $R/.dockerenv
find $R -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null || true
rm -f /w/build.img; truncate -s ${GB}G /w/build.img
mkfs.ext4 -q -F -L wizardos -m 1 -E root_owner=0:0 -d $R /w/build.img
e2fsck -fn /w/build.img >/dev/null && echo fsck-clean
rm -rf $R
'
rm -f "$WORK/base.tar"
fi

if [ "$STEP" = all ] || [ "$STEP" = provision ]; then
echo "== 2. provision in a VM (os.sh fresh install)"
[ -x "$VMRUN" ] || bash "$HERE/../mac/tools/build-vmrun.sh"
s=$(t)
"$VMRUN" --kernel "$WORK/boot/vmlinux" --initrd "$WORK/boot/initrd" --disk "$WORK/build.img" \
  --cmdline "console=hvc0 root=/dev/vda rw wizard.provision=1" --cpus "$PROVISION_CPUS" --mem 8192 \
  --console "$WORK/provision-console.log" --timeout 7200 || { echo "provision VM exited $?"; tail -50 "$WORK/provision-console.log"; exit 1; }
echo "provision VM ran $(( $(t) - s ))s"
grep -a -q PROVISION_OK "$WORK/provision-console.log" || { grep -a -E "PROVISION_FAIL|error" "$WORK/provision-console.log" | tail -20; exit 1; }
fi

if [ "$STEP" = incremental ]; then
BUILD_MODE=incremental
: "${FROM_FEED:?FROM_FEED (feed key of the previous disk)}" "${TARGET_RELEASE:?TARGET_RELEASE (WizardOS release)}"
echo "== 1. the previous disk ($FROM_FEED${FROM_DISK:+, disk $FROM_DISK}), updated to WizardOS $TARGET_RELEASE"
colima status -p "$COLIMA_PROFILE" >/dev/null 2>&1 || colima start -p "$COLIMA_PROFILE"
s=$(t)
rm -rf "$WORK/prev" "$WORK/boot" "$WORK/g" "$WORK/build.img"; mkdir -p "$WORK/prev" "$WORK/boot" "$WORK/g"
# Each part is checked against the feed before xz sees it; xz decodes the 24 MiB blocks on every core.
EXPECT_VERSION="${FROM_DISK:-}" python3 "$HERE/disk-plan.py" fetch "$FROM_FEED" | xz -T0 -dc | tar -xSf - -C "$WORK/prev"
mv "$WORK/prev/rootfs.img" "$WORK/build.img"; mv "$WORK/prev/boot/vmlinux" "$WORK/prev/boot/initrd" "$WORK/boot/"
cp "$WORK/prev/manifest.json" "$WORK/previous-manifest.json"; rm -rf "$WORK/prev"
truncate -s "${BUILD_DISK_GB}G" "$WORK/build.img"
echo "previous disk fetched and unpacked in $(( $(t) - s ))s"
s=$(t)
cp -R "$HERE/overlay" "$WORK/g/overlay"
cp -R "$HERE/host-update" "$WORK/g/host-update"
python3 "$HERE/disk-plan.py" inject-list > "$WORK/g/inject.txt"
cp "$HERE/provision-update.sh" "$WORK/g/"
printf 'TARGET_RELEASE=%s\nFROM_DISK=%s\nFROM_RELEASE=%s\nFACTORY=%s\nHERMES_IMAGE=%s\n' \
  "$TARGET_RELEASE" "${FROM_DISK:-}" "${FROM_RELEASE:-}" "$FACTORY" "$HERMES_IMAGE" > "$WORK/g/update.env"
# The code-only guest update a Mac app installs (build-code-payload.py CODE), the update script in wizard-provision's
# place for this one boot (the real one waits in /var/lib/wizard/build), and no stale provision report.
# debugfs, not a loop mount: works in any Docker (the colima VM's or a rootless one) and never mounts the disk.
docker run --rm -v "$WORK:/w" alpine:3.21 sh -eu -c '
apk add -q e2fsprogs e2fsprogs-extra coreutils >/dev/null
I=/w/build.img
rc=0; e2fsck -fy $I >/w/fsck-prev.txt 2>&1 || rc=$?; [ "$rc" -le 1 ] || { cat /w/fsck-prev.txt; exit 1; }
resize2fs $I >/dev/null
mode() { case "$1" in opt/wizard/bin/wizard-env) echo 0100644 ;; opt/wizard/bin/*) echo 0100755 ;;
                      *) if [ -x "/w/g/overlay/$1" ]; then echo 0100755; else echo 0100644; fi ;; esac; }
# mkdir ONLY for a directory the disk lacks: e2fsprogs ext2fs_mkdir writes the new directory inode and its block to the
# disk BEFORE it finds the name taken, and only rolls the bitmaps back. On a disk with a freed inode below its group'"'"'s
# high-water mark (any disk an earlier update wrote, or the `rm` just above) that leaves a live-looking directory inode
# on a free block; the next `write` takes the block: multiply-claimed blocks, corrupted directory (0.6.17).
isdir() { debugfs -R "stat \"$1\"" $I 2>/dev/null | grep -q "Type: directory"; }
made=" "
need_dirs() {   # mkdir commands for the missing parents of <path in the disk>, each once
  p=""
  for part in $(dirname "$1" | tr / " "); do
    p="$p/$part"
    case "$made" in *" $p "*) continue ;; esac
    made="$made$p "; isdir "$p" || echo "mkdir $p"
  done
}
put() {   # put <local file> <path in the disk> <mode>
  d=$(dirname "$2")
  need_dirs "$2"
  echo "cd $d"; echo "rm $(basename "$2")"; echo "write $1 $(basename "$2")"
  echo "sif /$2 mode $3"; echo "sif /$2 uid 0"; echo "sif /$2 gid 0"; echo "cd /"
}
{
  while read -r rel; do [ -n "$rel" ] && put "/w/g/overlay/$rel" "$rel" "$(mode "$rel")"; done < /w/g/inject.txt
  # The Mac-only host-capabilities.json, like a full build (try-wizard#390).
  put /w/g/host-update/opt/wizard/host-capabilities.json opt/wizard/host-capabilities.json 0100644
  # For this one boot: the update script in wizard-provision'"'"'s place; the real one waits in /var/lib/wizard/build.
  need_dirs var/lib/wizard/build/x; echo "sif /var/lib/wizard/build mode 040700"
  put /w/g/overlay/opt/wizard/bin/wizard-provision var/lib/wizard/build/wizard-provision 0100755
  put /w/g/provision-update.sh opt/wizard/bin/wizard-provision 0100755
  put /w/g/update.env var/lib/wizard/build/update.env 0100644
  put /w/g/inject.txt var/lib/wizard/build/inject.txt 0100644
  for f in provision.json provision-doctor.txt provision-containers.txt provision-images.txt; do echo "rm /var/lib/wizard/$f"; done
} > /w/g/debugfs.cmd
debugfs -w -f /w/g/debugfs.cmd $I >/w/g/debugfs.log 2>&1 || { tail -20 /w/g/debugfs.log; exit 1; }
# Read every file back out of the disk: same bytes, root-owned, the right mode.
check() {
  debugfs -R "dump /$2 /tmp/x" $I 2>/dev/null; cmp -s "$1" /tmp/x || { echo "not in the disk: $2"; exit 1; }
  st=$(debugfs -R "stat /$2" $I 2>/dev/null | head -4 | tr "\n" " " | tr -s " ")
  echo "$st" | grep -q "Mode: $(echo $3 | cut -c4-) " || { echo "mode of $2: $st"; exit 1; }
  echo "$st" | grep -q "User: 0 Group: 0 " || { echo "owner of $2: $st"; exit 1; }
}
n=0; while read -r rel; do [ -n "$rel" ] && { check "/w/g/overlay/$rel" "$rel" "$(mode "$rel")"; n=$((n+1)); }; done < /w/g/inject.txt
check /w/g/provision-update.sh opt/wizard/bin/wizard-provision 0100755
check /w/g/overlay/opt/wizard/bin/wizard-provision var/lib/wizard/build/wizard-provision 0100755
check /w/g/update.env var/lib/wizard/build/update.env 0100644
check /w/g/host-update/opt/wizard/host-capabilities.json opt/wizard/host-capabilities.json 0100644
rc=0; e2fsck -fn $I >/w/fsck-inject.txt 2>&1 || rc=$?; [ "$rc" -eq 0 ] || { tail -20 /w/fsck-inject.txt; exit 1; }
echo "put $n code-only guest files and the update script into the previous disk (read back, fsck clean)"
'
echo "injected in $(( $(t) - s ))s"
echo "== 2. update in a VM (WizardOS $TARGET_RELEASE, like a new Mac's first setup)"
[ -x "$VMRUN" ] || bash "$HERE/../mac/tools/build-vmrun.sh"
s=$(t)
"$VMRUN" --kernel "$WORK/boot/vmlinux" --initrd "$WORK/boot/initrd" --disk "$WORK/build.img" \
  --cmdline "console=hvc0 root=/dev/vda rw wizard.provision=1" --cpus "$PROVISION_CPUS" --mem 8192 \
  --console "$WORK/provision-console.log" --timeout 7200 || { echo "update VM exited $?"; tail -50 "$WORK/provision-console.log"; exit 1; }
echo "provision VM ran $(( $(t) - s ))s"
grep -a -q PROVISION_OK "$WORK/provision-console.log" || { grep -a -E "PROVISION_FAIL|error" "$WORK/provision-console.log" | tail -20; exit 1; }
fi

if [ "$STEP" = all ] || [ "$STEP" = pack ] || [ "$STEP" = incremental ]; then
echo "== 3. shrink, manifest, compress"
cp "$HERE/check-image.sh" "$HERE/punch-zero-holes.sh" "$WORK/g/"
cp "$HERE/guest-code.py" "$WORK/g/"
# The code-only guest update a Mac app built from this same source would carry: guest-code.py reads its files back
# from the finished disk, so the app can tell whether the disk already has them (try-wizard#390).
python3 "$HERE/build-code-payload.py" --out "$WORK/g/guest-code-payload" --source-rev "$BUILD_SOURCE_SHA" >/dev/null
docker run --rm --privileged -v "$WORK:/w" debian:trixie bash -euc '
apt-get update -qq >/dev/null && apt-get install -y -qq e2fsprogs zerofree >/dev/null
# The provisioned disk must come back clean: any repair here means writes were lost in the VM.
e2fsck -fn /w/build.img > /w/fsck-build.txt 2>&1 || { echo "build.img is not clean:"; tail -20 /w/fsck-build.txt; exit 1; }
echo "build.img fsck clean"
for f in provision.json provision-doctor.txt provision-containers.txt provision-images.txt; do
  debugfs -R "cat /var/lib/wizard/$f" /w/build.img > /w/$f 2>/dev/null || true
done
rm -f /w/rootfs.img; cp --sparse=always /w/build.img /w/rootfs.img
# resize2fs needs a fresh recorded check on the copy. Only fsck 0/1 are acceptable;
# then require a read-only clean pass (never hide a failed repair).
rc=0; e2fsck -fy /w/rootfs.img > /w/fsck-copy.txt 2>&1 || rc=$?
[ "$rc" -le 1 ] || { cat /w/fsck-copy.txt; exit 1; }
e2fsck -fn /w/rootfs.img >> /w/fsck-copy.txt 2>&1 || { cat /w/fsck-copy.txt; exit 1; }
resize2fs -M /w/rootfs.img >/dev/null 2>&1 || { echo "resize2fs -M failed"; resize2fs -M /w/rootfs.img; exit 1; }
BS=$(dumpe2fs -h /w/rootfs.img 2>/dev/null | sed -n "s/^Block size: *//p"); BC=$(dumpe2fs -h /w/rootfs.img 2>/dev/null | sed -n "s/^Block count: *//p")
# 2 GiB of headroom so the first boot has room before the Mac grows the disk.
NEW=$(( BC + 2*1024*1024*1024/BS )); resize2fs /w/rootfs.img $NEW >/dev/null 2>&1
zerofree /w/rootfs.img
truncate -s $(( NEW * BS )) /w/rootfs.img
e2fsck -fn /w/rootfs.img >/dev/null && echo fsck-clean
apt-get install -y -qq python3 >/dev/null
bash /w/g/check-image.sh /w/rootfs.img
FREE=$(dumpe2fs -h /w/rootfs.img 2>/dev/null | sed -n "s/^Free blocks: *//p")
echo $(( (NEW - FREE) * BS )) > /w/used-bytes
# The zeroed free space must become holes, or the Mac unpacks every zero (see punch-zero-holes.sh).
bash /w/g/punch-zero-holes.sh /w/rootfs.img $(( (NEW - FREE) * BS ))
python3 /w/g/guest-code.py /w/rootfs.img /w/g/guest-code-payload/runtime-bom.json > /w/guest-code.json
echo "rootfs $(( NEW * BS / 1048576 )) MiB, used $(( (NEW - FREE) * BS / 1048576 )) MiB"
'
cp "$WORK/provision.json" "$OUT/provision-$VER.json"
cd "$WORK"
BUILD_MODE="$BUILD_MODE" python3 - "$VER" "$BUILD_SOURCE_SHA" <<'PY'
import json, hashlib, sys, os
v = sys.argv[1]
e = os.environ
def sha(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''): h.update(b)
    return h.hexdigest()
files = ["boot/vmlinux", "boot/initrd", "rootfs.img"]
m = {"name": "WizardOS", "version": v, "stack": "wizard-os-0.2-runtipi",
     "sourceCommit": sys.argv[2],
     "kernel": "boot/vmlinux", "initrd": "boot/initrd", "rootfs": "rootfs.img",
     "cmdline": "console=hvc0 root=/dev/vda rw quiet loglevel=3 systemd.show_status=false",
     "memoryMiB": 6144,
     # Space the unpacked image takes on the Mac (used blocks; the rest of rootfs.img unpacks as holes).
     "installBytes": int(open("used-bytes").read()) + os.path.getsize("boot/vmlinux") + os.path.getsize("boot/initrd"),
     "files": {p: sha(p) for p in files}, "sizes": {p: os.path.getsize(p) for p in files}}
try: m["provision"] = json.load(open("provision.json"))
except Exception: pass
# What guest code the disk carries, and from when (try-wizard#390: a Mac app with the same code skips its update).
m["guestCode"] = json.load(open("guest-code.json"))
when = json.load(open("g/guest-code-payload/runtime-bom.json"))["sources"].get("sourceTime")
if when: m["sourceTime"] = when
# What the next build decides full or incremental on (disk-plan.py): which guest base this disk carries, when its
# chain's last full build was, and how many incremental builds since.
if e.get("BASE_INPUTS"):
    m["build"] = {"mode": e.get("BUILD_MODE", "full"), "baseInputs": e["BASE_INPUTS"],
                  "fullBuildAt": e.get("FULL_BUILD_AT", ""), "chain": int(e.get("CHAIN") or 0)}
    if e.get("BUILD_MODE") == "incremental":
        m["build"]["fromDisk"] = e.get("FROM_DISK", "")
json.dump(m, open("manifest.json", "w"), indent=2); print(json.dumps({k: m[k] for k in ("version", "sizes")}, indent=1))
PY
echo "compress"; s=$(t)
rm -f "$OUT/wizard-os-$VER.tar.xz" "$WORK/disk.tar"
# What the compressor has to work with (try-wizard: the 0.6.10 disk took 1567 s to compress).
echo "build Mac: $(sysctl -n hw.ncpu 2>/dev/null || nproc) cores ($(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo ?) performance), $(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) >> 30 )) GiB; $(xz --version | head -1)"
xz -T0 --info-memory 2>&1 | sed 's/^/xz: /' || true
XZ=(xz -T0 -6 --block-size=24MiB -vv)
# CPU seconds next to the wall time: user+sys well under cores x wall means xz waited for its input.
TIMECMD=""; [ -x /usr/bin/time ] && TIMECMD="/usr/bin/time -l"
# Measured on Thales (10 cores: 4 performance + 6 efficiency, 32 GiB, xz 5.8.4; run 48310813847): xz runs 10 threads
# and is CPU-bound (11588 s user in 1236 s, 1.4 GiB resident, the -T0 memory limit is 8 GiB), so neither more threads
# nor memory helps, and -6 with 24 MiB blocks stays (WizardXZ, download size). Writing the tar to a file first took
# 450 s on its own (the colima mount) and lost the overlap: 1686 s instead of ~1580 s streamed. So: stream (default).
# COMPRESS_VIA_FILE=1 keeps the split measurement.
VIA=${COMPRESS_VIA_FILE:-0}
# GNU tar with sparse entries: the free space of rootfs.img (punched into holes above) stays holes, so the Mac's tar
# (libarchive) writes only the used blocks when it unpacks. That roughly halves the disk needed to install.
# xz in independent 24 MiB blocks (try-wizard#339): the Mac app decodes them on every core at once (WizardXZ), so the
# unpack keeps up with the download; split-release.sh refuses an archive with bigger blocks. Not zstd: macOS's tar
# can't read zstd without Homebrew, and it would make the download bigger.
if [ "$VIA" = 1 ]; then
  docker run --rm -v "$WORK:/w" debian:trixie tar -C /w --sparse --hole-detection=raw -cf /w/disk.tar manifest.json boot rootfs.img
  echo "tar written in $(( $(t) - s ))s ($(( $(stat -f %z "$WORK/disk.tar" 2>/dev/null || stat -c %s "$WORK/disk.tar") >> 20 )) MiB)"; s2=$(t)
  $TIMECMD "${XZ[@]}" < "$WORK/disk.tar" > "$OUT/wizard-os-$VER.tar.xz"
  echo "xz ran $(( $(t) - s2 ))s"; rm -f "$WORK/disk.tar"
else
  docker run --rm -v "$WORK:/w:ro" debian:trixie tar -C /w --sparse --hole-detection=raw -cf - manifest.json boot rootfs.img \
    | $TIMECMD "${XZ[@]}" > "$OUT/wizard-os-$VER.tar.xz"
fi
echo "compressed in $(( $(t) - s ))s (via file: $VIA)"
shasum -a 256 "$OUT/wizard-os-$VER.tar.xz" | tee "$OUT/wizard-os-$VER.tar.xz.sha256"
ls -la "$OUT"
echo IMAGE_OK
fi
