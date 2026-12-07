#!/usr/bin/env python3
"""try-wizard#339: a fresh Mac unpacks the WizardOS disk on every core.

macOS's tar decodes xz on one core: the 0.6.0 disk (3.34 GB) took 226 s to unpack on a 3-core GitHub Mac after a 29 s
download. The disk is written as many independent xz blocks, so the app decodes it with macOS's own liblzma threaded
decoder (WizardXZ in Shared/OSDownload.swift) and hands tar plain tar (`-xSf`, still sparse). Without that decoder it keeps
`tar -xJSf`. The Swift behaviour is tested in Tests/OSDownload/XZStreamTests.swift (swift test on macOS CI); this pins the wiring.
"""
import pathlib
import re
import unittest

MAC = pathlib.Path(__file__).resolve().parents[1]
ROOT = MAC.parents[1]
MAIN = (MAC / 'App/main.swift').read_text()
XZ = (MAC / 'Shared/OSDownload.swift').read_text()


def body(head):
    start = MAIN.index(head)
    return MAIN[start:MAIN.index('\n    }\n', start)]


class ParallelXZUnpack(unittest.TestCase):
    def test_unpack_decodes_in_the_app_when_it_can(self):
        unpack = body('    private func unpack(_ parts: PartQueue, total: Int64, picked first: URL?) -> Bool {')
        self.assertIn('let xz = WizardXZ()', unpack)
        self.assertIn('try startTar(plain: xz != nil)', unpack)
        # Every read goes through the decoder when there is one, else straight to tar as before.
        self.assertIn('try xz.decode(chunk)', unpack)
        self.assertIn('} else { try self.tarIn?.write(contentsOf: chunk) }', unpack)
        # The end of the archive flushes the decoder before tar's input closes; a damaged or short archive fails.
        self.assertLess(unpack.index('try xz.finish'), unpack.index('self.completeTar(error: failure)'))
        self.assertIn('catch let bad as WizardXZ.Failure', unpack)

    def test_decoder_is_threaded_liblzma_from_macos(self):
        self.assertIn('"/usr/lib/liblzma.5.dylib"', XZ)
        self.assertIn('dlsym(h, "lzma_stream_decoder_mt")', XZ)
        self.assertIn('ProcessInfo.processInfo.activeProcessorCount', XZ)
        # liblzma 5.x lzma_stream / lzma_mt offsets on 64-bit (checked against lzma.h with offsetof).
        self.assertRegex(XZ, r'nextIn = 0, availIn = 8, nextOut = 24, availOut = 32')
        for off in ('toByteOffset: 4, as: UInt32.self', 'toByteOffset: 64, as: UInt64.self', 'toByteOffset: 72, as: UInt64.self'):
            self.assertIn(off, XZ)

    def test_built_and_tested(self):
        build = (MAC / 'build.sh').read_text()
        app_line = next(l for l in build.splitlines() if 'App/main.swift' in l and 'SWIFTC' in l)
        # In OSDownload.swift: the file the installer is already built and tested with (App line, SwiftPM target
        # WizardOSDownload, and the saved check that compiles the real installer on Linux).
        self.assertIn('Shared/OSDownload.swift', app_line)
        self.assertIn('public final class WizardXZ', XZ)
        pkg = (MAC / 'Package.swift').read_text()
        self.assertIn('sources: ["OSDownload.swift"]', pkg)
        self.assertIn('path: "Tests/OSDownload"', pkg)
        self.assertIn('@testable import WizardOSDownload', (MAC / 'Tests/OSDownload/XZStreamTests.swift').read_text())

    def test_disk_build_keeps_many_blocks(self):
        build = (ROOT / 'next/guest/build-image.sh').read_text()
        self.assertRegex(build, r'xz -T0 -6 --block-size=\d+MiB')
        split = (ROOT / 'next/guest/split-release.sh').read_text()
        self.assertIn('xz --robot --list', split)


if __name__ == '__main__':
    unittest.main()
