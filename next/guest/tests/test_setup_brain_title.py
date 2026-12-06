#!/usr/bin/env python3
"""Mac setup's brain step names the Wizard with a possessive: "Connect bob's brain" (try-wizard#306).

The title used to be `Connect <span class="wname">its</span> brain`, and setName() put the bare name into every
`.wname`, so a Wizard called "bob" read "Connect bob brain". The page's own setName() runs here (in Node when it is
installed) on a stand-in document holding the real step titles.
"""
import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

PAGE = Path(__file__).resolve().parents[1] / 'overlay/opt/wizard/setup/static/index.html'


class BrainTitle(unittest.TestCase):
    def setUp(self):
        self.html = PAGE.read_text()

    def test_title_holds_a_possessive_slot(self):
        self.assertIn('<h1>Connect <span class="wname-of">its</span> brain</h1>', self.html)
        self.assertNotIn('Connect <span class="wname">', self.html)

    @unittest.skipUnless(shutil.which('node'), 'node not installed')
    def test_set_name_reads_as_a_sentence(self):
        fn = re.search(r'function setName\(name\) \{.*?\n\}', self.html, re.S).group(0)
        spans = re.findall(r'<span class="(wname(?:-of)?)">([^<]*)</span>', self.html)
        script = """
const spans = %s.map(([cls, text]) => ({cls, textContent: text}))
const $$ = (sel) => spans.filter((s) => '.' + s.cls === sel)
%s
const out = {}
setName('')
out.before = spans.filter((s) => s.cls === 'wname-of').map((s) => s.textContent)
setName('bob')
out.of = spans.filter((s) => s.cls === 'wname-of').map((s) => s.textContent)
out.plain = [...new Set(spans.filter((s) => s.cls === 'wname').map((s) => s.textContent))]
console.log(JSON.stringify(out))
""" % (json.dumps(spans), fn)
        out = json.loads(subprocess.run(['node', '-e', script], capture_output=True, text=True, check=True).stdout)
        self.assertEqual(out['before'], ['its'], 'no name yet: "Connect its brain"')
        self.assertEqual(out['of'], ["bob's"], '"Connect bob\'s brain"')
        self.assertEqual(out['plain'], ['bob'], 'the other steps keep the bare name ("Waking bob…")')


if __name__ == '__main__':
    unittest.main()
