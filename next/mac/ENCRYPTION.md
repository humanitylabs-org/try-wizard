# Is this Mac encrypted? (try-wizard#494)

The Wizard on a Mac is one file (`os/disk.img`) plus the shared folder, both as readable as the drive they are on.
FileVault covers the image, its copies, the logs and a shared folder on the same disk together, so the app checks that
instead of encrypting anything itself.

Switch: `EncryptionCheck`, off by default (`defaults write org.humanitylabs.wizard.mvp EncryptionCheck -bool YES`). Off: no
card, and WizardOS is told nothing.

## What is checked

`Shared/MacEncryption.swift` holds the rules, `Shared/MacEncryptionReader.swift` asks macOS (read-only, no password).

- FileVault: `fdesetup status`. It counts for everything on the Mac's own disk.
- The drive under the Wizard data folder (the disk image, its copies, logs, downloads) and the one under the shared
  folder. Another drive counts as encrypted when `diskutil info -plist` says `FileVault` for it, which is true for any APFS
  volume locked with a password. A network drive, or one that isn't plugged in, is "couldn't check": it never warns.
- An encrypted disk image used as a drive reads as not encrypted: diskutil describes the volume inside it.

## What the owner sees

`App/WizardEncryptionNotice.swift`: one small card (the update notice's own view) over the page or the setup screens, with
a button to System Settings › Privacy & Security › FileVault, or to the drive in Finder. Checked at launch, when setup
or the folder changes and when the owner comes back to the app. Later puts it away until the next launch. Nothing waits for it.
It stays away when the owner turned FileVault off himself for Run 24/7 (ALWAYS-ON.md); Health still says it is off.

## Health

`Host/EncryptionReport.swift` sends the facts over the control channel (`wizard-ctl host-disk <base64 JSON>`) after every
start of WizardOS and when they change (checked every 10 minutes). The guest keeps them in `/run/wizard-host/disk.json`:

    {"filevault": "on", "volumes": [
      {"name": "Macintosh HD", "holds": ["wizard"], "startup": true, "encrypted": true},
      {"name": "T7", "holds": ["files"], "startup": false, "encrypted": false}]}

`filevault` is `on`, `off` or `unknown`; `encrypted` is `null` when macOS couldn't say. The App Manager (`wam/disk.py`) words
it for Settings › Network & security and Home › Resources › Health.
