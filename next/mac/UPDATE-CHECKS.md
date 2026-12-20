# The Mac's WizardOS update checks, and where each is covered

try-wizard#412: a WizardOS update on a Mac (Host/OSUpdates.swift) runs checks the x86 upgrade rig never runs, so a
release can pass the rig and still roll back on a Mac ("WizardOS update didn't finish"). This page lists every one of
them, the reason the Host writes to `~/Library/Application Support/Wizard MVP/logs/host.log` (a line starting
`WizardOS update failed:` for a rollback, `WizardOS update finished: <result> — <reason>` for every end), the short
code every device shows (`WizardOSUpdateVerdict.reasonCode`), and what covers it before a release reaches Macs.
`next/mac/Tests/test_os_update_verdict.py` fails when a reason code is missing here.

Where the checks run:

- **Rules test** (every PR and every push to main, `make test`): `Shared/OSUpdateVerdict.swift` is the Host's verdict
  (when the install is over, whether it is the update), tested in Swift (`Tests/OSUpdateVerdict`) and through its Python
  twin (`next/guest/fresh-guest-scenarios/update_verdict.py`) on the same real `update-status` answers
  (`Tests/OSUpdateVerdict/cases.json`, the shape of wizard-app-manager `wam/updates.py` `status()`), good and broken.
- **x86 rig** (wizard-os `tools/acceptance/upgrade-rig/kvm_upgrade.py`, run by the release train at each promotion to
  For everyone; For testers cuts run no rig): installs the old release and the new one with `os.sh start` on an x86 KVM.
- **update-now scenario** (manual, the build Mac: `gh workflow run fresh-guest.yml -f scenario=update-now`): the
  published Mac disk boots in a real arm64 VM, Update now runs over the Host's control channel, and `update_verdict.py`
  judges it as the Mac would. Not per release: it needs the build Mac (Thales), one job at a time, and it is blocked
  while the Fresh Mac rig is (try-wizard#404).

## After the install started: these roll back (the copy is put back)

| Check (Host) | Code | host.log reason | Rules test | x86 rig | Not covered per release, because |
|---|---|---|---|---|---|
| Wait for the installer: "not installing" ends the wait only once the target landed, a run seen installing reports failed or interrupted, or `startGrace` (3 min) passed since the last "installing" answer | (none) | judged by the rows below | yes | no: the rig polls install-status.json itself | the installer starts detached (`--apply`), and pauses as `needs_owner` mid-install (Tailscale not signed in): both answer `installing: false` with the old release, and only the Mac reads `update-status` during an install. A tester saw the `needs_owner` moment on a real update (#412). |
| Installer failed | `installer` | `The installer said: <failure_reason>` | yes | yes (upgrade ended `failed`) | |
| Installer interrupted | `interrupted` | `The installer stopped before it finished.` | yes | yes (`interrupted`) | |
| Installed release is the target (or newer, cut during the copy) | `version` | `WizardOS reports <installed> instead of <target>.` | yes | yes (release.json names the candidate) | |
| Read-back is the release (`receipt` `pinned`, or `drift` = every core check passed and only informational ones differ) | `drift` | `Part of the update didn't install (the install read back as <receipt>).` (`mismatch` also sets `failed`: `installer`) | yes | yes (core checks) | arm64 images: the rig is amd64 only. Until #412 the Mac rolled back `drift` too: a stock Runtipi guest reads back every default app's store source commit, which differs from the release's when only the images moved (both real 0.3.846 -> 0.3.848 updates on the tester's box, and the 0.3.763 -> 0.3.765 kind of release that moves only the Wizard UX and Agent Service images). |
| Tailscale at or above the minimum (switch `TailscaleUpdate`, off by default: `defaults write org.humanitylabs.wizard.mvp TailscaleUpdate -bool YES`; off = no step; the highest of 1.104.4, the release record's `tailscale_min` and wizard-os `releases/host-minimums.json` `tailscale`; try-wizard#461): wizard-ctl `tailscale-update` upgrades only the `tailscale` package from Tailscale's apt source, restarts `tailscaled`, and answers `failed` when it isn't back in its old state within 2 min, node ID/key, operator or `tailscale serve status --json` changed, or a phone link that answered before doesn't within 60 s. `current`, `updated`, `behind` (nothing changed) and `absent` go on; an older guest answers `unknown` and goes on | `tailscale` | `Tailscale didn't come back right after its update: <reason>.` | yes | the update-now scenario runs the step | a signed-in tailnet (Running, Serve, the phone link) exists only on a real box; next/guest/tests/test_tailscale_update.py drives those paths with a fake `tailscale`. |
| The window answers `/wizard/health` 200 within 5 min | `window` | `Wizard <installed> was installed, but the Wizard window didn't answer.` | rule and wait only | no: the rig asks the shell's `/` on 8796, not the Mac window's door | the window door (local ingress) exists only in the Mac guest; the update-now scenario checks it. |
| The install ends within 90 min | `timeout` | `The update was still running after 90 minutes.` | no | partly (45 min limit) | a wall-clock limit; the rig's own limit is tighter. |
| The VM keeps running | `stopped` | `WizardOS stopped during the update.` | no | no | the Mac's VM (Virtualization.framework) only. |
| The control channel keeps answering (10 min) | `noanswer` | `WizardOS stopped answering during the update.` | no | no | vsock control channel, Mac only; the update-now scenario uses it. |
| WizardOS starts again after a Host restart mid-update | `notstarted` | `WizardOS did not start again during the update.` | no | no | needs a Host restart on a Mac. |

## Before the install: nothing changes (no rollback)

| Check (Host) | Code | host.log reason | Not covered per release, because |
|---|---|---|---|
| 12 GB free for the disk copy | `space` | `Not enough free space on this Mac to keep a copy …` | the Mac's own disk. |
| The disk copy (APFS clone) | `copy` | `Couldn't copy WizardOS before the update (…)` | APFS `clonefile`, Mac only. |
| Clean stop for the copy (older guests) | `shutdown` | `WizardOS didn't shut down cleanly, so nothing was updated.` | the Mac's VM. |
| The VM continues after the live copy | `other` | `WizardOS didn't continue after the copy, so it was restarted; nothing was updated.` | VM pause/resume, Mac only. |
| The App Manager starts the install | `notstarted` | `The update didn't start: <why>.` / `WizardOS did not start after the copy; nothing was updated.` | covered by wizard-app-manager's own tests of `apply()`. |
| The App Manager answers / takes the request | `noanswer` | `The App Manager in WizardOS didn't answer.` | |
| Nothing newer / already installing | `current`, `running` | `WizardOS is already up to date.` / `An update is already running in WizardOS.` | not a failure. |
| Wizard quits first | `quit` | `Wizard quit before the update started; nothing changed.` | not a failure. |

When a Mac rolls back, its reason is in host.log and the guest installer's log from that attempt is saved next to it
as `wizard-os-update-failed.log`.
