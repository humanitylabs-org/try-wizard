#!/usr/bin/env python3
"""What guest code a built WizardOS disk for Mac carries (try-wizard#390).

A fresh Mac used to apply the app's bundled code-only guest update (build-code-payload.py) on every new disk, up to 4
minutes of snapshot and maintenance boot, although the disk is built from the same try-wizard code. The image build
runs this on the finished rootfs: for every file that update would install (the payload's runtime-bom.json,
`overlay/<guest path>`), the sha256 of the file as it is on the disk, read back with debugfs (missing files are left
out). build-image.sh writes the result into manifest.json as `guestCode`; split-release.sh copies it into the feed. The
Mac app skips its bundled update when every file it carries is on the disk with the same bytes (or the disk's source is
newer): next/mac/Shared/FreshGuestCode.swift.

  guest-code.py <rootfs.img> <runtime-bom.json>   prints {"<guest path>": "<sha256>", ...}
"""
import hashlib
import json
import os
import subprocess
import sys
import tempfile


def guest_paths(bom):
    return sorted(rel[len('overlay/'):] for rel in bom.get('files', {}) if rel.startswith('overlay/'))


def read_back(image, paths, debugfs='debugfs'):
    out = {}
    with tempfile.TemporaryDirectory() as tmp:
        for i, path in enumerate(paths):
            dst = os.path.join(tmp, str(i))
            # dump writes nothing for a path that isn't a regular file on the disk; its errors go to stderr.
            subprocess.run([debugfs, '-R', 'dump /%s %s' % (path, dst), image],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
            if os.path.isfile(dst):
                with open(dst, 'rb') as f:
                    out[path] = hashlib.sha256(f.read()).hexdigest()
    return out


def main(argv):
    if len(argv) != 3:
        sys.stderr.write(__doc__ or '')
        return 2
    with open(argv[2]) as f:
        bom = json.load(f)
    paths = guest_paths(bom)
    code = read_back(argv[1], paths)
    missing = [p for p in paths if p not in code]
    sys.stderr.write('guest code: %d of %d files on the disk%s\n' % (
        len(code), len(paths), (' (missing: %s)' % ', '.join(missing)) if missing else ''))
    json.dump(code, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write('\n')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
