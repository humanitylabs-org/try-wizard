#!/usr/bin/env python3
"""Full or incremental WizardOS disk for Mac (os-image.yml, build-image.sh incremental).

A full build installs WizardOS from scratch in the build VM (os.sh, about 27 minutes). An incremental build starts from
the previous published disk and updates it to today's WizardOS the way a new Mac does at first setup
(provision-update.sh), which only fetches what changed.

  disk-plan.py plan --mode auto|full|incremental [--from-feed <key>] [--target <x.y.z>]
      Decides, and writes mode=, target=, base_inputs=, full_build_at=, chain=, from_feed=, from_disk=, from_release=
      to GITHUB_OUTPUT. auto takes the incremental path only when all hold:
        - a previous disk (os/latest.json, or --from-feed: a feed key under os/, os-beta/ or os-dryrun/) that names its
          WizardOS release and was built by this tool (its `build` record);
        - the guest base is the same: base-hash below equals the previous disk's build.baseInputs;
        - the chain is young: its last full build is under FULL_EVERY_DAYS (7) days old and fewer than MAX_CHAIN (14)
          incremental builds ago, so drift never piles up;
        - WizardOS stable (WIZARDOS_STABLE_URL) is readable and not older than the previous disk's release.
      `incremental` forces it (refused only without a previous disk, without a readable stable, or for a downgrade).
      --target (a promotion candidate, os-image.yml input `wizardos`): build for that WizardOS release instead of
      stable (refused when it is older than stable); a full build passes it to os.sh as WIZARD_RELEASE.
  disk-plan.py wait-store --target <x.y.z>
      Waits (STORE_WAIT seconds, default 20 min) until the stock app store carries exactly that release's default apps.
      The build VM updates from that store like every Mac; while it trails the release, the update reads back as
      `drift` and provision-update.sh refuses the disk. Fails, naming the apps, when the store doesn't get there.
  disk-plan.py base-hash
      SHA-256 of what a code-only guest update cannot change on a disk: next/guest/Dockerfile, every guest overlay file
      except the code-only update's (build-code-payload.py CODE), and the base step of build-image.sh.
  disk-plan.py inject-list
      The overlay files an incremental build puts into the previous disk (the code-only update's files).
  disk-plan.py fetch <feed key>
      Streams the archive parts of DOWNLOADS/<feed key> to stdout, checking each part's SHA-256 and the whole
      (EXPECT_VERSION: refuse if the feed moved to another disk since the plan).

Python 3.9 (the macOS runner's system python3), stdlib only.
"""
import argparse
import datetime
import hashlib
import importlib.util
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

GUEST = Path(__file__).resolve().parent
DOWNLOADS = os.environ.get("DOWNLOADS", "https://downloads.aiwizards.com").rstrip("/")
STABLE_URL = os.environ.get("WIZARDOS_STABLE_URL",
                            "https://raw.githubusercontent.com/humanitylabs-org/wizard-app-manager/main/releases/stable")
# The report the stock store's generator writes next to its apps (humanitylabs-org/wizard-app-store, branch stock).
STORE_URL = os.environ.get("WIZARD_STOCK_STORE_URL",
                           "https://raw.githubusercontent.com/humanitylabs-org/wizard-app-store/stock/stock-store.json")
STORE_WAIT = int(os.environ.get("STORE_WAIT", "1200"))
FULL_EVERY_DAYS = int(os.environ.get("FULL_EVERY_DAYS", "7"))
MAX_CHAIN = int(os.environ.get("MAX_CHAIN", "14"))
FEED_KEY = re.compile(r"(os|os-beta|os-dryrun)/[A-Za-z0-9._/-]+\.json")
BASE_BEGIN = 'echo "== 1. base image"'
BASE_END = 'if [ "$STEP" = all ] || [ "$STEP" = provision ]; then'


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def code_payload():
    spec = importlib.util.spec_from_file_location("build_code_payload", GUEST / "build-code-payload.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def inject_list():
    mod = code_payload()
    return sorted({m for rel in mod.CODE for m in mod.members(rel)})


def base_hash():
    code = set(inject_list())
    h = hashlib.sha256()
    overlay = GUEST / "overlay"
    files = [("Dockerfile", GUEST / "Dockerfile")]
    for p in sorted(overlay.rglob("*")):
        rel = str(p.relative_to(overlay))
        parts = set(p.relative_to(overlay).parts)
        if p.is_file() and rel not in code and not parts & {"__pycache__", "tests"} and p.suffix != ".pyc":
            files.append(("overlay/" + rel, p))
    for name, p in files:
        h.update(name.encode() + b"\0" + p.read_bytes() + b"\0")
    text = (GUEST / "build-image.sh").read_text()
    if BASE_BEGIN not in text or BASE_END not in text:
        raise SystemExit("build-image.sh: base step markers not found")
    h.update(b"build-image.sh base\0" + text.split(BASE_BEGIN, 1)[1].split(BASE_END, 1)[0].encode())
    return h.hexdigest()


def get(url, timeout=60):
    req = urllib.request.Request(f"{url}?v={os.environ.get('GITHUB_RUN_ID', 'local')}-{int(time.time())}",
                                 headers={"Cache-Control": "no-cache", "User-Agent": "wizard-disk-plan"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def vt(v):
    return tuple(int(x) for x in v.split("."))


def decide(mode, prev, stable, here_hash, today):
    """(mode, reasons) for the previous feed `prev` (None: none), WizardOS `stable` ('' unreadable)."""
    if mode == "full":
        return "full", ["asked for a full build"]
    hard, soft = [], []
    if not prev:
        hard.append("no previous disk")
    else:
        release = prev.get("wizardosRelease") or ""
        if not re.fullmatch(r"\d+\.\d+\.\d+", release):
            hard.append("the previous disk names no WizardOS release")
        if not re.fullmatch(r"\d+\.\d+\.\d+", stable or ""):
            hard.append("WizardOS stable is unreadable")
        elif release and re.fullmatch(r"\d+\.\d+\.\d+", release) and vt(stable) < vt(release):
            hard.append(f"WizardOS stable {stable} is older than the previous disk's {release}")
        b = prev.get("build") or {}
        if not b:
            soft.append("the previous disk has no build record (built before incremental builds)")
        else:
            if b.get("baseInputs") != here_hash:
                soft.append("the guest base changed since the previous disk (Dockerfile, overlay outside the "
                            "code-only update, or build-image.sh's base step)")
            try:
                age = (today - datetime.date.fromisoformat(b.get("fullBuildAt", ""))).days
            except ValueError:
                age = None
            if age is None or age >= FULL_EVERY_DAYS:
                soft.append(f"the last full build is {age if age is not None else '?'} days old "
                            f"(full every {FULL_EVERY_DAYS} days)")
            if int(b.get("chain", 0)) >= MAX_CHAIN:
                soft.append(f"{b.get('chain')} incremental builds since the last full one (max {MAX_CHAIN})")
    if hard:
        if mode == "incremental":
            raise SystemExit("::error::incremental build refused: " + "; ".join(hard))
        return "full", hard
    if soft and mode == "auto":
        return "full", soft
    return "incremental", (["forced, although: " + "; ".join(soft)] if soft else ["the guest base is unchanged"])


def plan(a):
    here = base_hash()
    key = a.from_feed or "os/latest.json"
    if not FEED_KEY.fullmatch(key) or ".." in key:
        raise SystemExit(f"::error::--from-feed must be a feed key under os/, os-beta/ or os-dryrun/: {key!r}")
    prev = None
    if a.mode != "full":
        try:
            prev = json.loads(get(f"{DOWNLOADS}/{key}"))
        except Exception as e:  # noqa: BLE001
            log(f"previous disk feed {key}: {e}")
    stable = ""
    try:
        stable = get(STABLE_URL).decode().strip()
    except Exception as e:  # noqa: BLE001
        log(f"WizardOS stable: {e}")
    target = "".join((a.target or "").split())
    if target:
        if not re.fullmatch(r"\d+\.\d+\.\d+", target):
            raise SystemExit(f"::error::--target must be a WizardOS release like 0.3.780: {target!r}")
        if not re.fullmatch(r"\d+\.\d+\.\d+", stable):
            raise SystemExit("::error::WizardOS stable is unreadable: cannot check the candidate's --target")
        if vt(target) < vt(stable):
            raise SystemExit(f"::error::--target {target} is older than WizardOS stable {stable}")
        print(f"Promotion candidate: building for WizardOS {target} (stable {stable})")
        stable = target
    today = datetime.datetime.now(datetime.timezone.utc).date()
    mode, why = decide(a.mode, prev, stable, here, today)
    b = (prev or {}).get("build") or {}
    out = {"mode": mode, "target": stable if re.fullmatch(r"\d+\.\d+\.\d+", stable) else "", "base_inputs": here,
           "full_build_at": today.isoformat() if mode == "full" else b.get("fullBuildAt") or today.isoformat(),
           "chain": "0" if mode == "full" else str(int(b.get("chain", 0)) + 1),
           "from_feed": key if mode == "incremental" else "",
           "from_disk": (prev or {}).get("version", "") if mode == "incremental" else "",
           "from_release": (prev or {}).get("wizardosRelease", "") if mode == "incremental" else ""}
    line = (f"Disk build: {mode} ({'; '.join(why)}). WizardOS stable {stable or '?'}"
            + (f", from disk {out['from_disk']} (WizardOS {out['from_release']}, {key})" if mode == "incremental" else ""))
    print(line)
    for f in (os.environ.get("GITHUB_STEP_SUMMARY"),):
        if f:
            with open(f, "a") as fh:
                fh.write(line + "\n")
    gh = os.environ.get("GITHUB_OUTPUT")
    if gh:
        with open(gh, "a") as fh:
            for k, v in out.items():
                fh.write(f"{k}={v}\n")
    else:
        print(json.dumps(out, indent=2))


def store_behind(release, store):
    """The release's default apps the stock store carries at another commit (the App Manager's read-back compares the
    same commits), as readable lines; [] when the store is the release's."""
    have = {a.get("id"): a.get("commit") for a in store.get("included") or []}
    return [f"{d['app']}: the store has {(have.get(d['app']) or 'nothing')[:12]}, the release {d['commit'][:12]}"
            for d in (release.get("default_apps") or {}).values()
            if d and d.get("app") and d.get("commit") and have.get(d["app"]) != d["commit"]]


def wait_store(target):
    if not re.fullmatch(r"\d+\.\d+\.\d+", target):
        raise SystemExit(f"::error::--target must be a WizardOS release like 0.3.780: {target!r}")
    end = time.time() + STORE_WAIT
    while True:
        try:
            release = json.loads(get(STABLE_URL.rsplit("/", 1)[0] + f"/{target}.json"))
            store = json.loads(get(STORE_URL))
            behind, carries = store_behind(release, store), (store.get("release") or {}).get("version") or "?"
        except (OSError, ValueError) as e:
            behind, carries = [f"unreadable: {e}"], "?"
        if not behind:
            print(f"The stock store carries WizardOS {target}'s apps (generated for {carries}).")
            return
        why = f"the stock store (generated for {carries}) is not WizardOS {target}'s: " + "; ".join(behind)
        if re.fullmatch(r"\d+\.\d+\.\d+", carries) and vt(carries) > vt(target):
            raise SystemExit(f"::error::{why}. It already moved to a newer release: build the disk for {carries}.")
        if time.time() >= end:
            raise SystemExit(f"::error::{why}. Run wizard-app-store's stock-store.yml, then this again.")
        log(why)
        time.sleep(20)


def fetch(feed_path):  # feed_path: a feed key
    """curl (the macOS system Python may not trust the CDN's certificates), each part checked before it is passed on."""
    import subprocess
    if not FEED_KEY.fullmatch(feed_path) or ".." in feed_path:
        raise SystemExit(f"not a feed key: {feed_path!r}")
    url = f"{DOWNLOADS}/{feed_path}"
    feed = json.loads(subprocess.run(["curl", "-fsSL", "--retry", "3", f"{url}?v={int(time.time())}"],
                                     capture_output=True, check=True).stdout)
    if os.environ.get("EXPECT_VERSION") and feed.get("version") != os.environ["EXPECT_VERSION"]:
        raise SystemExit(f"{feed_path} now serves {feed.get('version')}, planned {os.environ['EXPECT_VERSION']}")
    # Part URLs are relative to the channel (os/latest.json and os/rollback/latest-before-*.json alike).
    base = f"{DOWNLOADS}/{feed_path.split('/', 1)[0]}"
    rows = feed.get("parts") or [{"url": feed["url"], "bytes": feed["bytes"], "sha256": feed["sha256"]}]
    whole = hashlib.sha256()
    out = sys.stdout.buffer
    s, n = time.time(), 0
    for row in rows:
        if not re.fullmatch(r"[0-9.]+/wizard-os-[0-9.]+\.tar\.xz(\.part\d+)?", row["url"]):
            raise SystemExit(f"unexpected part URL {row['url']!r}")
        for attempt in range(4):
            h, buf = hashlib.sha256(), []
            c = subprocess.Popen(["curl", "-fsSL", "--retry", "3", f"{base}/{row['url']}"], stdout=subprocess.PIPE)
            for chunk in iter(lambda: c.stdout.read(8 << 20), b""):
                h.update(chunk)
                buf.append(chunk)
            got = sum(len(b) for b in buf)
            if c.wait() == 0 and got == row["bytes"] and h.hexdigest() == row["sha256"]:
                break
            log(f"{row['url']}: curl {c.returncode}, {got} bytes, sha256 {h.hexdigest()[:12]}: retrying")
            time.sleep(5 * (attempt + 1))
        else:
            raise SystemExit(f"could not download {row['url']} intact")
        for chunk in buf:   # only checked bytes reach the unpacker
            whole.update(chunk)
            out.write(chunk)
        n += got
    out.flush()
    if whole.hexdigest() != feed["sha256"]:
        raise SystemExit("the archive's SHA-256 differs from the feed")
    log(f"previous disk {feed.get('version')}: {n} bytes downloaded and checked in {int(time.time() - s)}s")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--mode", choices=("auto", "full", "incremental"), default="auto")
    p.add_argument("--from-feed", default="")
    p.add_argument("--target", default="", help="promotion candidate: the WizardOS release to build (default stable)")
    w = sub.add_parser("wait-store")
    w.add_argument("--target", required=True)
    sub.add_parser("base-hash")
    sub.add_parser("inject-list")
    f = sub.add_parser("fetch")
    f.add_argument("feed_key")
    a = ap.parse_args()
    if a.cmd == "plan":
        plan(a)
    elif a.cmd == "wait-store":
        wait_store(a.target)
    elif a.cmd == "base-hash":
        print(base_hash())
    elif a.cmd == "inject-list":
        print("\n".join(inject_list()))
    else:
        fetch(a.feed_key)


if __name__ == "__main__":
    main()
