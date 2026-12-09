#!/usr/bin/env python3
"""Open or update the one try-wizard bug for a failing daily Fresh Mac check (try-wizard#387).

    fresh-mac-file-bug.py <evidence dir> --repo <owner/repo> --build <label> --run-url <url> [--dry-run]

The daily run (.github/workflows/fresh-mac.yml, job file-bug) calls this only when the verdict is FAIL: a product
failure. BLOCKED (no brain key) and TEST-FAULT (the test itself could not drive a step) are never filed. One bug per
set of failing steps: the bug body carries a marker with that set, so the same failure on the next day adds a comment
to the open bug instead of opening another one; a different failure opens its own bug.
"""
import argparse
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

MARK = 'fresh-mac-daily'


def marker(steps):
    return f'<!-- {MARK} failed={",".join(sorted(steps))} -->'


def gh(*args, capture=True):
    cmd = [os.environ.get('FMC_GH', 'gh'), *args]
    return subprocess.run(cmd, check=True, text=True, capture_output=capture).stdout


def read(ev):
    res = json.loads((ev / 'results.json').read_text())
    log = (ev / 'fresh-mac-check.log').read_text(errors='replace') if (ev / 'fresh-mac-check.log').exists() else ''
    shots = sorted(p.name for p in ev.glob('*.png'))
    return res, log, shots


def details(res, log, shots, build, run_url):
    # Only the steps that really failed name the bug and its marker; steps that never ran after them don't.
    failed = res.get('product_failed') or [s.get('step') for s in res.get('steps', []) if s.get('verdict') == 'FAIL'] \
        or res.get('failed', [])
    rows = [s for s in res.get('steps', []) if s.get('step') in failed]
    lines = [f'The daily Fresh Mac check set up the newest tester build ({build}) like a new Mac on Thales and it '
             f'failed at: **{", ".join(failed)}** ({res.get("minutes")} min, started {res.get("start", "from zero")}).', '']
    for r in rows:
        lines.append(f'- **{r["step"]}**: {r.get("detail", "")}')
    fail_shots = [s for s in shots if any(w in s for w in ('failure', 'timeout', 'rollback'))] or shots[-2:]
    lines += ['', f'Run, with every step, screenshot and log in the `fresh-mac-check-evidence` artifact: {run_url}']
    if fail_shots:
        lines.append('Screenshots of the failure (in that artifact): ' + ', '.join(f'`{s}`' for s in fail_shots))
    tail = '\n'.join(log.splitlines()[-60:])
    if tail:
        lines += ['', '<details><summary>Last lines of the check log</summary>', '', '```', tail, '```', '</details>']
    return failed, '\n'.join(lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('evidence'); ap.add_argument('--repo', required=True); ap.add_argument('--build', default='tester build')
    ap.add_argument('--run-url', default=''); ap.add_argument('--dry-run', action='store_true')
    a = ap.parse_args()
    ev = Path(a.evidence)
    if not (ev / 'results.json').exists():
        # The check died before it wrote a verdict: the test broke, not the product (TEST-FAULT, never filed).
        print('no results.json in the evidence: the check itself stopped early (TEST-FAULT), nothing to file'); return 0
    res, log, shots = read(ev)
    if res.get('verdict') != 'FAIL':
        print(f'verdict {res.get("verdict")}: nothing to file (only a product FAIL is a bug)'); return 0
    failed, text = details(res, log, shots, a.build, a.run_url)
    mark = marker(failed)
    day = datetime.now(timezone.utc).strftime('%-d %b %Y')
    issues = json.loads(gh('issue', 'list', '--repo', a.repo, '--state', 'open', '--label', 'bug', '--limit', '500',
                           '--json', 'number,title,body'))
    same = [i for i in issues if mark in (i.get('body') or '')]
    if same:
        n = same[0]['number']
        body = f'Still failing on {day}.\n\n{text}'
        print(f'same failure is open as #{n}: adding a comment')
        if not a.dry_run:
            gh('issue', 'comment', str(n), '--repo', a.repo, '--body', body)
        return 0
    title = f'Fresh Mac (daily check): {", ".join(failed)} fails on a new Mac with the {a.build}'
    body = (f'{text}\n\n**What should happen:** a new Mac sets Wizard up end to end: every Fresh Mac check step passes '
            f'(next/mac/tools/FRESH-MAC.md).\n\n_Filed by the daily Fresh Mac check on {day}. The same failure on later '
            f'days is added here as a comment, not filed again (try-wizard#387)._\n\n{mark}')
    print(f'opening a bug: {title}')
    if not a.dry_run:
        print(gh('issue', 'create', '--repo', a.repo, '--label', 'bug', '--title', title, '--body', body).strip())
    return 0


if __name__ == '__main__':
    sys.exit(main())
