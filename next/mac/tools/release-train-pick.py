#!/usr/bin/env python3
"""Which Mac tester build the release train makes public now (wizard-os#720, run by .github/workflows/promote.yml).

The same rule as WizardOS For everyone (wizard-os tools/release_train.py promote-soaked) and the phone train
(wizard-ux tools/phone_release.py promote): the newest tester build (a GitHub prerelease "WizardOS <version> for Mac
(build <build>)") published SOAK_HOURS or more ago whose build is above the live public appcast's. Younger tester
builds wait their turn; older ones are skipped. No person approves it (Miguel, 21 Nov 2026); an open issue labelled
release-blocker in the org holds it (the workflow checks that).

Hotfix lane (Miguel's hotfix policy): a tester build is due after HOTFIX_HOURS instead of SOAK_HOURS when the commits
between the live public build's tag and its own tag include a merged PR that references (Refs/Fixes/Closes/Resolves in
the PR title, body or merged commit message, or GitHub's closing-issue link) an issue in this repository labelled
`hotfix`. Any GitHub API error fails closed: the build waits for the 72h rule.

Admin lane (try-wizard#232): `--build N` picks exactly that tester build now, skipping the soak; it must still be a
tester prerelease above the live build. promote.yml allows it only for a repository admin.

    release-train-pick.py <releases.json> <live build> [--hotfix-repo owner/repo] [--build N]
    # prints "version build" or nothing, and why on stderr; exits 2 when an explicit --build is refused
"""
import argparse
import json
import re
import subprocess
import sys
from datetime import datetime, timezone

SOAK_HOURS = 72
HOTFIX_HOURS = 24
HOTFIX_LABEL = 'hotfix'
TITLE = re.compile(r'WizardOS (\d+\.\d+\.\d+) for Mac \(build ([1-9]\d*)\)')
_REF = r'(?:(?:[\w.-]+/[\w.-]+)?#\d+|https://github\.com/[\w.-]+/[\w.-]+/issues/\d+)'
# "Refs #12", "Fixes humanitylabs-org/try-wizard#12, #13", "Closes https://github.com/<repo>/issues/12".
KEYWORD = re.compile(r'(?i)\b(?:refs?|fix(?:e[sd])?|close[sd]?|resolve[sd]?)\b:?\s+(' + _REF
                     + r'(?:\s*(?:,|and)?\s*' + _REF + r')*)')
ONE_REF = re.compile(r'(?:https://github\.com/([\w.-]+/[\w.-]+)/issues/|([\w.-]+/[\w.-]+)?#)(\d+)')


def hours(item, now):
    when = item.get('published_at')
    if not when:
        return None
    return (now - datetime.fromisoformat(when.replace('Z', '+00:00'))).total_seconds() / 3600


def tester_builds(releases):
    """[(build, version, release)] for every tester prerelease, newest first."""
    out = []
    for r in releases:
        m = TITLE.fullmatch(r.get('name') or '')
        if m and r.get('prerelease') and not r.get('draft') and r.get('tag_name') == 'v' + m.group(1):
            out.append((int(m.group(2)), m.group(1), r))
    return sorted(out, key=lambda t: t[0], reverse=True)


def version_of(releases, build):
    """The version of a published (tester or already public) release with this build, or None."""
    for r in releases:
        m = TITLE.fullmatch(r.get('name') or '')
        if m and not r.get('draft') and int(m.group(2)) == build and r.get('tag_name') == 'v' + m.group(1):
            return m.group(1)
    return None


def pick(releases, live, now, need=SOAK_HOURS, hotfix=None, fast=HOTFIX_HOURS):
    """((version, build) or None, a one-line reason).

    hotfix(version) -> (bool, reason) is asked only for builds younger than `need` and at least `fast` hours old,
    newest first; the newest due build wins, as before.
    """
    tester = [t for t in tester_builds(releases) if t[0] > live]
    if not tester:
        return None, f'nothing to promote: no tester build above public build {live}'
    notes = []
    for build, version, r in tester:
        age = hours(r, now) or 0
        if age >= need:
            return (version, build), ' '.join(notes + [f'build {build} ({version}) soaked {age:.1f}h (>= {need}h)'])
        if hotfix is not None and age >= fast:
            yes, why = hotfix(version)
            if yes:
                return (version, build), ' '.join(
                    notes + [f'HOTFIX: build {build} ({version}) soaked {age:.1f}h (>= {fast}h hotfix lane): {why}'])
            notes.append(f'build {build} is not a hotfix ({why});')
    build, version, r = tester[-1]
    lane = f'; hotfixes at {fast}h' if hotfix is not None else ''
    return None, ' '.join(notes + [f'WAITING: build {build} ({version}) is {hours(r, now) or 0:.1f}h old; '
                                   f'tester builds are promoted at {need}h{lane}'])


def pick_explicit(releases, live, build):
    """An admin's chosen build: ((version, build) or None, reason, refused)."""
    if build == live:
        return None, f'build {build} is already the public feed: nothing to promote', False
    if build < live:
        return None, f'REFUSED: build {build} is not above the public build {live}', True
    for b, version, _ in tester_builds(releases):
        if b == build:
            return (version, build), f'build {build} ({version}) chosen by an admin (skipped the {SOAK_HOURS}h soak)', False
    return None, f'REFUSED: build {build} is not a tester prerelease "WizardOS <version> for Mac (build {build})"', True


# ---- Hotfix detection over the GitHub API (gh CLI) ----------------------------------------------------------------

def gh_api(*args):
    done = subprocess.run(['gh', 'api', *args], capture_output=True, text=True, timeout=60)
    if done.returncode != 0:
        raise RuntimeError(f'gh api {args[0]} failed: {done.stderr.strip()[:200]}')
    return json.loads(done.stdout)


CLOSING = '''query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) {
    closingIssuesReferences(first: 50) { nodes { number repository { nameWithOwner } } } } } }'''


def issue_refs(text, repo):
    """Issue numbers in `repo` that `text` references with Refs/Fixes/Closes/Resolves."""
    found = set()
    for group in KEYWORD.findall(text or ''):
        for url_repo, short_repo, number in ONE_REF.findall(group):
            if (url_repo or short_repo or repo).lower() == repo.lower():
                found.add(int(number))
    return found


def hotfix_in_range(repo, base_tag, head_tag, api=gh_api):
    """(bool, reason): does base_tag...head_tag include a merged PR referencing an issue labelled hotfix?

    Raises on any API error or unexpected answer; the caller fails closed.
    """
    owner, name = repo.split('/')
    cmp = api(f'repos/{repo}/compare/{base_tag}...{head_tag}?per_page=100')
    if cmp.get('status') not in ('ahead', 'diverged'):
        raise RuntimeError(f'{head_tag} is {cmp.get("status")} of {base_tag}')
    commits = cmp.get('commits') or []
    if cmp.get('total_commits') != len(commits):
        raise RuntimeError(f'{cmp.get("total_commits")} commits between {base_tag} and {head_tag}; read {len(commits)}')
    prs = {}
    for c in commits:
        refs = issue_refs(c.get('commit', {}).get('message', ''), repo)
        pulls = api(f'repos/{repo}/commits/{c["sha"]}/pulls')
        if not isinstance(pulls, list):
            raise RuntimeError(f'unexpected answer for the PRs of {c["sha"]}')
        for p in pulls:
            if p.get('merged_at') and (p.get('base', {}).get('repo', {}).get('full_name') or repo).lower() == repo.lower():
                entry = prs.setdefault(p['number'], {'title': p.get('title', ''), 'body': p.get('body') or '', 'refs': set()})
                entry['refs'] |= refs
    labelled = {}
    for number, p in sorted(prs.items()):
        refs = p['refs'] | issue_refs(p['title'], repo) | issue_refs(p['body'], repo)
        data = api('graphql', '-f', f'query={CLOSING}', '-f', f'owner={owner}', '-f', f'name={name}', '-F', f'number={number}')
        nodes = data['data']['repository']['pullRequest']['closingIssuesReferences']['nodes']
        refs |= {n['number'] for n in nodes if n['repository']['nameWithOwner'].lower() == repo.lower()}
        for issue in sorted(refs):
            if issue not in labelled:
                got = api(f'repos/{repo}/issues/{issue}')
                labelled[issue] = (not got.get('pull_request')
                                   and HOTFIX_LABEL in {label['name'] for label in got['labels']})
            if labelled[issue]:
                return True, f'PR #{number} references hotfix issue #{issue} ({base_tag}...{head_tag})'
    return False, f'{len(prs)} merged PR(s) in {base_tag}...{head_tag}, none references an issue labelled {HOTFIX_LABEL}'


def hotfix_checker(repo, releases, live, api=gh_api):
    """hotfix(version) for pick(); every failure answers False (the 72h rule)."""
    live_version = version_of(releases, live)

    def check(version):
        if not live_version:
            return False, f'hotfix check skipped: no release names the public build {live}'
        try:
            return hotfix_in_range(repo, f'v{live_version}', f'v{version}', api)
        except Exception as e:  # fail closed: an unreadable answer is not a hotfix
            return False, f'hotfix check failed, {SOAK_HOURS}h rule applies: {e}'
    return check


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('releases')
    ap.add_argument('live', type=int)
    ap.add_argument('--hotfix-repo', default='')
    ap.add_argument('--build', default='')
    a = ap.parse_args(argv[1:])
    pages = json.loads(open(a.releases).read())
    releases = [r for page in pages for r in page] if pages and isinstance(pages[0], list) else pages
    if a.build:
        if not re.fullmatch(r'[1-9]\d*', a.build):
            print(f'REFUSED: bad build number {a.build!r}', file=sys.stderr)
            return 2
        found, why, refused = pick_explicit(releases, a.live, int(a.build))
        print(why, file=sys.stderr)
        if refused:
            return 2
    else:
        hotfix = hotfix_checker(a.hotfix_repo, releases, a.live) if a.hotfix_repo else None
        found, why = pick(releases, a.live, datetime.now(timezone.utc), hotfix=hotfix)
        print(why, file=sys.stderr)
    if found:
        print(*found)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
