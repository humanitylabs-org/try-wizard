#!/usr/bin/env python3
"""What guest code a built WizardOS disk for Mac carries (try-wizard#390).

A fresh Mac used to apply the app's bundled code-only guest update (build-code-payload.py) on every new disk, up to 4
minutes of snapshot and maintenance boot, although the disk is built from the same try-wizard code. The image build
runs this on the finished rootfs: for every file that update would install (the payload's runtime-bom.json,
`overlay/<guest path>`), the sha256 of the file as it is on the disk, read back with debugfs (missing files are left
out, and so is a unit or drop-in the update would switch on when the disk has it off). build-image.sh writes the result into manifest.json as `guestCode`; split-release.sh copies it into the feed. The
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


def read_back(image, paths, debugfs='debugfs', keep_text=False):
    """{path: sha256} of each file on the disk (or its text with keep_text); paths not on it are left out."""
    out = {}
    with tempfile.TemporaryDirectory() as tmp:
        for i, path in enumerate(paths):
            dst = os.path.join(tmp, str(i))
            # dump writes nothing for a path that isn't a regular file on the disk; its errors go to stderr.
            subprocess.run([debugfs, '-R', 'dump /%s %s' % (path, dst), image],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
            if os.path.isfile(dst):
                with open(dst, 'rb') as f:
                    raw = f.read()
                out[path] = raw.decode('utf-8', 'replace') if keep_text else hashlib.sha256(raw).hexdigest()
    return out


UNIT_DIR = 'etc/systemd/system/'
# The drop-in makes Debian's fstrim.timer hourly; code-update.py also unmasks and enables the timer (try-wizard#377).
TRIM_DROPIN = 'etc/systemd/system/fstrim.timer.d/50-wizard-hourly.conf'


def _stat(image, path, debugfs):
    """debugfs `stat` of a path on the disk (it never follows the last symlink), or '' when it isn't there."""
    out = subprocess.run([debugfs, '-R', 'stat /%s' % path, image], capture_output=True, text=True, check=False).stdout
    return out if 'Inode:' in out else ''


def _wanted_by(unit_text):
    """The targets a unit's [Install] section hooks it into: (target, 'wants'|'requires') pairs."""
    out, section = [], ''
    for line in unit_text.splitlines():
        line = line.strip()
        if line.startswith('[') and line.endswith(']'):
            section = line
        elif section == '[Install]' and '=' in line:
            key, value = (x.strip() for x in line.split('=', 1))
            if key in ('WantedBy', 'RequiredBy'):
                out += [(t, 'wants' if key == 'WantedBy' else 'requires') for t in value.split()]
    return out


def not_switched_on(image, code, read, debugfs='debugfs'):
    """Files on the disk whose update would also switch something on that the disk has off.

    code-update.py does more than copy: it enables the units it installs (net-mss, zram, messenger, app-trust,
    local-routes) and unmasks and enables fstrim.timer for the hourly drop-in. A disk whose files match but whose unit
    is off (an incremental build from an older disk, try-wizard#390 review) would lose that if the Mac skipped its
    update, so such a file counts as not carried: the app then runs its update as before.
    `read(path)` returns a file's text as it is on the disk.
    """
    off = []
    for path in sorted(code):
        name = path[len(UNIT_DIR):]
        if path.startswith(UNIT_DIR) and '/' not in name and name.endswith(('.service', '.path', '.timer')):
            hooks = _wanted_by(read(path))
            if hooks and not any(_stat(image, '%s%s.%s/%s' % (UNIT_DIR, t, kind, name), debugfs) for t, kind in hooks):
                off.append(path)
        elif path == TRIM_DROPIN:
            masked = '"/dev/null"' in _stat(image, UNIT_DIR + 'fstrim.timer', debugfs)
            if masked or not _stat(image, UNIT_DIR + 'timers.target.wants/fstrim.timer', debugfs):
                off.append(path)
    return off


def main(argv):
    if len(argv) != 3:
        sys.stderr.write(__doc__ or '')
        return 2
    with open(argv[2]) as f:
        bom = json.load(f)
    paths = guest_paths(bom)
    code = read_back(argv[1], paths)
    texts = read_back(argv[1], [p for p in paths if p.startswith(UNIT_DIR)], keep_text=True)
    off = not_switched_on(argv[1], code, lambda p: texts.get(p, ''))
    for path in off:
        del code[path]
    missing = [p for p in paths if p not in code and p not in off]
    sys.stderr.write('guest code: %d of %d files on the disk%s%s\n' % (
        len(code), len(paths), (' (missing: %s)' % ', '.join(missing)) if missing else '',
        (' (switched off on the disk: %s)' % ', '.join(off)) if off else ''))
    json.dump(code, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write('\n')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
