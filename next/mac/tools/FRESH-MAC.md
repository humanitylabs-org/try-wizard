# Fresh Mac check and quick Mac checks

James, 9 Dec 2026 (try-wizard#387): quick checks gate merges; the full fresh-Mac run is advisory and happens once a
day. The Builder owns this test and it lives only here (Archimedes' private Thales harness is retired), so there is no
second copy to drift.

## Quick checks (what a merge waits for)

For a pull request that touches `next/mac/` or `next/guest/`: CI (Tests and Build on macos-15), the Mac release build
(`release.yml` in check mode) with its hosted fresh-Mac launch tests and, for real releases, the upgrade test, plus the
Builder's tester. Nothing else.

Run them on any branch of this repository before handing work to the Builder:

    next/mac/tools/quick-check.sh <branch>

It dispatches `ci.yml` and `release.yml` on the branch (a branch dispatch of `release.yml` builds and launch-tests like
a pull request; nothing is signed or published), waits, and prints both runs. Side work that passed it can be taken
as it is.

## Full fresh-Mac check (advisory)

`.github/workflows/fresh-mac.yml` sets a Wizard.app up like a new owner's Mac on Thales, end to end:
`next/mac/tools/fresh-mac-check.sh` (steps install, boot, guest, name, brain, phone, chat, store, install-app,
messenger, panes). Guest-side scenarios for the same flow are `next/guest/fresh-guest-scenarios/` (`fresh-guest.yml`).

- **Once a day** (05:23 UTC) on the newest tester build: the newest `mac-beta` DMG and the `os-beta` disk.
- **On demand:** Actions > Fresh Mac check > Run workflow on main, with `pr=<n>`, `dmg_url=<published DMG>`, or nothing
  (the newest tester build); `full` starts from zero. `gh workflow run fresh-mac.yml -f pr=<n>`.
- **Never blocks anything.** A PR run sets the commit status `Fresh Mac check (advisory)`, information only; `main`
  keeps no required check for it.
- **Gates Mac releases once it has passed** (try-wizard#425). It never blocks a merge. A real Mac release (release.yml
  job `fresh-mac-gate`, `next/mac/tools/fresh-mac-gate.py`) runs it on the release PR's build and publish waits for a
  PASS, as soon as any Fresh Mac check run on main has ever passed; until then the job only says it is not armed. A
  person can still release without it: Run workflow with `skip_fresh_mac`. Its check is named
  `release-<run id>-<attempt>`, so a re-run release waits for its own check, never an earlier attempt's.
- **A failing daily run files one bug.** Verdict FAIL (a product failure) opens one try-wizard `bug` with the failing
  steps, the screenshot names and the log tail, or adds a comment to the open bug with the same failing steps
  (`next/mac/tools/fresh-mac-file-bug.py`). BLOCKED (no brain key) and TEST-FAULT are never filed.
- **Brain and first chat like an owner** (try-wizard#425, `next/mac/tools/fresh-mac-first-chat.py`, tested on Linux by
  `tests/test-fresh-mac-first-chat.py`). Brain: a test Claude account's `claude setup-token` (starts `sk-ant-oat`) in
  the repository secret `WIZARD_QA_ANTHROPIC_KEY` connects through setup's Claude sign-in hand-over
  (`/api/brain/claude/token`, what the Mac sends after the owner signs in to Claude). The secret may hold one sign-in
  per line, one per Claude account: each run asks each for its usage and uses the one with most left, so a used-up,
  cancelled or signed-out account is skipped (all refused: brain is BLOCKED and says so). An API key there (or
  `WIZARD_QA_OPENROUTER_KEY`) uses "Use an API key". Chat: Start chatting, then one message into that first chat the
  way Wizard UX sends it (an Agent Service run, from inside the guest with the shell token). It passes only when the
  run completes with a real reply; a run that ends failed ("Needs retry") is a FAIL naming the run's error. No
  credential on the runner: brain and chat are BLOCKED, never PASS.
- **Waits like a person** (`next/mac/tools/fresh-mac-wait.sh`, tested on Linux by `tests/test-fresh-mac-wait.py`).
  Every step waits until its screen reports ready (setup `/api/state` answers 200 twice in a row and the field is
  shown in the window), acts, and when the action does not take, waits for ready again and retries. Only a step still
  not done at its time limit is a FAIL. A step the test itself could not drive (the window's QA hook does not answer,
  an answer it can't read) is **TEST-FAULT**: fix the test, never file it as a product bug.
- **Starts from a saved installed Mac.** A from-zero run whose disk downloaded, booted and took its bundled guest update
  saves the data home under `WizardCI/fresh-mac-snapshot/disk-<version>` on Thales's media disk, then restarts the
  app and carries on. Later runs start from that copy (an APFS clone) and skip the download and first boot. A run goes
  from zero again when the disk version changes, once the snapshot is a week old, or with `full`.
- Verdicts: PASS (exit 0), FAIL (1), BLOCKED (2), TEST-FAULT (3). Evidence: the `fresh-mac-check-evidence` artifact
  (`VERDICT.md`, `results.json`, screenshots, host and guest updater logs) and `Acceptance/fresh-mac-check/run-<id>/`
  on Thales.
- **A window that does not answer** (try-wizard#404). When the window can't take its own picture, `snap` takes one of
  the whole screen (`<name>-screen.png`). When the window's QA hook stays silent for 60 s, and at any boot failure,
  `support/<name>-diagnose.txt` lists the Wizard processes, the QA poster and the data home, and
  `support/<name>-sample.txt` is a `sample` of the app (where its main thread is). `support/logs/` holds every file of
  the data home's `logs/` (host.log, console.log, app-hang.log); `support/data-home.txt` lists the data home. A silent
  window with a working poster is a product FAIL (filed); a poster that can't run is TEST-FAULT. `qa.sh` builds the
  poster once and rebuilds it only when its source changes.
- **macOS waiting for a disk permission is BLOCKED, not a bug** (try-wizard#404). On Thales the check's HOME, data
  home and app sit on the external media disk, so macOS asks once "WizardOS would like to access files on a removable
  volume". Nobody is at the screen to answer, and the app's first write (its main thread in `mkdirat`) waits forever.
  When the silent-60s sample shows the main thread in one file-system call for the whole sample and the data home is
  on an external or removable disk, the check stops at once with boot BLOCKED (never filed) and names the fix: on
  Thales, allow WizardOS once in System Settings > Privacy & Security > Files & Folders (Removable Volumes) or Full
  Disk Access. The diagnose file also lists the data home's disk (`diskutil info`) and the privacy (TCC) log lines,
  and the display is woken first so a prompt shows in the screen picture.
- **Every setup pane opens styled and alive** (try-wizard#468, step `panes`). Robert's fresh Mac (Mac 0.8.91) drew the
  Importer and Messages panes as unstyled, dead HTML while this check passed: it never opened a pane, and every other
  pane test runs in Chromium, which doesn't have WebKit's sandboxed-frame CSP bug. Now the check opens Importer,
  Importer, the phone steps, Messages (the onboarding's own order) and the Store app it installed (`STORE_APP`) in the
  real window (`next/mac/tools/fresh-mac-panes.js` through the QA hook's `eval`, Wizard UX's desktop host `openApp`, the
  onboarding's own `openPhonePane()` as its phone step opens it) and fails a pane that logs a CSP refusal of its own
  files, has an unstyled body (the browser's serif font, or one of its own stylesheets not loaded), or whose scripts
  did not run within 20 s: no WizardApp ready signal and none of its own script files ran inside the frame (the phone
  steps are a shell page that sends no ready signal) (`next/mac/tools/fresh-mac-panes.py`). A sandboxed frame is another
  origin to the main frame, so what the pane itself logged, drew and ran comes from the app's QA-only frame report
  (`qa frames <file>`, App/WizardQAFrames.swift: on
  only with QAHooks, its own content world, it only records). An app build older than that report is judged by the
  ready signal alone, and the detail says so. The step first has the window read its app list again (`WizCore.refreshApps`): the
  window read it before Messages and the Store app were installed, and its host doesn't open an app it doesn't know. The
  app writes each frame report to `/tmp` and the check moves it (writing into the runner's folder hung the app on Thales). Evidence: `9-pane-<pane>.png` and `panes/<pane>-status.json` /
  `-frames.json`. `tests/test-fresh-mac-panes.py` runs the probe and the frame report in a real WKWebView on macOS CI.
- **Boot waits for the disk.** Setup shows in the window within seconds (the page the app carries) while the disk still
  downloads and boots, so `/wizard/health` gets the rest of the 40-minute boot budget.

## Changing the setup flow

**A pull request that changes a setup screen or step updates this test in the same pull request**:
`fresh-mac-check.sh` (and the field ids it waits for) and, for guest-side changes, the scenario in
`next/guest/fresh-guest-scenarios/`. A change that leaves the test behind makes the daily run fail as a TEST-FAULT or
a false FAIL the next morning.
