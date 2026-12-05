# Public downloads: downloads.aiwizards.com

Wizard's Mac app, its in-app updates and the WizardOS image are served publicly from Cloudflare R2:

- Bucket `aiwizards-downloads` (Humanity Labs Cloudflare account), custom domain `https://downloads.aiwizards.com`.
- GitHub (`humanitylabs-org/try-wizard`) remains the home for source and release notes. Downloads no longer depend on
  the repository being public or on a GitHub login.

## Layout

| Path | What | Cache |
|---|---|---|
| `mac/appcast.xml` | Sparkle feed, signed (`SURequireSignedFeed`). Built-in default `SPARKLE_FEED` in `build.sh`. | never cached at the edge |
| `mac/<build>/Wizard-<build>.zip` | Sparkle update archive named by the appcast | cached at the edge (30 days) |
| `mac/<build>/Wizard-<version>.dmg` | First-install DMG (the landing page links the newest) | cached at the edge |
| `os/latest.json` | WizardOS feed the app reads on first install (`Store.osFeedURL`) | never cached at the edge |
| `os/<version>/wizard-os-<version>.tar.xz.partNN` | WizardOS image in parts, URLs relative to `latest.json`'s folder or absolute | cached at the edge |
| `os-beta/latest.json`, `os-beta/<version>/…` | Tester WizardOS disk (`.github/workflows/os-image.yml`), promoted to `os/` by its release train | feed never cached |
| `os/rollback/latest-before-<version>.json` | The `os/latest.json` a promotion replaced: put it back as `os/latest.json` to undo | never cached |
| `index.html` | Plain landing page the app opens when the feed is unreachable | never cached at the edge |

Rules: versioned paths are immutable (never overwrite a published file; publish a new version path). Only
`latest.json`, `appcast.xml` and `index.html` change, and they are served uncached so a new release is visible at once.

## Why parts of 240 MiB

Cloudflare's edge only caches files under 512 MB on our plan, so a whole ~1 GB image would always come from the bucket's
single region (APAC). Parts under that size are cached in the Cloudflare location nearest each user. The Cloudflare R2
object API also accepts about 250 MiB per request, so `split-release.sh` defaults to 240 MiB parts. The app downloads
parts in order, checks each part's SHA-256 and the whole archive's SHA-256.

Write `latest.json` with part URLs relative to `os/latest.json`, for example `0.3.1/wizard-os-0.3.1.tar.xz.part00`:

    split-release.sh wizard-os-0.3.1.tar.xz out/ 240 0.3.1/

## Publishing

The Mac app is released by GitHub Actions only (`.github/workflows/release.yml`, try-wizard#102): no personal machine
is involved. To cut a release, merge a PR that raises `next/mac/release/version.json` (`version`, and a `build` higher
than the live appcast's). The workflow then:

1. **build** (macos-15, no secrets): `next/mac/build.sh`, ad-hoc signed until the Apple Developer ID exists, then
   `next/mac/tools/stage-release.py` (Sparkle zip, DMG, appcast with the archive signature left open, landing page).
2. **sign** (environment `mac-sign`, `main` only, secret `SPARKLE_ED_PRIVATE_KEY`): Sparkle's checksum-pinned
   `sign_update` signs the archive and the complete appcast and checks both against the public key built into the app
   (`next/mac/release/sparkle-public-key.txt`). It runs no project code.
3. **publish** (environment `mac-publish`, `main` only, secrets `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`,
   `R2_SESSION_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`): temporary R2 S3 credentials scoped to bucket `aiwizards-downloads`,
   prefixes `mac/`, `mac-beta/` and `mac-dryrun/`, object read-write, valid 7 days at most (try-wizard#115). Archimedes mints fresh
   ones weekly and loads them into `mac-publish`; GitHub never holds an account-wide token. The job uploads with the
   runner's preinstalled `aws` CLI through `https://<account>.r2.cloudflarestorage.com`. It first checks that the
   credentials still work (expired ones fail with a clear error) and that a write outside `mac/` is refused, then uploads
   the versioned zip and DMG (a HEAD check first: the same bytes are skipped, different bytes fail), verifies each file
   byte for byte through `https://downloads.aiwizards.com` with a unique query string, and uploads the tester feed
   `mac-beta/appcast.xml` last (see the lanes below; only the release train writes `mac/`; the bucket root is out of scope).
4. **tag**: tags the released commit `v<version>` and writes a GitHub release with the links.

### Tester and public lanes (wizard-os#720)

A merge that raises `version.json` is a **tester build**: the
same pipeline publishes it to `mac-beta/` (`mac-beta/<build>/Wizard-<build>.zip` and `Wizard-<version>.dmg`, its signed
feed and landing page kept immutable as `mac-beta/<build>/appcast.xml` and `index.html`, then `mac-beta/index.html` and
`mac-beta/appcast.xml`), never touches `mac/`, and tags `v<version>` as a GitHub prerelease. Installed apps read only
`mac/appcast.xml`, so nobody is offered a tester build automatically; testers install the DMG from `mac-beta/`.

A tester build becomes **public** through the release train, with no person approving it (Miguel, 21 Nov 2026), the
same rule as WizardOS For everyone. Every 6 hours `.github/workflows/promote.yml` runs
`next/mac/tools/release-train-pick.py`: it takes the newest tester build (GitHub prerelease) published **72 hours** or
more ago whose build is above the live `mac/appcast.xml` (younger ones wait their turn, older ones are skipped), and it
holds while any issue labelled `release-blocker` is open in the org. It then checks that `mac-beta/<build>/appcast.xml`
names exactly that version and build, that its archive and DMG are public, that the feed and archive signatures verify
against the app's public key and that the build is higher than the live `mac/appcast.xml`; then it copies that build's
landing page to `mac/index.html` and its signed feed to `mac/appcast.xml` (last) and reads both back byte for byte. No
rebuild and no new signature: the public feed points at the very archive testers ran, under `mac-beta/<build>/`. It
finally marks the GitHub release latest. To stop a tester build reaching everyone, open (or label) any org issue
`release-blocker`.
The temporary R2 credentials in `mac-publish` must include the `mac-beta/` prefix.

### The WizardOS disk (try-wizard#266)

Every new Mac downloads its disk from `os/latest.json`. `.github/workflows/os-image.yml` builds it from today's WizardOS
(Run workflow on main with a new version, 0.6.0 or higher): `next/guest/build-image.sh` with empty pins on the
self-hosted Apple Silicon runner (labels `self-hosted, macOS, ARM64, thales, try-wizard`; main only, no secrets), so
`os.sh` installs the WizardOS release exactly as on a Linux box and the Mac's Wizard then follows WizardOS updates. The
job refuses a disk that was not installed from a WizardOS release or still carries the October `wizard-shell:mac-mvp`
image, installs it the way a new Mac does and boots it in a real VM (`next/guest/os-boot-test.sh`). A GitHub-hosted job
in `mac-publish` uploads it to `os-beta/<version>/` and writes `os-beta/latest.json` last (`next/guest/os-feed.py
publish`). Its release train (every 6 hours and after each publish, `os-feed.py promote`) copies it to `os/` and
switches `os/latest.json` once the public Mac app accepts it (the feed's `minAppBuild`: apps before build 354 only take
the 0.3.0/0.4.0 disks) and no `release-blocker` issue is open. The R2 credentials in `mac-publish` must cover `os/`,
`os-beta/` and `os-dryrun/`.

### Make a Mac tester build public now (try-wizard#232)

A new tester build starts when a PR raising `next/mac/release/version.json` (`version`, and a `build` above the last
one) merges to `main`; ask the builder to cut one. `release.yml` then publishes it to `mac-beta/` and tags it as a
GitHub prerelease `WizardOS <version> for Mac (build <build>)`.

To make one tester build public without waiting for the 72-hour soak (for example a build that fixes a bug for new
users): **Actions › Mac promote › Run workflow**, branch `main`, and type its build number in **build** (e.g. `339`).
Only a repository admin can do this (today Jan, James, Miguel and Oscar); anyone else, bots included, is refused and the
run fails. Everything except the soak still holds: the build must be a published tester prerelease above the live
`mac/appcast.xml`, an open `release-blocker` issue in the org still holds it, and the same signature and byte-for-byte
checks run before `mac/appcast.xml` is switched. The run's summary says `Promoted early by @<you> (skipped the 72h
soak)`. A build that is already public answers `already the public feed: nothing to promote`; a refused build says why
in the summary. Leave **build** empty for the usual rule.

"Run workflow" on `main` runs the same pipeline as a dry run by default: it publishes to `mac-dryrun/` only and never
touches `mac/appcast.xml` or `index.html`. Until the Sparkle key is in `mac-sign`, a run builds and stops before signing.

**Upgrade test** (try-wizard#129). On every real and dry-run release `publish` also waits for an `upgrade-test` job
(macos-15, no secrets); it publishes only when that job passed:

- `build` also builds a test-only **candidate + 1** (the same source and release ID, `BUILD+1`, sealed by `build.sh`
  like the candidate) and stages two loopback feeds (`http://127.0.0.1:48219/`): one for the candidate's own archive,
  one for candidate + 1. `sign` signs both with the same key and still runs no project code; neither is ever published.
- `upgrade-test` runs `next/mac/tools/upgrade-test.py run`: (1) the app the live `mac/appcast.xml` offers, installed
  in a temporary Applications folder, updates to the candidate; (2) the installed candidate updates itself to candidate
  + 1. Each app runs with a throwaway DataHome, QA hooks, automatic checks off, `SUFeedURL` pointed at the loopback
  feed and a stand-in "remote" Wizard page on the same server (voice idle), so no VM starts. Pass = the relaunched app
  reports the target build, the installed `CFBundleVersion` is the target, `codesign --verify --deep --strict` passes
  and `updates/transaction.json` says `native-activated`. The table lands in the run summary; on a failure the
  journals, `ui.json`, `qa.json`, the app log and the feed requests are uploaded as `mac-upgrade-test-evidence`, the
  run fails and `publish` never runs, so the live feed is untouched.
- Step 1 is skipped with a warning when the live build is older than 312 (the first build from this workflow, all with
  the QA control channel) or not older than the candidate (a dry run of a released version); step 2 still runs.

**Launch test** (try-wizard#241, #250). `publish` also waits for a `launch-test` job on macos-15 and on xcode-27 (macOS
27, the newest image GitHub offers; Apple silicon, no secrets; every leg must pass),
which runs on every release, dry run and pull request that builds the app: `next/mac/tools/launch-smoke.sh` installs
the built DMG the way a person does on a fresh Mac and fails on a hang, so a build that won't open never reaches
`mac-beta/` and so never reaches the release train. Per pass, from a clean state (no `Wizard MVP` data folder, no app
preferences): copy `WizardOS.app` (in the DMG under the hidden name `.WizardOS.app` since try-wizard#250) from the mounted DMG to `/Applications`, set a browser-style `com.apple.quarantine`,
open it with `open`, and within 60 s require the process alive, a normal on-screen window and a main thread that
answers (an Apple event by pid answers within 5 s and the window server does not flag it "not responding"), then hold
for 20 s. Pass `approved` writes the quarantine flags Open Anyway leaves (user-approved bit) and tries `spctl --add`;
pass `unquarantined` removes the attribute. Pass `dmg` (try-wizard#250) does what the DMG tells owners: it installs the
DMG's `Install WizardOS.pkg` for the current user (Apple's `installer`, `-target CurrentUserHomeDirectory`, no admin)
and requires the package alone to put WizardOS into `~/Applications` and open it from there (never `/Applications`); for
a 0.8.36-0.8.39 DMG it double-clicks WizardOS in the DMG instead (skipped for a DMG from
before #250). A process macOS still holds before its first instruction 20 s after `open` (`vmmap` "launched-suspended",
main thread at `_dyld_start`) fails as "stuck in dyld": that is Gatekeeper or system policy refusing to start the app,
as on some macOS 26/27 Macs for an ad-hoc app in /Applications; the self-test proves the check on a control app held
behind Gatekeeper's dialog. The VM doesn't have to boot (no nested virtualisation on GitHub's runners):
any first-run screen passes while the app stays responsive. On a failure the evidence artifact
`mac-launch-test-evidence-<os>` holds `sample <pid> 10` of the app (and of Wizard Host), `log show --last 5m` for Wizard
processes, Gatekeeper's log, a screenshot and the probe timeline; the main thread's stack is in the run summary.

What CI can't reproduce of a person's install: the real Privacy & Security > Open Anyway click, password prompt and the
"Open" confirmation (syspolicyd records that approval itself; the test writes the quarantine bit it leaves and, where
macOS accepts it, `spctl --add`; if Gatekeeper still blocks a pass it is reported inconclusive and the other pass must
pass), a Finder drag (App Translocation rules differ for files moved by Finder), a real user's TCC prompts answered by a
person, and the VM booting.

Run it yourself on a spare Mac (it replaces `/Applications/WizardOS.app`; with `LAUNCH_SMOKE_MOVE_ASIDE=1` it moves your
Wizard data and preferences aside and back): `next/mac/tools/launch-smoke.sh <Wizard-x.y.z.dmg or URL> [evidence dir]`.
To test an already published build in CI: Actions > Mac release > Run workflow, any branch, `dmg_url` =
`https://downloads.aiwizards.com/mac-beta/<build>/Wizard-<version>.dmg` (no build, nothing signed or published).

The WizardOS image (`os/`) is still published by the operator helper (`aiwizards_downloads_publish.py os <feed dir>
<version>`), which follows the same order: versioned files first, verified through the public URL, `os/latest.json` last.

Verified 15 Oct 2026: a 300 MB two-part test image published, reassembled by the app's Swift URL resolution and matched
its SHA-256; repeat downloads were edge HITs; feeds and 404s are never edge-cached.
