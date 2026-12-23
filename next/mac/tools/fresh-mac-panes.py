#!/usr/bin/env python3
"""Fresh Mac check, step panes (try-wizard#468): judge one setup pane the way a person sees it.

Robert's fresh Mac (22 Dec 2026, Mac 0.8.91) drew the onboarding's Importer and Messages panes as unstyled, dead HTML:
WebKit refused each app's own stylesheet and script in the sandboxed app frames (CSP 'self' on the window's plain-http
address, WebKit bug 316847; fixed in Mac 0.8.92, #467). The check opens each pane in the real Mac window and fails it
when the pane
  - logs a CSP refusal ("Refused to load") for its own origin,
  - has an unstyled body (the computed font is the browser's serif default, or one of its own stylesheets did not
    load / is missing from document.styleSheets; a link the page disabled itself does not count), or
  - has not run its scripts within 20 s: no WizardApp ready signal, and none of its own script files ran by its frame
    report (a shell page such as the phone steps sends no ready signal; sandboxed it is opaque to the main frame).

  fresh-mac-panes.py judge <pane> <status.json> <frames.json>

status.json is the last answer of fresh-mac-panes.js `status <pane>` (the window's main frame). frames.json is the
app's own frame report (`qa frames`, App/WizardQAFrames.swift); an app build older than that hook has none, and then
a sandboxed pane's refusals and styles can't be seen: the ready signal still decides, and the detail says so.
Prints one line, "PASS <detail>" or "FAIL <detail>"; exit 0 either way (2 when an input can't be read).
"""
import json
import re
import sys
from urllib.parse import urlsplit

READY_LIMIT_MS = 20_000
# WebKit's default font when no stylesheet applies (computed font-family of an unstyled body).
UA_SERIF = re.compile(r'^\s*["\']?(times|times new roman|-webkit-standard|serif)["\']?\s*$', re.I)


def origin(url):
    try:
        u = urlsplit(url or '')
    except ValueError:
        return ''
    return f'{u.scheme}://{u.netloc}' if u.scheme in ('http', 'https') and u.netloc else ''


def path_dir(url):
    """The pane's own folder: /messenger/ for http://127.0.0.1:48023/messenger/index.html?x=1."""
    p = urlsplit(url or '').path or '/'
    return p if p.endswith('/') else p.rsplit('/', 1)[0] + '/'


def pane_reports(src, frames):
    """The frame reports of this pane's document, never the main frame: same origin, and its address or the address
    the frame was asked for inside the pane's folder (the check clears the reports before each pane)."""
    o, d = origin(src), path_dir(src)
    inside = lambda u: origin(u) == o and urlsplit(u).path.startswith(d)
    return [r for r in (frames or {}).get('reports') or [] if not r.get('mainFrame')
            and (inside(r.get('href') or '') or inside(r.get('frameURL') or ''))]


def scripts_ran(src, reports, opened_at):
    """When the pane's own script files ran, by its frame report (ms after the open), or None. A shell page such as the
    phone steps sends no ready signal of its own, and a sandboxed one is opaque to the main frame: what ran is seen
    inside the frame."""
    o = origin(src)
    ran = [s for r in reports for s in r.get('scripts') or [] if s.get('ran') and origin(s.get('src')) == o]
    if not ran:
        return None
    first = min(float(s.get('at') or 0) for s in ran)
    return max(0, first - float(opened_at)) if opened_at else 0


def own_refusals(src, violations):
    """CSP refusals of the pane's own origin (its own files): a blocked URL on that origin, or 'self'/'inline'
    style reports WebKit gives for its own address."""
    o = origin(src)
    seen, out = set(), []
    for v in violations or []:
        b = str(v.get('blocked') or '')
        if origin(b) == o and b not in seen:
            seen.add(b); out.append(f"{v.get('directive') or 'csp'} {b}")
    return out


def unstyled(font, links, sheets, src):
    o = origin(src)
    # A link the page switched off itself is not a stylesheet that failed: inside Wizard, core/app-client.js (swapKit)
    # disables an app's bundled copy of the kit (wizard-ui.css) for the shell's live one, and a disabled link has no
    # sheet and is not in document.styleSheets.
    own_links = [l for l in links or [] if origin(l.get('href')) == o and not l.get('disabled')]
    missing = [l['href'] for l in own_links if not l.get('loaded')]
    loaded = set(sheets or [])
    missing += [l['href'] for l in own_links if l.get('loaded') and sheets is not None and l['href'] not in loaded
                and l['href'] not in missing]
    why = []
    if font and UA_SERIF.match(font):
        why.append(f'body font is the browser default ({font})')
    if missing:
        why.append('its own stylesheet did not load: ' + ', '.join(sorted(set(missing))[:4]))
    return why


def judge(pane, status, frames):
    if not status or not status.get('found'):
        return 'FAIL', f"{pane}: the pane did not open in the window ({(status or {}).get('how') or (status or {}).get('why') or 'no frame'})"
    src = status.get('src') or status.get('href') or ''
    problems, notes = [], []
    reports = pane_reports(src, frames) if frames is not None else []
    last = reports[-1] if reports else None
    violations = [v for r in reports for v in r.get('violations') or []]
    refused = own_refusals(src, violations)
    if refused:
        problems.append('CSP refused its own files: ' + '; '.join(refused[:4]))
    if last is not None:
        why = unstyled(last.get('font'), last.get('links'), last.get('sheets'), src)
        if why:
            problems.append('unstyled: ' + '; '.join(why))
    elif status.get('sameOrigin'):
        why = unstyled(status.get('font'), status.get('links'), status.get('sheets'), src)
        if why:
            problems.append('unstyled: ' + '; '.join(why))
    if last is None:
        notes.append('no frame report from this app build (refusals and styles not seen inside the frame)'
                     if frames is None else 'the frame sent no report')
    ready, how = status.get('readyMs'), status.get('readyHow') or 'ready'
    if ready is None or ready > READY_LIMIT_MS:
        ran = scripts_ran(src, reports, status.get('openedAt'))
        if ran is not None and ran <= READY_LIMIT_MS:
            ready, how = ran, 'its own scripts ran, seen inside the frame'
    if ready is None or ready > READY_LIMIT_MS:
        problems.append(f"its scripts did not run within {READY_LIMIT_MS // 1000} s (no WizardApp ready signal after "
                        f"{round((status.get('ms') or 0) / 1000, 1)} s)")
    sandboxed = (f"the phone steps (a shell page) opened sandboxed ({status.get('sandbox')})"
                 if pane == 'phone' and status.get('sandbox') is not None else '')
    if sandboxed:
        notes.append(sandboxed)
    where = urlsplit(src).path or src
    if problems:
        return 'FAIL', f'{pane} ({where}): ' + '; '.join(problems + ([sandboxed] if sandboxed else []))
    font = (last or status).get('font') or '?'
    detail = f"{pane} ({where}): ready in {round(ready / 1000, 1)} s ({how}), font {font[:40]}"
    if refused == [] and last is not None:
        detail += ', no CSP refusal'
    if notes:
        detail += '; ' + '; '.join(notes)
    return 'PASS', detail


def load(path):
    if path in ('', '-'):
        return None
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return None


def main(argv):
    if len(argv) != 5 or argv[1] != 'judge':
        print(__doc__, file=sys.stderr)
        return 2
    try:
        status = load(argv[3]) or {}
        frames = load(argv[4])
    except (OSError, ValueError) as e:
        print(f'FAIL {argv[2]}: unreadable answer ({e})')
        return 2
    verdict, detail = judge(argv[2], status, frames)
    print(f'{verdict} {detail}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
