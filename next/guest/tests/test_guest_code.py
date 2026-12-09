#!/usr/bin/env python3
"""try-wizard#390: the Mac disk says which guest code it carries, so a fresh Mac with the same code skips its update.

The disk build reads every file the app's code-only update would install back from the finished rootfs
(guest-code.py), writes them as `guestCode` (and the source's commit time as `sourceTime`) into manifest.json, and
split-release.sh copies both into the feed. The rule the app applies is tested in next/mac/Tests/FreshGuestCode.
"""
import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, GUEST / file)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


payload = load('build_code_payload', 'build-code-payload.py')
guest_code = load('guest_code', 'guest-code.py')

# Stands in for debugfs: `debugfs -R "dump /<path> <dst>" <image dir>` copies <image dir>/<path> when it is a file.
FAKE_DEBUGFS = '''#!/usr/bin/env python3
import os, shutil, sys
cmd, image = sys.argv[2], sys.argv[3]
_, path, dst = cmd.split(' ')
src = os.path.join(image, path.lstrip('/'))
if os.path.isfile(src):
    shutil.copyfile(src, dst)
else:
    sys.stderr.write('File not found by ext2_lookup\\n')
'''


class GuestCode(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bom = payload.build(self.tmp / 'payload', 'HEAD')

    def test_the_payload_names_its_source_time(self):
        when = self.bom['sources'].get('sourceTime')
        self.assertIsInstance(when, int)
        head = subprocess.check_output(['git', '-C', str(GUEST), 'log', '-1', '--format=%ct', 'HEAD'], text=True).strip()
        self.assertEqual(when, int(head))
        # A source git can't name (e.g. not fetched) leaves the time out rather than failing the release.
        self.assertNotIn('sourceTime', payload.build(self.tmp / 'p2', 'f' * 40)['sources'])

    def test_reads_every_file_back_from_the_disk(self):
        disk = self.tmp / 'disk'
        for rel in self.bom['files']:
            if rel.startswith('overlay/'):
                dst = disk / rel[len('overlay/'):]
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.tmp / 'payload' / rel, dst)
        (disk / 'opt/wizard/bin/wizard-ctl').write_text('older wizard-ctl\n')
        (disk / 'opt/wizard/host-capabilities.json').unlink()
        fake = self.tmp / 'debugfs'
        fake.write_text(FAKE_DEBUGFS)
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
        paths = guest_code.guest_paths(self.bom)
        self.assertIn('opt/wizard/bin/wizard-ctl', paths)
        self.assertFalse([p for p in paths if p.startswith(('overlay/', 'source/'))])
        code = guest_code.read_back(str(disk), paths, debugfs=str(fake))
        want = {rel[len('overlay/'):]: h for rel, h in self.bom['files'].items() if rel.startswith('overlay/')}
        self.assertNotIn('opt/wizard/host-capabilities.json', code)      # missing on the disk: left out
        self.assertNotEqual(code['opt/wizard/bin/wizard-ctl'], want['opt/wizard/bin/wizard-ctl'])
        same = {p for p in want if code.get(p) == want[p]}
        self.assertEqual(same, set(want) - {'opt/wizard/host-capabilities.json', 'opt/wizard/bin/wizard-ctl'})

    @unittest.skipUnless(shutil.which('mkfs.ext4') and shutil.which('debugfs'), 'needs e2fsprogs')
    def test_a_real_ext4_disk(self):
        root = self.tmp / 'root'
        for rel in self.bom['files']:
            if rel.startswith('overlay/'):
                dst = root / rel[len('overlay/'):]
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.tmp / 'payload' / rel, dst)
        img = self.tmp / 'rootfs.img'
        with open(img, 'wb') as f:
            f.truncate(64 << 20)
        subprocess.run(['mkfs.ext4', '-q', '-F', '-d', str(root), str(img)], check=True)
        out = subprocess.run([sys.executable, str(GUEST / 'guest-code.py'), str(img),
                              str(self.tmp / 'payload/runtime-bom.json')], capture_output=True, text=True, check=True)
        want = {rel[len('overlay/'):]: h for rel, h in self.bom['files'].items() if rel.startswith('overlay/')}
        self.assertEqual(json.loads(out.stdout), want)

    def test_the_disk_build_records_it(self):
        build = (GUEST / 'build-image.sh').read_text()
        # Read back from the finished rootfs, after the provision boot and the shrink.
        self.assertLess(build.index('punch-zero-holes.sh /w/rootfs.img'), build.index('guest-code.py /w/rootfs.img'))
        self.assertIn('build-code-payload.py" --out "$WORK/g/guest-code-payload" --source-rev "$BUILD_SOURCE_SHA"', build)
        self.assertIn('m["guestCode"] = json.load(open("guest-code.json"))', build)
        self.assertIn('m["sourceTime"] = when', build)
        # The Mac-only host-capabilities.json is on the disk, so a skipped update loses nothing.
        self.assertIn('cp -a /w/g/host-update/. $R/', build)
        split = (GUEST / 'split-release.sh').read_text()
        self.assertIn('for key in ("guestCode", "sourceTime"):', split)


if __name__ == '__main__':
    unittest.main()
