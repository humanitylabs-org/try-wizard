# WizardOS in-app updater — staged integration

This lane is not a release. Parent owns cohort integration, installation and publication. See the round's `UPDATER-LIVE.md` and Thales `updater/evidence/` for actual executed results; do not infer success from scripts or this document.

## Scope

- Sparkle **2.10.0**, supported `SPUUpdater` + custom `SPUUserDriver`: automatic check/download, native notice card at the top right (`App/WizardUpdateCard.swift`; it never moves the page, and stays away while the page shows the notice), progress, Later, explicit **Update and restart**, menu **Check for Updates…**.
- A downloaded archive and its complete appcast must both have Ed25519 signatures. `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` are enabled. No GitHub login, token or credential feature. Current private GitHub feed errors are visible; no URL is represented as anonymously usable until tested.
- Release manifest binds positive monotonic build, release ID, arm64, minimum macOS, protocol/minimum peer, native App/Host code and named guest payload files. Native executable digests cover the Mach-O `__text` section, avoiding a self-referential whole-executable signature/manifest hash. Sparkle authenticates the **entire archive**; Apple codesign seals the complete bundle/resources.
- Existing DataHome, backend preferences, persistent os directory, disk, stable MAC, selected files folder and native recording spool are retained. Native installation never seeds/replaces a factory disk.
- Local Host activity uses existing `/wizard/health` queue truth (`active`, `queued`, `liveness_available`). Unknown activity/starting VM/recording/dictation defers. No remote-server admin call or mutation. A remote connected backend continues running while this Mac updates.
- Only an explicit restart choice acquires the local lease, retains the prior app, sends a nonce/expiry/peer/path-bound Host prepare request, waits for **clean** VM shutdown and actual Host exit, then releases Sparkle installation. This path does not force-stop a live VM on timeout. Ordinary Quit cancels a prepared installation before terminating, rather than silently installing on quit.

## Build

Releases are built, signed and published by GitHub Actions (`.github/workflows/release.yml`; see `DOWNLOADS.md`,
Publishing). The notes below are for building by hand, e.g. for native QA.

The verified upstream distribution archive is `Sparkle-2.10.0.tar.xz`, SHA256 `c2bf58aa8387266ac179357b1415d6f2635f044da8be41042af32425dae6da0c`. Framework and signing tools stay outside the repository on Thales.

Required build environment:

- `SPARKLE_DIR`: verified extracted distribution.
- `SPARKLE_PUBLIC_KEY`: **public** base64 Ed25519 key. No private key is bundled/committed.
- `BUILD`: new positive monotonic release number (never reuse for a newer artifact).
- `RELEASE_ID`: exact source/cohort identity; native QA uses explicitly labeled local-stage identity.
- `SPARKLE_FEED`: HTTPS public appcast, or loopback HTTP for developer QA only. Default: `https://downloads.aiwizards.com/mac/appcast.xml` (Cloudflare R2, see `next/mac/DOWNLOADS.md`).
- Optional `SIGN_IDENTITY`: defaults to ad hoc `-` for developer QA. Actual Developer ID + notarization remain separate external gates.
- Optional `GUEST_UPDATE_PAYLOAD`: exact assembled bounded runtime migration payload below, not a factory disk.
  The release workflow always sets it to the code-only guest update (`next/guest/build-code-payload.py`, below).

Run the existing `next/mac/build.sh` under the shared `$WIZARD_WORK_ROOT/AndroidBuilds/worker.lock`. It signs explicit nested Sparkle helpers/framework inside-out, embeds Host, signs the app and verifies strict/deep. Only ad hoc developer builds carry disabled library validation. There is **no** downloaded-bundle re-signing or quarantine-clearing updater step.

## Stage the feed (do not publish)

`next/mac/tools/make-update-feed.py <Wizard.app> <output-directory> --base-url <approved-GitHub-release-download-base-or-loopback> --sign-tool <Sparkle-dir>/bin/sign_update --key-file <restricted-private-key-on-Thales>`

The script archives with ditto, signs the archive, writes a contract-bearing appcast, signs the **complete** appcast and runs the Sparkle verification tool for both. It writes byte/SHA/build receipts. Verify actual receipts, not the script's existence. Keep the private key directory0700/file0600; the developer QA key generator prints only a public key. Developer QA keys are not production signing authority.

Distribution steps owned by parent: install an updater-enabled bootstrap once, then upload archive + signed appcast to the approved GitHub release channel. Existing non-updater0.6.1 cannot learn this protocol without that bootstrap. Current private-recipient access is pending, not fixed by embedding login. Changing repository visibility/publication is unapproved here.

## Bounded guest activation

Reuse the **stack owner's tested current** `mac-stack-v1` payload, not a generic OS updater:

```
wam/wam/
source/next/guest/upgrade-mvp-stack.py
source/next/guest/stack-preservation.py
overlay/opt/wizard/local-proxy.conf
overlay/opt/wizard/product-plugin/{__init__.py,plugin.yaml}
overlay/opt/wizard/bin/wizard-product-configure
overlay/opt/wizard/setup/hermes_brain.py   # older payloads only: the setup page is WizardOS's now (wam setup-page); skipped if absent
wizard-shell.tar
```

The new app validates the payload digests, after the prior app cloned the **stopped same owner's disk** into DataHome/updates using APFS clonefile. Unsupported cloning fails before native replacement. An authenticated installed payload is shared read-only under `wizard-update`; only the durable `guest-activating` transaction enables the existing guest maintenance vsock service. The App sends a nonce/expiry/path-bound private command to the Host, which executes a **fixed** patch command directly over its own VM's vsock connection. It does not expose a Mac TCP root shell; the old `dev-shell` TCP bridge stays opt-in QA-only. The bounded script applies supported WAM/Runtipi operations and returns a scrubbed receipt proving exact Service image + SOUL/env/account identity/credentials preservation. No factory trim, account login, disk reset or Hermes core patch.

After migration the new Host stops cleanly, journal disables maintenance, normal Host restarts and front-door/UX health must answer. On migration failure or interrupted activation, stop the guest and atomically restore its own pre-activation clone. Never restore over a running disk. Failed clean shutdown keeps rollback material and explicitly does not claim recovery. Host request files, previous app and disk are private local recovery material; no guest credentials are added to feed artifacts.

Retiring the rollback clone (issue #31, on for everyone): the app deletes `updates/previous-disk.img` once the journal says `guest-activated`, the live disk identity matches the journal (and `legacy-complete.json` for a legacy-cold upgrade), at least 24 hours have passed since activation (the journal's modification time), and the local Wizard is running normally with no maintenance lease. It never deletes it in any other phase. The bytes freed go to `logs/host.log`. Installs that already finished an update clean up on their next launch under the same rule. The rule is `Shared/RollbackRetirement.swift`, tested by `swift test --package-path next/mac`.

**Acceptance still required:** actual existing guest receives changed Service/UX/WAM code via the native update route; before/after account identity, chat rows, app/file selection and VM identity; real agent work/recording deferral; failed migration/normal restart/interruption recovery. The native-only probe does not establish these. The final payload must include the stack owner's corrected preservation helper/schema, not the earlier blanket auth.json-byte check.

## Code-only guest update (try-wizard#123)

Every Mac release built by `.github/workflows/release.yml` carries a code-only guest update, so fixes in
`next/guest/overlay` reach Macs with the version bump. `next/guest/build-code-payload.py --out <dir>` assembles it:
this repo's files for the setup page (front door) and the Mac window door (`local-proxy.conf`, `local-proxy-owner.inc`,
`wizard-local-routes`, `wizard-shell-port`, `wizard-ux-bridge` and the `wizard-local-proxy`/`wizard-local-routes`
units, including `wizard-local-routes.path`, which copies a just-published app's route at once, try-wizard#248), the guest's second DNS route (`/etc/systemd/resolved.conf.d/50-wizard-dns.conf`, try-wizard#155), the guest-side installer and a `runtime-bom.json` with `"kind": "code-only"`. No images, no WAM, no agent
changes; a few hundred KB. The release contract still says `guestPatch: mac-stack-v1`, so installed apps apply it
through the activation above (stopped-disk copy first, put back on failure).

In the guest, the fixed `upgrade-mvp-stack.py` hands a code-only payload to `next/guest/code-update.py`. It checks
every file against the BOM (nothing extra, writes only under `/opt/wizard/`, `/etc/systemd/system/wizard-*` and the DNS drop-in),
keeps the replaced files in `/var/lib/wizard/patches/mac-stack-v1/code-only-previous-*`, installs, reloads systemd,
restarts `systemd-resolved` when it carries the DNS drop-in, checks the new nginx config with `nginx -t`, then restarts only `wizard-local-proxy` and `wizard-setup`. Its receipt
passes the same fixed Host check (SOUL.md, .env and account credentials unchanged). It refuses a legacy cold upgrade
(the app then says the cold bootstrap is missing, before touching the disk). The VM restarts normally afterwards, so
every installed file runs from that boot. The full `mac-stack-v1` payload (Service image, managed Hermes, WAM) is
still built only on the owned arm64 build machine; see `next/guest/build-runtime-payload.py`.

## Update state for the page, and releases that need a new download (try-wizard#126)

On for every Mac (try-wizard#126 approved; the old `AppUpdates` switch is gone and its stored value is cleared at
launch):

- The native bridge answers `updates.status` with `{schema: 1, installed: {version, build}, phase, latest: {version,
  build} | null, progress: 0..1 | null, checkedAt: ms | null, waitingFor: "recording" | "work" | null, manual: {url} |
  null, error, channel}` (`phase` is one of idle, checking, current, downloading, verifying, ready, installing, manual,
  failed; `channel` stays null until wizard-os#720's `mac-beta`). `updates.check` is the menu's Check for Updates… and
  answers the status. `updates.install` is the card's Update and restart with all its guards and answers
  `{started: true}` or `{started: false, reason}`. `updates.download` opens `manual.url` in the browser; only https
  pages on www.aiwizards.com or downloads.aiwizards.com ever open. Rules: `Shared/AppUpdateStatus.swift`.
- Every change of the update card reaches the trusted shell document as the window event `wizard:app-update` (same
  object), never an app frame or another page.
- An information-only appcast item (Sparkle `informationalUpdate`) is remembered in `updates/manual.json` until the
  installed build reaches it. The card says "Wizard for Mac <version> needs a new download" with Download and Later;
  the hourly check doesn't bring the card back after Later, a Check for Updates… does.

Switch off: no `updates.` capability in `app.info`, no events, and an information-only item still shows "Update
available but cannot be downloaded from this feed" as before.

To publish such a release, add `"manualBelow": <build>` to `next/mac/release/version.json` (at most the release's own
build). `tools/stage-release.py` then writes `<link>https://www.aiwizards.com/downloads</link>` and
`<sparkle:informationalUpdate><sparkle:belowVersion>N</sparkle:belowVersion></sparkle:informationalUpdate>` on the
item: installs older than build N get "needs a new download", newer ones still update by themselves. Without the field
the appcast is byte-identical to before. For a local QA feed, `tools/make-update-feed.py --manual-below N` does the
same.

## Evidence / QA

All compilation, Sparkle, native/VM/browser and sustained QA stays on Thales under the shared lock. Root:
`$WIZARD_WORK_ROOT/Projects/wizard-desktop/mac-mvp-fix-round-20261014/updater`.

`tools/update-remote-qa.sh` obtains verified Sparkle if necessary and runs `tools/update-native-qa.py`. The latter builds a real bootstrap101, signed102/103 archives, installs101 in an owned external directory, exercises real check/download/Update button/relaunch, Later and busy guard, tampered archive/feed, authentic incompatible peer and offline errors, launches the retained prior bundle, and restores original preferences from a private snapshot. It writes receipts/screenshots/logs. The busy injection is explicitly a native guard test, not proof of an active real engine or physical microphone recording.

A queued job is not a build or install proof. A completed native-only receipt is not guest, public-feed or Apple-signing proof. Parent must also re-run main.swift native trusted-origin/titlebar-drag acceptance after combining the separate native owner patch with these minimal updater additions.

## Updates can't wait forever (try-wizard#128, on for every Mac)

On for every Mac since James's yes; the old `UpdateDeadlines` switch is gone and its stored value is cleared at launch.
Rules in `Shared/ReadyUpdate.swift`.

- **Later = until tomorrow.** Later stores `laterUntil` (now + 24 h) in `updates/ready.json`; a once-a-minute check
  shows the ready card again once when it passes (and after a relaunch the card stays hidden until then).
- **Offer on quit after 3 days** (`WizardReadyUpdate.offerOnQuitAfter`). `ready.json` keeps `readySince` per build, so
  it survives relaunches and starts over when a newer build becomes ready. Quitting then shows "Wizard for Mac
  <version> is ready. Install it while quitting?" with Install and quit (default) / Quit without updating. Install and
  quit runs Update and restart's own guards (recording, agent work through `admitWebRestart`, foreign Host, Host
  lease, clean WizardOS stop). When they pass, Wizard writes the journal and quits without replying to Sparkle, so
  Sparkle installs the prepared update after the quit and doesn't relaunch; the next launch finishes the journal as
  after any update. A guard that says no is shown ("Wizard can't update now") and Wizard quits as before: the
  prepared install is cancelled (`.skip`, which per Sparkle doesn't skip the version), the old build stays.
- **Critical releases.** `"critical": true` in `release/version.json` makes `tools/stage-release.py` add
  `<sparkle:criticalUpdate/>` to the item; without the field the feed is byte-identical to before. The card then has
  no Later; Update and restart still waits for a recording or agent work. `ui.json` carries `critical`, and the
  page's update status (try-wizard#126) carries `"urgent": true` while that release downloads or waits, so Settings
  shows it as an important update (wizard-ux `web/core/os-updates.js`).
- QA: `defaults write org.humanitylabs.wizard.mvp UpdateDeadlinesClockOffset -float 86400` moves this clock a day on
  (use 259200 for 3 days); a loopback `SPARKLE_FEED` as above gives a ready update.
