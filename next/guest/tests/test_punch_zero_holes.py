import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

GUEST = Path(__file__).resolve().parents[1]
SCRIPT = GUEST / 'punch-zero-holes.sh'
MIB = 1 << 20


def allocated(p):
    return os.stat(p).st_blocks * 512


@unittest.skipUnless(sys.platform.startswith('linux') and shutil.which('fallocate'), 'needs Linux fallocate')
class PunchZeroHoles(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        # What zerofree leaves behind: 64 MiB of written (allocated) zeros with 4 MiB of real data inside.
        self.img = self.dir / 'rootfs.img'
        self.data = os.urandom(4 * MIB)
        with open(self.img, 'wb') as f:
            f.write(bytes(64 * MIB))
            f.seek(16 * MIB)
            f.write(self.data)
            f.flush()
            os.fsync(f.fileno())

    def run_script(self, used):
        return subprocess.run(['bash', str(SCRIPT), str(self.img), str(used)], capture_output=True, text=True)

    def test_written_zeros_become_holes_and_the_content_stays(self):
        if allocated(self.img) < 60 * MIB:
            self.skipTest('this file system did not allocate the written zeros')
        r = self.run_script(4 * MIB)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertLess(allocated(self.img), 8 * MIB)
        self.assertEqual(self.img.stat().st_size, 64 * MIB)
        with open(self.img, 'rb') as f:
            body = f.read()
        self.assertEqual(body[16 * MIB:20 * MIB], self.data)
        self.assertEqual(body[:16 * MIB].count(0), 16 * MIB)

    def test_fails_when_the_file_holds_far_more_than_its_used_blocks(self):
        # 300 MiB of real data claimed as 0 used bytes: nothing to punch, so the check must stop the build.
        with open(self.img, 'wb') as f:
            for _ in range(300):
                f.write(os.urandom(MIB))
        r = self.run_script(0)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('was not punched', r.stderr)


class BuildImageUsesIt(unittest.TestCase):
    def test_pack_punches_before_the_sparse_tar(self):
        text = (GUEST / 'build-image.sh').read_text()
        self.assertIn('"$HERE/punch-zero-holes.sh" "$WORK/g/"', text)
        punch = text.index('bash /w/g/punch-zero-holes.sh /w/rootfs.img')
        self.assertLess(text.index('zerofree /w/rootfs.img'), punch)
        self.assertLess(punch, text.index('tar -C /w --sparse --hole-detection=raw'))


if __name__ == '__main__':
    unittest.main()
