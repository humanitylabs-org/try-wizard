#!/usr/bin/env python3
"""Publish a WizardOS disk for Mac to downloads.aiwizards.com, and promote it (try-wizard#266).

  os-feed.py publish <feed dir> [--channel os-beta|os-dryrun] [--public auto|off] [--public-build <build>]
      <feed dir> is split-release.sh's output: latest.json + the archive parts it names (URLs "<version>/<file>").
      Uploads every part to <channel>/<version>/ (immutable: the same bytes are skipped, different bytes fail), reads
      each one back through the public domain and checks its SHA-256, then writes <channel>/latest.json last.
      Refuses a version that is not above the public os/latest.json. Parts go up PARALLEL (default 4) at a time.
      --public auto (os-beta only): while WizardOS ships every tester release to everyone (wizard-os
      tools/release_train.py TESTERS_ARE_EVERYONE, read from TRAIN_URL; unreadable = off) the same upload also puts
      the parts in os/<version>/, and when --public-build names the live Mac app build (the workflow leaves it empty
      while a release-blocker is open) the disk is promoted right away (the promote rules below, without copying or
      reading the parts back again). That saves the promote job's server-side copy. Off: os-beta only, as before.

  os-feed.py plan --event <github event> [--schedule <cron>] --nightly <cron> [--version <x.y.z|next>]
      Which disk this run builds (try-wizard#338), written as version=<x.y.z or empty> to GITHUB_OUTPUT. The nightly
      schedule and a manual `next` take the next free version: one above os/ and os-beta/latest.json, skipping any
      version already published on os/, os-beta/ or os-dryrun/. A typed version must be 0.6.0+ and unpublished.
      The 6-hourly train also builds one when WizardOS releases/stable (its public mirror, WIZARDOS_STABLE_URL) is
      above the wizardosRelease of both os/ and os-beta/latest.json: a new Mac gets the current WizardOS and its
      first-setup update has next to nothing to do. An empty manual run builds nothing.

  os-feed.py promote --public-build <build of the live mac/appcast.xml>
      The release train for the disk, like mac/: takes os-beta/latest.json when its version is above os/latest.json and
      the public Mac app already accepts it (the feed's minAppBuild <= --public-build; older apps refuse a disk newer
      than 0.4.0). Copies the parts to os/<version>/ (server side), checks them through the public domain, keeps the
      feed it replaces as os/rollback/latest-before-<version>.json (put it back to undo), then writes os/latest.json
      last. Nothing due: says why and exits 0.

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
# WizardOS's release train: TESTERS_ARE_EVERYONE says every tester release goes to everyone at once.
TRAIN_URL = os.environ.get("TRAIN_URL",
                           "https://raw.githubusercontent.com/humanitylabs-org/wizard-os/main/tools/release_train.py")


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


def testers_are_everyone(tmp: Path) -> bool:
    """wizard-os tools/release_train.py TESTERS_ARE_EVERYONE (default on until launch). Fails closed: anything this
    cannot read as on is off, and the disk takes the old os-beta -> promote path."""
    out = tmp / "release_train.py"
    code = fetch("", out, url=TRAIN_URL)
    if code != 200:
        say(f"Could not read TESTERS_ARE_EVERYONE ({TRAIN_URL}: HTTP {code}): the disk goes to os-beta/ only.")
        return False
    m = re.search(r"^TESTERS_ARE_EVERYONE\s*=\s*(.+)$", out.read_text(errors="replace"), re.M)
    line = m.group(1).strip() if m else ""
    on = line == "True" or bool(re.fullmatch(
        r'os\.environ\.get\(\s*"WIZARD_TRAIN_TESTERS_ARE_EVERYONE"\s*,\s*"1"\s*\)\s*!=\s*"0"', line))
    say(f"WizardOS TESTERS_ARE_EVERYONE is {'on' if on else 'off'} ({line or 'not found'}).")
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


def publish(feed_dir: Path, channel: str, tmp: Path, public: str = "off", public_build=None) -> None:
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
    # Straight to os/ too (no promote copy) only for the tester channel and only while testers are everyone.
    direct = public == "auto" and channel == "os-beta" and testers_are_everyone(tmp)
    channels = [channel] + (["os"] if direct else [])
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
    if not direct:
        return
    if public_build is None:
        say(f"HELD: disk {version} is in os/{version}/ too, but os/latest.json stays (a release-blocker is open or the "
            f"public Mac app build is unknown). The release train promotes it without a copy once it is due.")
        return
    promote(public_build, tmp, verified={f"os/{row['url']}" for row in rows})


def promote(public_build: int, tmp: Path, verified=frozenset()) -> bool:
    beta, beta_raw = fetch_json("os-beta/latest.json", tmp)
    if beta is None:
        say("No os-beta/latest.json: nothing to promote.")
        return False
    version = check_feed(beta)
    live, _ = fetch_json("os/latest.json", tmp)
    live_version = (live or {}).get("version", "0.0.0")
    if version_tuple(version) <= version_tuple(live_version):
        say(f"os/latest.json already serves {live_version} (tester disk {version}): nothing to promote.")
        return False
    needs = max(beta["minAppBuild"], SETUP_APP_BUILD)
    if needs > public_build:
        say(f"HELD: tester disk {version} needs Mac app build {needs}+, the public app is build "
            f"{public_build}. It is promoted on the first run after that build is public.")
        return False
    rows = parts_of(beta, version)
    s3 = S3(tmp)
    for row in rows:
        src, key = f"os-beta/{row['url']}", f"os/{row['url']}"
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
    """One above the public and the tester disk (never below 0.6.0), skipping any version already used on os/,
    os-beta/ or os-dryrun/ (dry runs try any number, so they never set the next one)."""
    top = (0, 6, 0)
    for channel in ("os", "os-beta"):
        feed, _ = fetch_json(f"{channel}/latest.json", tmp)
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


def plan(event: str, schedule: str, nightly: str, wanted: str, tmp: Path) -> str:
    """Which disk this run builds ('' = only the release train).

    try-wizard#338: a new Mac should get a disk built from last night's WizardOS, so the nightly schedule builds one by
    itself with the next free version. A manual run builds the version typed in, or the next free one for `next`.
    The other schedule (every 6 hours) only runs the train."""
    wanted = "".join((wanted or "").split())
    if event == "workflow_dispatch" and wanted and wanted != "next":
        if version_tuple(wanted) < (0, 6, 0):
            raise Refused("disk versions start at 0.6.0 (the app treats 0.3.0 and 0.4.0 as the October disks)")
        held = published(wanted)
        if held:
            raise Refused(f"{held[0]}/{wanted}/ is already published: pick a new version (or type next)")
        say(f"Building WizardOS disk {wanted} for Mac (typed in).")
        return wanted
    if (event == "workflow_dispatch" and wanted == "next") or (event == "schedule" and schedule == nightly):
        version = next_version(tmp)
        say(f"Building WizardOS disk {version} for Mac from today's WizardOS "
            f"({'nightly' if event == 'schedule' else 'next free version'}).")
        return version
    if event == "schedule":
        behind = disk_behind_stable(tmp)
        if behind:
            version = next_version(tmp)
            say(f"Building WizardOS disk {version} for Mac: WizardOS stable is {behind[0]}, the disks carry "
                f"{behind[1] or 'no release'} (a new Mac should not need an update at first setup).")
            return version
    say("No disk to build in this run: only the release train.")
    return ""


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
    newest = ""
    for channel in ("os", "os-beta"):
        feed, _ = fetch_json(f"{channel}/latest.json", tmp)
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
    p = sub.add_parser("publish")
    p.add_argument("feed_dir", type=Path)
    p.add_argument("--channel", default="os-beta")
    p.add_argument("--public", choices=("auto", "off"), default="off")
    p.add_argument("--public-build", default="", help="the live Mac app build; empty: do not promote")
    q = sub.add_parser("promote")
    q.add_argument("--public-build", type=int, required=True)
    a = ap.parse_args()
    with tempfile.TemporaryDirectory() as d:
        try:
            if a.cmd == "plan":
                version = plan(a.event, a.schedule, a.nightly, a.version, Path(d))
                out = os.environ.get("GITHUB_OUTPUT")
                if out:
                    with open(out, "a") as f:
                        f.write(f"version={version}\n")
            elif a.cmd == "publish":
                pb = a.public_build.strip()
                if pb and not pb.isdigit():
                    raise Refused(f"--public-build must be a build number, not {pb!r}")
                publish(a.feed_dir, a.channel, Path(d), a.public, int(pb) if pb else None)
            else:
                promoted = promote(a.public_build, Path(d))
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
