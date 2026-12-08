#!/usr/bin/env python3
"""try-wizard#342: the setup page on the Mac and on the phone follow each other, and the phone never gets stuck.

The page's own follow()/leave()/followDraft() run here in Node on stand-ins for the page (show, api, the name field):
- the Mac leaves "Waiting for your device" by itself within seconds of the Wizard seeing the phone;
- a step moved on the other device shows here; the Mac-only Bring step shows on the phone too;
- setup finished on either device takes this one into the same first chat;
- a phone whose page is gone (404) or whose Wizard stops answering goes back into the Wizard (today's behaviour)
  instead of a stuck screen, and notes it so Wizard UX doesn't send it straight back;
- typing on one device shows on the other, never over what is being typed here.
"""
import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

PAGE = Path(__file__).resolve().parents[1] / 'overlay/opt/wizard/setup/static/index.html'

STUBS = r"""
let now = 0
const timers = []
const setTimeout = (f, ms) => timers.push({ at: now + (ms || 0), f })
const clearTimeout = () => {}
const tick = async (ms) => { now += ms; for (const t of timers.splice(0)) { if (t.at <= now) t.f(); else timers.push(t) } await new Promise((r) => setImmediate(r)) }
const Date = { now: () => now }
const document = { hidden: false, activeElement: null }
const field = { value: '' }, next1 = { disabled: true }
const $ = (sel) => sel === '#name' ? field : sel === '#next1' ? next1 : { textContent: '' }
const $$ = () => []
const location = { replaced: null, replace(u) { this.replaced = u } }
const store = new Map()
const sessionStorage = { getItem: (k) => store.get(k) ?? null, setItem: (k, v) => store.set(k, String(v)) }
let answers = []          // what /api/state answers, in turn (an Error to fail)
const api = async (path) => { const a = answers.length > 1 ? answers.shift() : answers[0]; if (a instanceof Error) throw a; return JSON.parse(JSON.stringify(a)) }
const shown = []
let current = null, followedAt = 0, state = { name: '', brain: { kind: 'apikey' }, verified: true }
let phoneMovedOn = false, wakingAway = false, preboot = false, brainKind = null
const ME = 'me'
function show(step, opts = {}) { if (viaPhone && step === 4) step = 5; current = step; shown.push([step, !!opts.follow]) }
function setName() {}
function wokeElsewhere() {}
const nf = (status) => Object.assign(new Error('x'), { status })
"""


def page_logic(html):
    start = html.index('const FOLLOW_MS = ')
    end = html.index('</script>', start)
    return html[start:end]


@unittest.skipUnless(shutil.which('node'), 'node not installed')
class PageFollows(unittest.TestCase):
    def run_node(self, scenario):
        script = STUBS + page_logic(PAGE.read_text()) + '\n;(async () => {\n' + scenario + '\n})().catch((e) => { console.error(e); process.exit(1) })'
        out = subprocess.run(['node', '-e', script], capture_output=True, text=True, timeout=30)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout.strip().splitlines()[-1])

    def test_follows_every_second(self):
        self.assertIsNotNone(re.search(r'const FOLLOW_MS = 1000\b', PAGE.read_text()))

    def test_the_mac_leaves_waiting_for_your_device_once_the_phone_came(self):
        out = self.run_node("""
current = 4
answers = [{ setup: SETUP_KIND, step: '4', stepBy: 'me', stepAt: 1, phoneSeen: false }]
await follow(); await tick(1000)
const before = current
answers = [{ setup: SETUP_KIND, step: '4', stepBy: 'me', stepAt: 1, phoneSeen: true }]
await follow(); await tick(1500)
console.log(JSON.stringify({ before, after: current }))
""")
        self.assertEqual(out, {'before': 4, 'after': 5})

    def test_a_step_moved_on_the_other_device_shows_here(self):
        out = self.run_node("""
viaPhone = true; current = 3
answers = [{ setup: SETUP_KIND, step: 'bring', stepBy: 'mac', stepAt: 5 }]
await follow()
const bring = current
answers = [{ setup: SETUP_KIND, step: '4', stepBy: 'mac', stepAt: 6 }]
await follow()
console.log(JSON.stringify({ bring, phoneStep: current, shown }))
""")
        self.assertEqual(out['bring'], 'bring', 'the phone shows the Bring step too (it can skip it)')
        self.assertEqual(out['phoneStep'], 5, "the Mac's phone step is this phone: on to Start chatting")
        self.assertTrue(all(follow for _, follow in out['shown']), 'a followed step is not posted back')

    def test_finished_on_the_other_device_opens_the_same_first_chat(self):
        out = self.run_node("""
viaPhone = true; startedDone = false; current = 5
answers = [{ setup: SETUP_KIND, done: true, target: '/wizard-os-home/?session=wizard_1' }]
await follow()
console.log(JSON.stringify({ to: location.replaced, left: sessionStorage.getItem('wizard.mac-setup-left-at') }))
""")
        self.assertEqual(out['to'], '/wizard-os-home/?session=wizard_1')
        self.assertIsNotNone(out['left'])

    def test_a_phone_whose_page_is_gone_goes_back_into_the_wizard(self):
        out = self.run_node("""
viaPhone = true; current = 2
answers = [nf(404)]
await follow()
console.log(JSON.stringify({ to: location.replaced }))
""")
        self.assertEqual(out['to'], '/wizard-os-home/')

    def test_a_phone_whose_wizard_stops_answering_is_never_stuck(self):
        out = self.run_node("""
viaPhone = true; current = 2
answers = [nf(502)]
for (let i = 0; i < 14; i++) await follow()
const after14 = location.replaced
await follow()
console.log(JSON.stringify({ after14, after15: location.replaced, left: !!sessionStorage.getItem('wizard.mac-setup-left-at') }))
""")
        self.assertEqual(out, {'after14': None, 'after15': '/wizard-os-home/', 'left': True})

    def test_a_blip_is_forgiven(self):
        out = self.run_node("""
viaPhone = true; current = 2
for (let i = 0; i < 10; i++) { answers = [nf(502)]; await follow() }
answers = [{ setup: SETUP_KIND, step: '2', stepBy: 'me', stepAt: 1 }]; await follow()
for (let i = 0; i < 10; i++) { answers = [nf(502)]; await follow() }
console.log(JSON.stringify({ to: location.replaced }))
""")
        self.assertIsNone(out['to'])

    def test_the_mac_never_leaves_on_errors(self):
        out = self.run_node("""
viaPhone = false; current = 2
answers = [nf(404)]
for (let i = 0; i < 30; i++) await follow()
console.log(JSON.stringify({ to: location.replaced }))
""")
        self.assertIsNone(out['to'])

    def test_typing_shows_on_the_other_device_but_never_over_typing_here(self):
        out = self.run_node("""
current = 1; now = 10000
answers = [{ setup: SETUP_KIND, draft: { name: { value: 'Merl', by: 'phone', at: 1 } } }]
await follow()
const shownName = field.value
typedAt = now; field.value = 'Mor'
answers = [{ setup: SETUP_KIND, draft: { name: { value: 'Merlin', by: 'phone', at: 2 } } }]
await follow()
const whileTyping = field.value
answers = [{ setup: SETUP_KIND, draft: { name: { value: 'Mine', by: 'me', at: 3 } } }]
now += 5000; field.value = 'x'
await follow()
console.log(JSON.stringify({ shownName, enabled: !next1.disabled, whileTyping, own: field.value }))
""")
        self.assertEqual(out, {'shownName': 'Merl', 'enabled': True, 'whileTyping': 'Mor', 'own': 'x'})


if __name__ == '__main__':
    unittest.main()
