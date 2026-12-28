#!/usr/bin/env python3
"""Publish a WizardOS disk for Mac to downloads.aiwizards.com, and promote it (try-wizard#266).

  os-feed.py publish <feed dir> [--channel os-beta|os-dryrun] [--public auto|off] [--public-build <build>]
      <feed dir> is split-release.sh's output: latest.json + the archive parts it names (URLs "<version>/<file>").
      Uploads every part to <channel>/<version>/ (immutable: the same bytes are skipped, different bytes fail), reads
      each one back through the public domain and checks its SHA-256, then writes <channel>/latest.json last.
      Refuses a version that is not above the public os/latest.json. Parts go up PARALLEL (default 4) at a time.
      --public auto (os-beta only): a promotion disk, one whose wizardosRelease is WizardOS For everyone today
      (releases/stable, STABLE_URL; unreadable = a tester disk), goes to os/<version>/ in the same upload and, when
      --public-build names the live Mac app build (the workflow leaves it empty while a release-blocker is open),
      os/latest.json switches right away (the promote rules below, without copying or reading the parts back again).
      A tester disk (any other release) goes to os-beta/ only. Off: os-beta only.
      --candidate (os-beta only; os-image.yml input `wizardos`): a PROMOTION CANDIDATE, built for the WizardOS release
      about to go For everyone BEFORE releases/stable moves (its wizardosRelease must be above stable). Its parts go
      to os-beta/ and os/<version>/, then os-beta/latest.json and os/candidate.json; os/latest.json stays until
      stable reaches that release, when `promote` switches it (release-promote fires repository_dispatch
      wizardos-stable-moved; the 6-hourly train is the backstop). So a fresh Mac never lands on an older disk than
      For everyone and never needs a WizardOS update at first setup (Miguel, 11 Dec 2026).

  os-feed.py plan --event <github event> [--schedule <cron>] --nightly <cron> [--version <x.y.z|next>]
                  [--wizardos <x.y.z>] [--dispatch <repository_dispatch type> --release <client_payload.release>]
      Which disk this run builds (try-wizard#338), written as version=<x.y.z or empty> to GITHUB_OUTPUT. The nightly
      schedule and a manual `next` take the next free version: one above os/ and os-beta/latest.json, skipping any
      version already published on os/, os-beta/ or os-dryrun/. A typed version must be 0.6.0+ and unpublished.
      The 6-hourly train also builds one when WizardOS releases/stable (its public mirror, WIZARDOS_STABLE_URL) is
      above the wizardosRelease of both os/ and os-beta/latest.json: a new Mac gets the current WizardOS and its
      first-setup update has next to nothing to do. An empty manual run builds nothing.
      --wizardos: build a promotion candidate for that WizardOS release (needs a version; the release must be in the
      public mirror and not older than stable); written as wizardos=<x.y.z> to GITHUB_OUTPUT. While a fresh candidate
      above stable is staged (os/candidate.json, under CANDIDATE_HOURS old), scheduled runs build no disk: a nightly
      disk from the older stable would take os/ past the candidate's disk version and strand it.
      --dispatch wizardos-testers-cut (wizard-os release_train after every For testers cut; Miguel, 29 Dec 2026: a
      fresh install must never need a WizardOS update right after launch): builds disk `next` for the NEWEST For
      testers release, read at plan time (the public mirror's releases/latest, WIZARDOS_LATEST_URL, or the dispatched
      --release when the cached pointer still names an older one and that release is already public), exactly like a
      manual `-f version=next -f wizardos=<it>` (wizardos=<it> in GITHUB_OUTPUT, staged as a promotion candidate). It
      builds nothing when os-beta/latest.json already carries that release or a newer one. --release is untrusted
      (a dispatch payload): only a plain x.y.z is used, anything else is ignored and never echoed.
      --testers-cut true (os-image.yml input testers_cut, version next): the same plan in a manual run, with --wizardos
      as the hint instead of --release. The Thales runner takes push, workflow_dispatch and schedule jobs only, so the
      repository_dispatch run builds nothing itself: it relays to this run, which decides again when it starts.

  os-feed.py promote --public-build <build of the live mac/appcast.xml> [--expect-stable <x.y.z>]
      The release train for the disk, like mac/: takes os-beta/latest.json (or the staged os/candidate.json, whichever
      is the newest disk carrying WizardOS For everyone) when its version is above os/latest.json and
      the public Mac app already accepts it (the feed's minAppBuild <= --public-build; older apps refuse a disk newer
      than 0.4.0). Copies the parts to os/<version>/ (server side), checks them through the public domain, keeps the
      feed it replaces as os/rollback/latest-before-<version>.json (put it back to undo), then writes os/latest.json
      last. Nothing due: says why and exits 0. --expect-stable (repository_dispatch wizardos-stable-moved): first wait
      up to STABLE_WAIT seconds for the public stable pointer to show that release (raw.githubusercontent caches ~5 min).

Environment: DOWNLOADS (https://downloads.aiwizards.com), BUCKET (aiwizards-downloads), CLOUDFLARE_ACCOUNT_ID and the
temporary R2 S3 credentials (AWS_*) of environment mac-publish, used through the runner's `aws` CLI. ENDPOINT overrides
the S3 endpoint (tests). Prints no secrets.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

DOWNLOADS = os.environ.get("DOWNLOADS", "https://downloads.aiwizards.com").rstrip("/")
BUCKET = os.environ.get("BUCKET", "aiwizards-downloads")
IMMUTABLE = "public, max-age=2592000, immutable"
CHANNELS = ("os-beta", "os-dryrun")
# WizardOS releases/stable, mirrored publicly (os.sh's RELEASE_BASE): the release a fresh os.sh install gets today.
STABLE_URL = os.environ.get("WIZARDOS_STABLE_URL",
                            "https://raw.githubusercontent.com/humanitylabs-org/wizard-app-manager/main/releases/stable")
SUMMARY = os.environ.get("GITHUB_STEP_SUMMARY")
# The first Mac app whose bundled guest update installs on a 0.6.0+ disk (try-wizard#295). Mac app 354 accepts the
# disk, but its guest update rolls back there and setup never finishes, so os/ waits for this build to be public
# even when a feed names an older minAppBuild (0.6.0 was published with 354).
SETUP_APP_BUILD = 355
# Parts uploaded (and read back) at once. One part is one put-object of up to 240 MiB; one slow request no longer
# holds up the other parts (the 0.6.10 publish spent 7 of its 13 minutes on one part).
PARALLEL = max(1, int(os.environ.get("PARALLEL", "4")))
# A staged promotion candidate (os/candidate.json) older than this no longer holds the scheduled builds: its promotion
# was dropped or never came.
CANDIDATE_HOURS = float(os.environ.get("CANDIDATE_HOURS", "48"))
CANDIDATE = "os/candidate.json"
# WizardOS releases/latest (For testers), in the same public mirror as releases/stable.
LATEST_URL = os.environ.get("WIZARDOS_LATEST_URL", STABLE_URL.rsplit("/", 1)[0] + "/latest")
# repository_dispatch from wizard-os release_train.py after every For testers cut (client_payload.release).
TESTERS_CUT = "wizardos-testers-cut"
# promote --expect-stable: how long to wait for the public stable pointer to show the promoted release.
STABLE_WAIT = int(os.environ.get("STABLE_WAIT", "600"))


class Refused(Exception):
    pass


def say(line: str) -> None:
    print(line, flush=True)
    if SUMMARY:
        with open(SUMMARY, "a") as f:
            f.write(line + "\n")


def version_tuple(v) -> tuple:
    if not isinstance(v, str) or not re.fullmatch(r"\d+\.\d+\.\d+", v):
        raise Refused(f"not a disk version: {v!r}")
    return tuple(int(x) for x in v.split("."))


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(8 << 20), b""):
            h.update(b)
    return h.hexdigest()


_n = 0
_lock = threading.Lock()


def fetch(key: str, out: Path, url: str = "") -> int:
    """GET DOWNLOADS/key (or url) past any cache; returns the HTTP status (0 when unreachable)."""
    global _n
    with _lock:
        _n += 1
        tag = f"{os.environ.get('GITHUB_RUN_ID', 'local')}-{os.getpid()}-{_n}-{int(time.time())}"
    r = subprocess.run(["curl", "-sS", "-L", "--retry", "3", "-o", str(out), "-w", "%{http_code}",
                        f"{url or DOWNLOADS + '/' + key}?v={tag}"], capture_output=True, text=True)
    try:
        return int(r.stdout.strip() or 0)
    except ValueError:
        return 0


def fetch_json(key: str, tmp: Path):
    out = tmp / (key.replace("/", "_") + ".fetched")
    code = fetch(key, out)
    if code == 404:
        return None, None
    if code != 200:
        raise Refused(f"could not read {DOWNLOADS}/{key} (HTTP {code})")
    raw = out.read_bytes()
    try:
        return json.loads(raw), raw
    except ValueError as e:
        raise Refused(f"{key} is not JSON ({e})")


class S3:
    def __init__(self, tmp: Path):
        account = os.environ.get("CLOUDFLARE_ACCOUNT_ID", "")
        self.endpoint = os.environ.get("ENDPOINT") or (f"https://{account}.r2.cloudflarestorage.com" if account else "")
        if not self.endpoint:
            raise Refused("CLOUDFLARE_ACCOUNT_ID is not set")
        self.err = tmp / f"s3-{threading.get_ident()}.err"

    def run(self, *args: str, what: str) -> dict:
        r = subprocess.run(["aws", "--endpoint-url", self.endpoint, "--output", "json", "s3api", *args],
                           capture_output=True, text=True)
        if r.returncode != 0:
            self.refuse(what, r.stderr)
        return json.loads(r.stdout or "{}")

    def refuse(self, what: str, stderr: str):
        self.err.write_text(stderr)
        msg = " ".join(stderr.split())[:400]
        if re.search(r"ExpiredToken|expired|InvalidAccessKeyId|InvalidToken|SignatureDoesNotMatch|Unauthorized|"
                     r"AccessDenied|Forbidden|\(403\)", stderr, re.I):
            raise Refused(f"{what}: the R2 temporary credentials in mac-publish expired or were revoked, or do not "
                          f"cover this prefix. Mint new ones covering os/, os-beta/ and os-dryrun/. ({msg})")
        raise Refused(f"{what} failed: {msg}")

    def head(self, key: str):
        r = subprocess.run(["aws", "--endpoint-url", self.endpoint, "--output", "json", "s3api", "head-object",
                            "--bucket", BUCKET, "--key", key], capture_output=True, text=True)
        if r.returncode == 0:
            return json.loads(r.stdout or "{}")
        if re.search(r"\b404\b|Not Found|NoSuchKey", r.stderr):
            return None
        self.refuse(f"checking {key}", r.stderr)

    def put(self, key: str, body: Path, content_type: str, cache: str, digest: str) -> None:
        self.run("put-object", "--bucket", BUCKET, "--key", key, "--body", str(body), "--content-type", content_type,
                 "--cache-control", cache, "--metadata", f"sha256={digest}", what=f"uploading {key}")

    def copy(self, src: str, key: str, digest: str) -> None:
        self.run("copy-object", "--bucket", BUCKET, "--key", key, "--copy-source", f"{BUCKET}/{src}",
                 "--metadata-directive", "REPLACE", "--content-type", "application/octet-stream",
                 "--cache-control", IMMUTABLE, "--metadata", f"sha256={digest}", what=f"copying {src} to {key}")


def same_object(head, size: int, digest: str) -> bool:
    """An existing versioned object: the same bytes are fine, anything else is refused (never overwrite)."""
    meta = {k.lower(): v for k, v in (head.get("Metadata") or {}).items()}
    return int(head.get("ContentLength", -1)) == size and meta.get("sha256") == digest


def check_public(key: str, size: int, digest: str, tmp: Path) -> None:
    out = tmp / ("readback-" + key.replace("/", "_"))
    code = fetch(key, out)
    if code != 200:
        raise Refused(f"{DOWNLOADS}/{key} answers HTTP {code} after the upload")
    if out.stat().st_size != size or sha256(out) != digest:
        raise Refused(f"{DOWNLOADS}/{key} does not read back byte for byte")
    out.unlink()


def parts_of(feed: dict, version: str) -> list:
    rows = feed.get("parts") or ([{"url": feed["url"], "bytes": feed["bytes"], "sha256": feed["sha256"]}]
                                 if feed.get("url") else [])
    if not rows:
        raise Refused("the feed names no archive")
    for row in rows:
        url = row.get("url", "")
        if not re.fullmatch(re.escape(version) + r"/wizard-os-" + re.escape(version) + r"\.tar\.xz(\.part\d+)?", url):
            raise Refused(f"part URL {url!r} must be relative: {version}/wizard-os-{version}.tar.xz[.partNN]")
        if not re.fullmatch(r"[0-9a-f]{64}", str(row.get("sha256", ""))) or not isinstance(row.get("bytes"), int):
            raise Refused(f"part {url} has no sha256/bytes")
    return rows


def check_feed(feed: dict) -> str:
    version = feed.get("version")
    if version_tuple(version) < (0, 6, 0):
        raise Refused(f"disk {version} is below 0.6.0: the Mac app treats 0.3.0/0.4.0 as the October disks")
    if not isinstance(feed.get("minAppBuild"), int) or feed["minAppBuild"] < 1:
        raise Refused("the feed has no minAppBuild (the first Mac app build that accepts this disk)")
    return version


def read_stable(tmp: Path) -> str:
    """WizardOS For everyone today (releases/stable); '' when unreadable."""
    out = tmp / "wizardos-stable-now"
    code = fetch("", out, url=STABLE_URL)
    stable = out.read_text().strip() if code == 200 else ""
    return stable if re.fullmatch(r"\d+\.\d+\.\d+", stable) else ""


def carries_stable(feed: dict, tmp: Path) -> bool:
    """A promotion disk: its WizardOS release is releases/stable. Fails closed (unreadable = a tester disk)."""
    stable, release = read_stable(tmp), feed.get("wizardosRelease") or ""
    on = bool(stable) and release == stable
    say(f"Disk {feed.get('version')} carries WizardOS {release or '?'}; For everyone is {stable or 'unreadable'}: "
        f"{'a promotion disk' if on else 'a tester disk'}.")
    return on


def upload_part(s3: S3, feed_dir: Path, row: dict, key: str, tmp: Path) -> None:
    local = feed_dir / row["url"].split("/", 1)[1]
    head = s3.head(key)
    if head is not None:
        if not same_object(head, row["bytes"], row["sha256"]):
            raise Refused(f"{key} already holds other bytes: published versions are immutable, pick a new version")
        say(f"{key}: already published with the same bytes")
    else:
        s3.put(key, local, "application/octet-stream", IMMUTABLE, row["sha256"])
    check_public(key, row["bytes"], row["sha256"], tmp)
    say(f"Published {DOWNLOADS}/{key} ({row['bytes']} bytes, sha256 checked)")


def publish(feed_dir: Path, channel: str, tmp: Path, public: str = "off", public_build=None,
            candidate: bool = False) -> None:
    if channel not in CHANNELS:
        raise Refused(f"channel must be one of {', '.join(CHANNELS)}")
    feed_path = feed_dir / "latest.json"
    feed = json.loads(feed_path.read_text())
    version = check_feed(feed)
    rows = parts_of(feed, version)
    live, _ = fetch_json("os/latest.json", tmp)
    if live and version_tuple(version) <= version_tuple(live.get("version")):
        raise Refused(f"disk {version} is not above the public os/latest.json ({live.get('version')}): pick a new version")
    for row in rows:
        local = feed_dir / row["url"].split("/", 1)[1]
        if not local.is_file() or local.stat().st_size != row["bytes"] or sha256(local) != row["sha256"]:
            raise Refused(f"{local} does not match latest.json")
    staged = False
    if candidate:
        stable, release = read_stable(tmp), feed.get("wizardosRelease") or ""
        if not stable:
            raise Refused(f"WizardOS stable is unreadable ({STABLE_URL}): cannot tell whether disk {version} "
                          f"(WizardOS {release or '?'}) is a promotion candidate")
        if not re.fullmatch(r"\d+\.\d+\.\d+", release) or version_tuple(release) < version_tuple(stable):
            raise Refused(f"candidate disk {version} carries WizardOS {release or '?'}, older than For everyone "
                          f"({stable}): build it from a newer release")
        staged = channel == "os-beta" and release != stable
        if release == stable:
            say(f"Candidate disk {version} carries WizardOS {release}, already For everyone: a promotion disk.")
        elif not staged:
            say(f"Dry run: candidate disk {version} (WizardOS {release}) would be staged on os/; {channel}/ only.")
    # Straight to os/ too (no promote copy) only for a promotion disk on the real channel.
    direct = not staged and public == "auto" and channel == "os-beta" and carries_stable(feed, tmp)
    channels = [channel] + (["os"] if direct or staged else [])
    s3 = S3(tmp)
    jobs = [(row, f"{c}/{row['url']}") for row in rows for c in channels]
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=PARALLEL) as pool:
        for f in [pool.submit(upload_part, s3, feed_dir, row, key, tmp) for row, key in jobs]:
            f.result()   # the first refusal stops the publish before any latest.json is written
    say(f"Uploaded and read back {len(jobs)} objects ({', '.join(c + '/' for c in channels)}) in "
        f"{int(time.time() - t0)}s, {PARALLEL} at a time")
    key = f"{channel}/latest.json"
    s3.put(key, feed_path, "application/json", "no-store", sha256(feed_path))
    check_public(key, feed_path.stat().st_size, sha256(feed_path), tmp)
    say(f"Published {DOWNLOADS}/{key}: WizardOS disk {version} for Mac (needs Mac app build {feed['minAppBuild']}+)")
    if staged:
        s3.put(CANDIDATE, feed_path, "application/json", "no-store", sha256(feed_path))
        check_public(CANDIDATE, feed_path.stat().st_size, sha256(feed_path), tmp)
        say(f"STAGED: disk {version} for WizardOS {feed['wizardosRelease']} is in os/{version}/ and {DOWNLOADS}/"
            f"{CANDIDATE}; os/latest.json stays until For everyone reaches {feed['wizardosRelease']}, then `promote` "
            f"switches it (release-promote notifies this workflow; the 6-hourly train is the backstop).")
        return
    if not direct:
        return
    if public_build is None:
        say(f"HELD: disk {version} is in os/{version}/ too, but os/latest.json stays (a release-blocker is open or the "
            f"public Mac app build is unknown). The release train promotes it without a copy once it is due.")
        return
    promote(public_build, tmp, verified={f"os/{row['url']}" for row in rows})


def wait_for_stable(want: str, tmp: Path) -> None:
    """repository_dispatch wizardos-stable-moved: the public stable pointer (raw.githubusercontent, cached ~5 min)
    may still name the old release for a few minutes after the promotion merged. Wait for <want>, then go on either
    way (promote itself reads stable again and fails closed)."""
    version_tuple(want)
    end = time.time() + STABLE_WAIT
    while True:
        now = read_stable(tmp)
        if now and version_tuple(now) >= version_tuple(want):
            say(f"WizardOS For everyone reads {now} (expected {want}).")
            return
        if time.time() >= end:
            say(f"WizardOS For everyone still reads {now or 'unreadable'} after {STABLE_WAIT}s (expected {want}).")
            return
        time.sleep(20)


def candidate_feed(tmp: Path, live_version: str):
    """The staged promotion candidate (os/candidate.json) when it is a newer disk than os/; (None, None) otherwise."""
    try:
        feed, raw = fetch_json(CANDIDATE, tmp)
        if feed is None or version_tuple(check_feed(feed)) <= version_tuple(live_version):
            return None, None
        return feed, raw
    except Refused as e:
        say(f"Ignoring {CANDIDATE}: {e}")
        return None, None


def promote(public_build: int, tmp: Path, verified=frozenset(), expect_stable: str = "") -> bool:
    if expect_stable:
        wait_for_stable(expect_stable, tmp)
    live, _ = fetch_json("os/latest.json", tmp)
    live_version = (live or {}).get("version", "0.0.0")
    beta, beta_raw = fetch_json("os-beta/latest.json", tmp)
    cand, cand_raw = candidate_feed(tmp, live_version)
    if beta is None and cand is None:
        say("No os-beta/latest.json: nothing to promote.")
        return False
    # The newest disk that carries WizardOS For everyone: os-beta/latest.json, or the staged candidate (a nightly
    # tester disk may have replaced os-beta/latest.json since the candidate was staged).
    rows_ = [(f, r, k) for f, r, k in ((beta, beta_raw, "os-beta"), (cand, cand_raw, "candidate")) if f is not None]
    for f, _r, _k in rows_:
        check_feed(f)
    rows_.sort(key=lambda x: version_tuple(x[0]["version"]), reverse=True)
    newer = [x for x in rows_ if version_tuple(x[0]["version"]) > version_tuple(live_version)]
    if not newer:
        say(f"os/latest.json already serves {live_version} (tester disk {rows_[0][0]['version']}): nothing to promote.")
        return False
    # os/ serves WizardOS For everyone only: a disk carrying another release (a testers cut) stays on os-beta/.
    pick = next((x for x in newer if carries_stable(x[0], tmp)), None)
    if pick is None:
        say(f"HELD: disk {newer[0][0]['version']} is not a promotion disk; os/latest.json stays {live_version}.")
        return False
    beta, beta_raw, source = pick
    version = beta["version"]
    if source == "candidate":
        say(f"Promoting the staged candidate disk {version} (WizardOS {beta.get('wizardosRelease')}).")
    needs = max(beta["minAppBuild"], SETUP_APP_BUILD)
    if needs > public_build:
        say(f"HELD: tester disk {version} needs Mac app build {needs}+, the public app is build "
            f"{public_build}. It is promoted on the first run after that build is public.")
        return False
    rows = parts_of(beta, version)
    s3 = S3(tmp)
    for row in rows:
        src, key = f"os-beta/{row['url']}", f"os/{row['url']}"   # a staged candidate is already in os/
        head = s3.head(key)
        if head is not None:
            if not same_object(head, row["bytes"], row["sha256"]):
                raise Refused(f"{key} already holds other bytes: published versions are immutable")
        else:
            src_head = s3.head(src)
            if src_head is None or not same_object(src_head, row["bytes"], row["sha256"]):
                raise Refused(f"{src} is missing or differs from os-beta/latest.json")
            s3.copy(src, key, row["sha256"])
        if key not in verified:   # the direct publish has just read it back
            check_public(key, row["bytes"], row["sha256"], tmp)
        say(f"Published {DOWNLOADS}/{key} (sha256 checked)")
    if live is not None:
        _, live_raw = fetch_json("os/latest.json", tmp)
        keep = tmp / "previous.json"
        keep.write_bytes(live_raw)
        s3.put(f"os/rollback/latest-before-{version}.json", keep, "application/json", "no-store", sha256(keep))
        say(f"Kept the replaced feed ({live_version}) as os/rollback/latest-before-{version}.json: put it back as "
            f"os/latest.json to undo.")
    new = tmp / "latest.json"
    new.write_bytes(beta_raw)
    s3.put("os/latest.json", new, "application/json", "no-store", sha256(new))
    check_public("os/latest.json", new.stat().st_size, sha256(new), tmp)
    say(f"Promoted WizardOS disk {version} for Mac: {DOWNLOADS}/os/latest.json (every fresh Mac install gets it).")
    return True


def published(version: str) -> list:
    """The channels that already hold disk <version> (any archive part or the single-file archive)."""
    held = []
    for channel in ("os",) + CHANNELS:
        for name in (f"wizard-os-{version}.tar.xz.part00", f"wizard-os-{version}.tar.xz"):
            r = subprocess.run(["curl", "-sS", "-o", "/dev/null", "-I", "-w", "%{http_code}",
                                f"{DOWNLOADS}/{channel}/{version}/{name}?v={os.environ.get('GITHUB_RUN_ID', 'local')}"],
                               capture_output=True, text=True)
            code = r.stdout.strip()
            if code == "200":
                held.append(channel)
                break
            if code not in ("404", "403"):
                raise Refused(f"could not tell whether {channel}/{version}/ is published (HTTP {code or 'none'})")
    return held


def next_version(tmp: Path) -> str:
    """One above the public, the tester and a staged candidate disk (never below 0.6.0), skipping any version used on os/,
    os-beta/ or os-dryrun/ (dry runs try any number, so they never set the next one)."""
    top = (0, 6, 0)
    for key in ("os/latest.json", "os-beta/latest.json", CANDIDATE):
        feed, _ = fetch_json(key, tmp)
        try:
            top = max(top, version_tuple((feed or {}).get("version", "0.0.0")))
        except Refused:
            pass
    major, minor, patch = top
    for _ in range(100):
        patch += 1
        version = f"{major}.{minor}.{patch}"
        if not published(version):
            return version
    raise Refused(f"no free disk version above {'.'.join(map(str, top))}")


def staged_candidate(tmp: Path):
    """(candidate release, disk version) when a promotion candidate above WizardOS stable is staged in os/ and is
    younger than CANDIDATE_HOURS; None otherwise (none, promoted, stale, or stable unreadable)."""
    try:
        feed, _ = fetch_json(CANDIDATE, tmp)
        live, _ = fetch_json("os/latest.json", tmp)
    except Refused:
        return None
    if not feed:
        return None
    release, version = feed.get("wizardosRelease") or "", feed.get("version") or ""
    stable = read_stable(tmp)
    try:
        if not stable or version_tuple(release) <= version_tuple(stable):
            return None
        if version_tuple(version) <= version_tuple((live or {}).get("version", "0.0.0")):
            return None
    except Refused:
        return None
    r = subprocess.run(["curl", "-sS", "-I", "-o", "/dev/null", "-w", "%header{last-modified}",
                        f"{DOWNLOADS}/{CANDIDATE}?v={os.environ.get('GITHUB_RUN_ID', 'local')}-{int(time.time())}"],
                       capture_output=True, text=True)
    try:
        from email.utils import parsedate_to_datetime
        age = (time.time() - parsedate_to_datetime(r.stdout.strip()).timestamp()) / 3600
    except (TypeError, ValueError, IndexError):
        age = 0.0   # unknown age: treat as fresh (the next run asks again)
    if age >= CANDIDATE_HOURS:
        say(f"{CANDIDATE} (disk {version}, WizardOS {release}) is {age:.0f}h old: no longer holding disk builds.")
        return None
    return release, version


def check_wizardos(wizardos: str, tmp: Path) -> str:
    """A promotion candidate's WizardOS release: a version in the public mirror, not older than stable."""
    version_tuple(wizardos)
    stable = read_stable(tmp)
    if not stable:
        raise Refused(f"WizardOS stable is unreadable ({STABLE_URL}): cannot check --wizardos {wizardos}")
    if version_tuple(wizardos) < version_tuple(stable):
        raise Refused(f"--wizardos {wizardos} is older than WizardOS For everyone ({stable})")
    out = tmp / "wizardos-release.json"
    code = fetch("", out, url=STABLE_URL.rsplit("/", 1)[0] + f"/{wizardos}.json")
    if code != 200:
        raise Refused(f"WizardOS {wizardos} is not in the public release mirror (HTTP {code})")
    return stable


def newest_testers(release: str, tmp: Path) -> str:
    """The newest For testers release: the public mirror's releases/latest, or the dispatched <release> when the
    pointer (raw.githubusercontent caches ~5 min) still names an older one and <release>.json is already public.
    '' when neither reads. <release> is untrusted: only a plain x.y.z is used, and it is never echoed."""
    out = tmp / "wizardos-latest-now"
    code = fetch("", out, url=LATEST_URL)
    latest = out.read_text().strip() if code == 200 else ""
    newest = latest if re.fullmatch(r"\d+\.\d+\.\d+", latest) else ""
    if not newest:
        say(f"Could not read WizardOS For testers from {LATEST_URL} (HTTP {code or 'none'}).")
    if release and not re.fullmatch(r"[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}", release):
        say("Ignoring the dispatched release: not a WizardOS version (x.y.z).")
        release = ""
    if release and (not newest or version_tuple(release) > version_tuple(newest)):
        code = fetch("", tmp / "wizardos-dispatched.json", url=STABLE_URL.rsplit("/", 1)[0] + f"/{release}.json")
        if code == 200:
            say(f"The dispatched For testers release {release} is public; the latest pointer still reads "
                f"{newest or 'nothing'}.")
            newest = release
        else:
            say(f"The dispatched release {release} is not in the public release mirror (HTTP {code}).")
    return newest


def plan_testers_cut(release: str, tmp: Path):
    """repository_dispatch wizardos-testers-cut: (disk version, WizardOS release) for the newest For testers release,
    or ('', '') when os-beta/latest.json already carries it (or newer) or no release reads."""
    newest = newest_testers(release, tmp)
    if not newest:
        say("No disk to build in this run: the newest For testers release is unreadable.")
        return "", ""
    beta, _ = fetch_json("os-beta/latest.json", tmp)
    have = str((beta or {}).get("wizardosRelease") or "")
    if re.fullmatch(r"\d+\.\d+\.\d+", have) and version_tuple(have) >= version_tuple(newest):
        say(f"No disk to build in this run: os-beta/latest.json (disk {(beta or {}).get('version')}) already carries "
            f"WizardOS {have}; the newest For testers release is {newest}.")
        return "", ""
    stable = check_wizardos(newest, tmp)
    version = next_version(tmp)
    say(f"For testers cut: building WizardOS disk {version} for Mac with the newest For testers release {newest} "
        f"(os-beta/ carries {have or 'no release'}, For everyone is {stable}); staged like a promotion candidate.")
    return version, newest


def plan(event: str, schedule: str, nightly: str, wanted: str, tmp: Path, wizardos: str = "", dispatch: str = "",
         release: str = "", testers_cut: bool = False):
    """(disk version, WizardOS release) this run builds ('' = only the release train; '' release = stable).

    try-wizard#338: a new Mac should get a disk built from last night's WizardOS, so the nightly schedule builds one by
    itself with the next free version. A manual run builds the version typed in, or the next free one for `next`.
    The other schedule (every 6 hours) only runs the train. Every For testers cut (repository_dispatch
    wizardos-testers-cut) builds one for the newest testers release."""
    wanted = "".join((wanted or "").split())
    wizardos = "".join((wizardos or "").split())
    if event == "repository_dispatch" and dispatch == TESTERS_CUT:
        return plan_testers_cut(release or "", tmp)
    if testers_cut:
        if event != "workflow_dispatch" or wanted != "next":
            raise Refused("--testers-cut (the newest For testers release) needs a manual run with version next")
        return plan_testers_cut(wizardos, tmp)
    if wizardos:
        if event != "workflow_dispatch" or not wanted:
            raise Refused("--wizardos (a promotion candidate) needs a manual run with a version (next or x.y.z)")
        stable = check_wizardos(wizardos, tmp)
        say(f"Promotion candidate: the disk carries WizardOS {wizardos} (For everyone is {stable}); "
            + ("it is published like any promotion disk." if wizardos == stable else
               "os/latest.json switches to it only once For everyone reaches it."))
    elif event == "schedule":
        held = staged_candidate(tmp)
        if held:
            say(f"No disk to build in this run: promotion candidate disk {held[1]} (WizardOS {held[0]}) is staged "
                f"and waits for For everyone; only the release train.")
            return "", ""
    if event == "workflow_dispatch" and wanted and wanted != "next":
        if version_tuple(wanted) < (0, 6, 0):
            raise Refused("disk versions start at 0.6.0 (the app treats 0.3.0 and 0.4.0 as the October disks)")
        held = published(wanted)
        if held:
            raise Refused(f"{held[0]}/{wanted}/ is already published: pick a new version (or type next)")
        say(f"Building WizardOS disk {wanted} for Mac (typed in).")
        return wanted, wizardos
    if (event == "workflow_dispatch" and wanted == "next") or (event == "schedule" and schedule == nightly):
        version = next_version(tmp)
        say(f"Building WizardOS disk {version} for Mac from today's WizardOS "
            f"({'nightly' if event == 'schedule' else 'next free version'}).")
        return version, wizardos
    if event == "schedule":
        behind = disk_behind_stable(tmp)
        if behind:
            version = next_version(tmp)
            say(f"Building WizardOS disk {version} for Mac: WizardOS stable is {behind[0]}, the disks carry "
                f"{behind[1] or 'no release'} (a new Mac should not need an update at first setup).")
            return version, wizardos
    say("No disk to build in this run: only the release train.")
    return "", ""


def disk_behind_stable(tmp: Path):
    """(stable, newest disk release) when WizardOS releases/stable is above the wizardosRelease of os/ and os-beta/
    latest.json; None when the disks are current, or stable cannot be read (the train still runs)."""
    out = tmp / "wizardos-stable"
    r = subprocess.run(["curl", "-sS", "-L", "--retry", "3", "-o", str(out), "-w", "%{http_code}",
                        f"{STABLE_URL}?v={os.environ.get('GITHUB_RUN_ID', 'local')}-{int(time.time())}"],
                       capture_output=True, text=True)
    stable = out.read_text().strip() if r.stdout.strip() == "200" and out.exists() else ""
    if not re.fullmatch(r"\d+\.\d+\.\d+", stable):
        say(f"Could not read WizardOS stable from {STABLE_URL} (HTTP {r.stdout.strip() or 'none'}): no disk this run.")
        return None
    newest, live_version = "", "0.0.0"
    for key in ("os/latest.json", "os-beta/latest.json", CANDIDATE):
        feed, _ = fetch_json(key, tmp)
        if key == "os/latest.json":
            live_version = str((feed or {}).get("version") or "0.0.0")
        elif key == CANDIDATE:
            # A staged candidate that reached stable is promoted by the train, not rebuilt; only one newer than os/.
            try:
                if not feed or version_tuple(feed.get("version")) <= version_tuple(live_version):
                    continue
            except Refused:
                continue
        release = (feed or {}).get("wizardosRelease", "")
        if isinstance(release, str) and re.fullmatch(r"\d+\.\d+\.\d+", release):
            if not newest or version_tuple(release) > version_tuple(newest):
                newest = release
    if newest and version_tuple(newest) >= version_tuple(stable):
        say(f"The disks already carry WizardOS {newest} (stable {stable}).")
        return None
    return stable, newest


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    n = sub.add_parser("plan")
    n.add_argument("--event", required=True)
    n.add_argument("--schedule", default="")
    n.add_argument("--nightly", required=True, help="the cron line of the nightly build")
    n.add_argument("--version", default="")
    n.add_argument("--wizardos", default="", help="promotion candidate: the WizardOS release the disk carries")
    n.add_argument("--dispatch", default="", help="repository_dispatch type (github.event.action)")
    n.add_argument("--release", default="", help="untrusted client_payload.release of wizardos-testers-cut")
    n.add_argument("--testers-cut", default="false", help="true: build for the newest For testers release (manual run)")
    p = sub.add_parser("publish")
    p.add_argument("feed_dir", type=Path)
    p.add_argument("--channel", default="os-beta")
    p.add_argument("--public", choices=("auto", "off"), default="off")
    p.add_argument("--public-build", default="", help="the live Mac app build; empty: do not promote")
    p.add_argument("--candidate", action="store_true",
                   help="a promotion candidate (WizardOS above stable): stage it in os/, os/latest.json waits")
    q = sub.add_parser("promote")
    q.add_argument("--public-build", type=int, required=True)
    q.add_argument("--expect-stable", default="", help="wait for the public stable pointer to show this release")
    a = ap.parse_args()
    with tempfile.TemporaryDirectory() as d:
        try:
            if a.cmd == "plan":
                version, wizardos = plan(a.event, a.schedule, a.nightly, a.version, Path(d), a.wizardos, a.dispatch,
                                         a.release, a.testers_cut.strip() == "true")
                out = os.environ.get("GITHUB_OUTPUT")
                if out:
                    with open(out, "a") as f:
                        f.write(f"version={version}\n")
                        f.write(f"wizardos={wizardos if version else ''}\n")
            elif a.cmd == "publish":
                pb = a.public_build.strip()
                if pb and not pb.isdigit():
                    raise Refused(f"--public-build must be a build number, not {pb!r}")
                publish(a.feed_dir, a.channel, Path(d), a.public, int(pb) if pb else None, a.candidate)
            else:
                promoted = promote(a.public_build, Path(d), expect_stable=a.expect_stable.strip())
                out = os.environ.get("GITHUB_OUTPUT")
                if out:
                    with open(out, "a") as f:
                        f.write(f"promoted={'true' if promoted else 'false'}\n")
        except Refused as e:
            print(f"::error::{e}", file=sys.stderr)
            if SUMMARY:
                with open(SUMMARY, "a") as f:
                    f.write(f"Refused: {e}\n")
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
