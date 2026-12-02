#!/bin/bash
# Turn the zeroed free space of a packed rootfs.img into real holes, then prove it.
#
#   punch-zero-holes.sh <rootfs.img> <used bytes>
#
# zerofree overwrites blocks that provisioning used and freed (pulled image layers, temp files) with zeros,
# but they stay allocated in the file. GNU tar's --sparse only looks for holes in a file that already has
# some unallocated blocks, so those zeros went into the archive as data: xz shrinks them to almost nothing,
# and the Mac's tar writes every one of them back to disk. A 0.4.0 install took 16 GiB on the Mac with
# ~9.9 GiB of it zeros. With the zeros punched out, the archive stores them as holes and the Mac writes
# only the used blocks, which is what the manifest's installBytes already claims.
set -euo pipefail
IMG=${1:?rootfs.img}; USED=${2:?used bytes}
fallocate --dig-holes "$IMG"
ALLOC=$(( $(stat -c %b "$IMG") * $(stat -c %B "$IMG") ))
SIZE=$(stat -c %s "$IMG")
echo "rootfs $(( SIZE / 1048576 )) MiB, allocated $(( ALLOC / 1048576 )) MiB, used $(( USED / 1048576 )) MiB"
# Used blocks that happen to be all zeros are punched too, so allocated may be below used, never far above.
if [ "$ALLOC" -gt $(( USED + 256 * 1048576 )) ]; then
  echo "rootfs.img still holds $(( (ALLOC - USED) / 1048576 )) MiB more than its used blocks: the free space" \
       "was not punched (does this file system support FALLOC_FL_PUNCH_HOLE?)" >&2
  exit 1
fi
