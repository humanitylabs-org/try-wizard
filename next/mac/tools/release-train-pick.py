#!/usr/bin/env python3
"""Which Mac tester build the release train makes public now (wizard-os#720, run by .github/workflows/promote.yml).

The same rule as WizardOS For everyone (wizard-os tools/release_train.py promote-soaked) and the phone train
(wizard-ux tools/phone_release.py promote): the newest tester build (a GitHub prerelease "WizardOS <version> for Mac
(build <build>)") published SOAK_HOURS or more ago whose build is above the live public appcast's. Younger tester
builds wait their turn; older ones are skipped. No person approves it (Miguel, 21 Nov 2026); an open issue labelled
release-blocker in the org holds it (the workflow checks that).

    release-train-pick.py <releases.json> <live build>    # prints "version build" or nothing, and why on stderr

Early promotion (try-wizard#232): an admin's Run workflow may name one tester build. Then only that build is answered,
its age is ignored (no soak), and everything else still holds: it must be a tester prerelease whose build is above the
live public appcast's. A refusal exits 2 with a plain reason; the build that is already public exits 0 with nothing to
promote.

    release-train-pick.py <releases.json> <live build> <build>
"""
import json
import re
import sys
from datetime import datetime, timezone

SOAK_HOURS = 72
TITLE = re.compile(r'WizardOS (\d+\.\d+\.\d+) for Mac \(build ([1-9]\d*)\)')


def hours(item, now):
    when = item.get('published_at')
    if not when:
        return None
    return (now - datetime.fromisoformat(when.replace('Z', '+00:00'))).total_seconds() / 3600


def pick(releases, live, now, need=SOAK_HOURS):
    """((version, build) or None, a one-line reason)."""
    tester = []
    for r in releases:
        m = TITLE.fullmatch(r.get('name') or '')
        if not (m and r.get('prerelease') and not r.get('draft') and r.get('tag_name') == 'v' + m.group(1)):
            continue
        build = int(m.group(2))
        if build > live:
            tester.append((build, m.group(1), r))
    if not tester:
        return None, f'nothing to promote: no tester build above public build {live}'
    tester.sort(reverse=True)
    due = [t for t in tester if (hours(t[2], now) or 0) >= need]
    if not due:
        build, version, r = tester[-1]
        return None, f'WAITING: build {build} ({version}) is {hours(r, now) or 0:.1f}h old; tester builds are promoted at {need}h'
    build, version, r = due[0]
    return (version, build), f'build {build} ({version}) soaked {hours(r, now):.1f}h (>= {need}h)'


def tester_builds(releases):
    """{build: (version, release)} for every tester prerelease."""
    found = {}
    for r in releases:
        m = TITLE.fullmatch(r.get('name') or '')
        if m and r.get('prerelease') and not r.get('draft') and r.get('tag_name') == 'v' + m.group(1):
            found[int(m.group(2))] = (m.group(1), r)
    return found


def pick_build(releases, live, build, now):
    """An admin named one tester build (try-wizard#232): (found, refused, reason); the 72h soak is skipped."""
    if build == live:
        return None, False, f'build {build} is already the public feed: nothing to promote'
    if build < live:
        return None, True, f'refused: build {build} is not above public build {live}'
    tester = tester_builds(releases)
    if build not in tester:
        return None, True, (f'refused: build {build} is not a tester build (no published prerelease '
                            f'"WizardOS <version> for Mac (build {build})" tagged v<version>)')
    version, r = tester[build]
    age = hours(r, now)
    soak = 'soaked' if (age or 0) >= SOAK_HOURS else 'skipping the rest of the soak'
    return (version, build), False, f'build {build} ({version}) chosen by an admin, {age or 0:.1f}h old ({soak})'


def main(argv):
    pages = json.loads(open(argv[1]).read())
    releases = [r for page in pages for r in page] if pages and isinstance(pages[0], list) else pages
    chosen = argv[3].strip() if len(argv) > 3 else ''
    refused = False
    if chosen:
        if not re.fullmatch(r'[1-9]\d*', chosen):
            print(f'refused: "{chosen}" is not a build number (for example 339)', file=sys.stderr)
            sys.exit(2)
        found, refused, why = pick_build(releases, int(argv[2]), int(chosen), datetime.now(timezone.utc))
    else:
        found, why = pick(releases, int(argv[2]), datetime.now(timezone.utc))
    print(why, file=sys.stderr)
    if found:
        print(*found)
    if refused:
        sys.exit(2)


if __name__ == '__main__':
    main(sys.argv)
