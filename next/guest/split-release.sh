#!/bin/bash
# Write the WizardOS download feed (latest.json) the Mac app reads, plus the files it names.
#   - An archive no bigger than the part size ships as one file (`url`).
#   - A bigger one is cut into ordered ….tar.xz.partNN files (`parts`). Default 240 MiB: Cloudflare caches files
#     under 512 MB at its edge and the R2 upload API takes up to ~250 MiB per request; the app streams them in
#     order into one tar, checks each part's SHA-256 as it ends and the whole archive's SHA-256 at the end.
#   - `background` lists what WizardOS fetches by itself after first launch (voice), so the app can say up front
#     how much space Wizard will take in total. Override with BACKGROUND_JSON='[...]'.
#   - Refuses an archive whose rootfs.img would unpack dense (free space stored as data) or whose installBytes is the
#     full disk size: the app shows installBytes as the space Wizard takes, and the Mac writes what the archive stores.
#
#   - Refuses an archive with xz blocks over 64 MiB of tar (try-wizard#339): the Mac app decodes the blocks on every
#     core at once (WizardXZ); one big block (plain `xz`, no -T) would unpack on a single core again, several times
#     slower than the download. build-image.sh writes 24 MiB blocks.
#
#   - MIN_APP_BUILD=<build> adds `minAppBuild`: the first Mac app build that accepts this disk (try-wizard#266: disks
#     above 0.4.0 need build 354+). os-feed.py promote waits until the public app is at least that build.
#
#   split-release.sh <wizard-os-x.tar.xz> <out dir> [part MiB, default 240] [url prefix, default relative]
set -euo pipefail
OS=${1:?wizard-os tar.xz}; OUT=${2:?out dir}; MIB=${3:-240}; PREFIX=${4:-}
# Voice = the WizardOS release's Transcriber app, left out of the disk by the factory and installed again after first
# launch (try-wizard#339, wizard-apps fetch-voice): 616 MB speaches image (arm64) + 464 MB faster-whisper-small model to
# download; 1.8 GB image + 0.93 GB model cache on disk.
BACKGROUND_JSON=${BACKGROUND_JSON:-'[{"label":"voice","bytes":1080000000,"installBytes":2730000000}]'}
# Blocks the Mac can decode in parallel: at most 64 MiB of tar in each.
read -r BLOCKS RAW < <(xz --robot --list "$OS" | awk '$1 == "totals" { print $3, $5 }')
[ -n "${BLOCKS:-}" ] && [ -n "${RAW:-}" ] || { echo "can't read the xz blocks of $OS" >&2; exit 1; }
if [ $(( RAW / BLOCKS )) -gt $(( 64 * 1024 * 1024 )) ]; then
  echo "$OS has $BLOCKS xz block(s) for $(( RAW / 1048576 )) MiB of tar: a Mac would unpack it on one core." >&2
  echo "Compress it in blocks (build-image.sh: xz -T0 -6 --block-size=24MiB)." >&2
  exit 1
fi
echo "xz blocks: $BLOCKS for $(( RAW / 1048576 )) MiB of tar"
mkdir -p "$OUT"
NAME=$(basename "$OS")
VER=$(basename "$OS" .tar.xz | sed 's/^wizard-os-//')
rm -f "$OUT/$NAME" "$OUT/$NAME".part*
SIZE=$(stat -c %s "$OS" 2>/dev/null || stat -f %z "$OS")   # GNU stat -f means file system, so try -c first
if [ "$SIZE" -le $(( MIB * 1024 * 1024 )) ]; then
  cp -c "$OS" "$OUT/$NAME" 2>/dev/null || cp "$OS" "$OUT/$NAME"
else
  split -b "${MIB}m" -a 2 -d "$OS" "$OUT/$NAME.part"
fi
python3 - "$OS" "$OUT" "$NAME" "$VER" "$PREFIX" "$BACKGROUND_JSON" "${MIN_APP_BUILD:-}" <<'PY'
import hashlib, json, os, sys, glob
src, out, name, ver, prefix, background, min_app = sys.argv[1:]
def sha(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for b in iter(lambda: f.read(8 << 20), b''): h.update(b)
    return h.hexdigest()
whole = sha(src)
# One streaming pass over the archive (portable: no bsdtar-only flags) reads the manifest and rootfs.img's header.
# Refuse an archive whose rootfs.img would unpack as a dense disk. The Mac's tar writes every byte the archive
# stores, so free space packed as data (zeros included: xz hides them in the download size) lands on the owner's
# disk. The 0.4.0 base image did this: 16 GiB on every Mac, ~10 GiB of it zeros, and installBytes claimed it all.
import tarfile
manifest = None; stored = real = None
with tarfile.open(src, "r|*") as t:
    for m in t:
        member = m.name[2:] if m.name.startswith("./") else m.name
        if member == "manifest.json":
            manifest = json.load(t.extractfile(m))
        elif manifest is not None and member == manifest.get("rootfs", "rootfs.img"):
            stored = sum(n for _, n in m.sparse) if m.sparse else m.size
            real = int(m.pax_headers.get("GNU.sparse.realsize", m.size))
            break
if manifest is None or real is None:
    raise SystemExit("the archive must hold manifest.json first, then the rootfs it names")
install = manifest.get("installBytes") or 0
print(f"rootfs.img {real / 2**30:.2f} GiB, stored {stored / 2**30:.2f} GiB, manifest installBytes {install / 2**30:.2f} GiB")
if not install or install >= real:
    raise SystemExit("manifest installBytes is the full rootfs size, not its used blocks: pack the image with "
                     "next/guest/build-image.sh (used-bytes, punch-zero-holes.sh) instead")
if stored > install + (256 << 20):
    raise SystemExit("rootfs.img stores more than installBytes: its free space was packed as data, so the Mac would "
                     "write it all; punch it into holes first (next/guest/punch-zero-holes.sh)")
feed = {"version": ver, "sha256": whole, "bytes": os.path.getsize(src), "installBytes": manifest.get("installBytes"),
        "background": json.loads(background)}
# What the disk carries (try-wizard#338: a disk is rebuilt every night, so its feed says from what), when known.
release = (manifest.get("provision") or {}).get("wizardos_release")
if release:
    feed["wizardosRelease"] = release
if manifest.get("sourceCommit"):
    feed["sourceCommit"] = manifest["sourceCommit"]
# The guest code it carries (try-wizard#390): the Mac app budgets no upgrade stage when it will skip its own update.
for key in ("guestCode", "sourceTime"):
    if manifest.get(key):
        feed[key] = manifest[key]
# Full or incremental, its guest base and chain (disk-plan.py reads it back from os/latest.json for the next build).
if manifest.get("build"):
    feed["build"] = manifest["build"]
if min_app:
    assert min_app.isdigit() and int(min_app) > 0, "MIN_APP_BUILD must be a Mac app build number"
    feed["minAppBuild"] = int(min_app)
parts = sorted(glob.glob(os.path.join(out, name + '.part*')))
if parts:
    joined = hashlib.sha256(); rows = []
    for p in parts:
        with open(p, 'rb') as f:
            for b in iter(lambda: f.read(8 << 20), b''): joined.update(b)
        rows.append({"url": prefix + os.path.basename(p), "bytes": os.path.getsize(p), "sha256": sha(p)})
    assert joined.hexdigest() == whole, "parts do not reassemble into the archive"
    assert all(r["bytes"] < 500 * 1000**2 for r in rows), "a part is over 500 MB: Cloudflare would not cache it at the edge"
    feed["parts"] = rows
else:
    assert sha(os.path.join(out, name)) == whole
    feed["url"] = prefix + name
json.dump(feed, open(os.path.join(out, "latest.json"), "w"), indent=2)
print(json.dumps(feed, indent=2))
print("FEED_OK", "parts" if parts else "single file")
PY
