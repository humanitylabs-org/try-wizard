#!/usr/bin/env python3
"""Fresh Mac gate for a Mac release (try-wizard#425, release.yml job fresh-mac-gate).

James, 15 Dec 2026: "Brand new install that connects Claude needs to work." Once the Fresh Mac check (fresh-mac.yml,
fresh-mac-check.sh) has passed at least once, every real Mac release waits for it: the check sets up the release PR's
build on a fresh Mac (Thales) up to a reply in the first chat, and a run that does not pass blocks publish. Until the
check has ever passed it stays advisory (it could not pass yet: the release would never ship, try-wizard#387), so this
arms itself the first time it passes; nobody has to flip anything.

  fresh-mac-gate.py <release commit sha>

Env: GH_TOKEN (actions: write to start the check), GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT,
FRESH_MAC_GATE_WAIT (seconds, default 9000), FRESH_MAC_GATE_POLL (seconds, default 60), GITHUB_STEP_SUMMARY.
Exit 0: publish may go on (passed, or not armed yet). 1: blocked (the check did not pass, or no verdict in time).
"""
import json
import os
import subprocess
import sys
import time

WORKFLOW = "fresh-mac.yml"
REPO = os.environ.get("GITHUB_REPOSITORY", "humanitylabs-org/try-wizard")


def gh(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])}: {r.stderr.strip()[:300]}")
    return r.stdout


def say(line):
    print(line, flush=True)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write(line + "\n")


def runs(**filters):
    args = ["run", "list", "-R", REPO, "-w", WORKFLOW, "-L", "100",
            "--json", "databaseId,displayTitle,status,conclusion,url,createdAt"]
    for k, v in filters.items():
        args += [f"--{k}", v]
    return json.loads(gh(*args) or "[]")


def armed():
    """The Fresh Mac check has passed at least once (its run only ends success on PASS: fresh-mac.yml's check job exits
    with the script's code, 0 = PASS)."""
    return bool(runs(status="success", branch="main"))


def release_pr(sha):
    pulls = json.loads(gh("api", f"repos/{REPO}/commits/{sha}/pulls") or "[]")
    merged = [p for p in pulls if p.get("merged_at")]
    return (merged or pulls or [{}])[0].get("number")


def main(argv):
    sha = argv[1] if len(argv) > 1 else os.environ.get("GITHUB_SHA", "")
    if not armed():
        say("Fresh Mac gate: not armed yet. The Fresh Mac check has never passed, so it stays advisory for this release "
            "(it arms itself the first time it passes; try-wizard#425).")
        return 0
    pr = release_pr(sha)
    if not pr:
        say(f"::error::Fresh Mac gate: no pull request found for {sha}, so its build cannot be set up on a fresh Mac. "
            "Publish is blocked; release through a version PR.")
        return 1
    # A re-run keeps its run id, so the attempt is in the name too: an earlier attempt's check is never ours (#490).
    tag = f"release-{os.environ.get('GITHUB_RUN_ID', int(time.time()))}-{os.environ.get('GITHUB_RUN_ATTEMPT', '1')}"
    gh("workflow", "run", WORKFLOW, "-R", REPO, "--ref", "main", "-f", f"pr={pr}", "-f", f"request_id={tag}")
    say(f"Fresh Mac gate: started the Fresh Mac check on PR #{pr}'s build ({tag}); publish waits for it.")
    end = time.time() + int(os.environ.get("FRESH_MAC_GATE_WAIT", "9000"))
    poll = int(os.environ.get("FRESH_MAC_GATE_POLL", "60"))
    run = None
    while time.time() < end:
        mine = [r for r in runs(event="workflow_dispatch") if tag in (r.get("displayTitle") or "").split()]
        run = mine[0] if mine else None
        if run and run.get("status") == "completed":
            break
        time.sleep(poll)
    if not run or run.get("status") != "completed":
        say(f"::error::Fresh Mac gate: no verdict from the Fresh Mac check in time ({run['url'] if run else 'never started'}). "
            "Publish is blocked.")
        return 1
    if run.get("conclusion") == "success":
        say(f"Fresh Mac gate: PASS. A fresh Mac set up this build up to a reply in the first chat: {run['url']}")
        return 0
    say(f"::error::Fresh Mac gate: the Fresh Mac check did not pass ({run.get('conclusion')}): {run['url']}. "
        "Publish is blocked: see its VERDICT.md. A person can still release by hand with Run workflow and "
        "skip_fresh_mac.")
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except RuntimeError as error:
        say(f"::error::Fresh Mac gate could not read GitHub: {error}. Publish is blocked.")
        sys.exit(1)
