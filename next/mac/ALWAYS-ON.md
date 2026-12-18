# Run 24/7 on this Mac (try-wizard#453)

For a Mac that exists to run WizardOS (the Mac mini is the box we tell people to buy): WizardOS comes back by itself
after a restart, a macOS update or a power cut, and the owner's phone reconnects with nobody at the Mac.

Switch: `RunAlwaysOn`, off by default (`defaults write org.humanitylabs.wizard.mvp RunAlwaysOn -bool YES`). Off: no
Settings section, no offer, no `pmset` or launchd change; Wizard Host starts exactly as before.

## What turning it on does

Settings… (⌘,) › Wizard › Run 24/7, or the one-time offer on a Mac with no battery (a Mac mini or Studio) once
WizardOS is up.

1. **Power.** One admin prompt runs `pmset -c sleep 0 autorestart 1`: the Mac never sleeps on power and starts up by
   itself after a power failure. Display sleep is left as it was. The values before are saved in `always-on.json` in
   the Wizard data folder.
2. **Wizard Host from launchd.** The app registers the agent bundled at
   `WizardOS.app/Contents/Library/LaunchAgents/org.humanitylabs.wizard.mvp.host.alwayson.plist` with
   `SMAppService.agent`. launchd starts Wizard Host at login (RunAtLoad), and the Host boots WizardOS as soon as it
   starts. `KeepAlive {Crashed}` restarts it after a crash; a Host that quits on purpose stays quit. The app hands its
   running Host over to launchd once (WizardOS restarts, about a minute) and from then on starts the Host through
   `launchctl kickstart`. launchd stops agents with SIGTERM (logout, shutdown, turning it off): a Host started by the
   agent (`--always-on`) quits the AppKit way, so WizardOS powers off cleanly, and `ExitTimeOut` (120 s) is longer than
   that 90 s stop.
3. **FileVault, asked once** when it is on:
   - *Keep FileVault On*: WizardOS comes back by itself after restarts for macOS updates (macOS unlocks the disk and
     logs back in for its own updates) and after **Restart This Mac…** in the Run 24/7 section: macOS's authenticated
     restart (`fdesetup authrestart`), which unlocks FileVault once for that restart and logs the owner back in, so the
     agent starts the Host. The owner types his password in the app's secure field; it goes only to the stdin of
     `sudo` (`-S -k`) and fdesetup's input plist (never a command line, a log or a file), and WizardOS stops cleanly
     first. After a power cut, or a restart from the Apple menu, the Mac waits at the FileVault screen for the password.
   - *Turn It Off in System Settings…*: opens Privacy & Security › FileVault. The owner turns it off himself (macOS
     asks for his password), then turns on automatic login in Users & Groups. WizardOS never turns FileVault off and
     never handles the password.
4. **Status** in Settings, from what is really set (`pmset -g custom`, the agent's status, `fdesetup status`, the
   automatic login user): "WizardOS will come back by itself after a restart or power cut.", or each missing piece in
   plain words with a button to the System Settings place that fixes it.

## Turning it off

One admin prompt puts the saved `pmset` values back (check with `pmset -g`), the agent is unregistered (its Host stops
WizardOS cleanly; the app starts the Host again the usual way) and `always-on.json` is removed. FileVault and automatic
login are the owner's own settings: if he changed them for Run 24/7 the app reminds him where to change them back.
Reset and Uninstall remove the agent before they stop the Host, and put the saved `pmset` values back (one admin prompt)
before they erase the folder that holds them; a reset that doesn't go ahead registers the agent again. If Run 24/7 is
still on when its switch is turned off, the section stays in Settings so it can be turned off.

## Why an agent and automatic login, not a root LaunchDaemon

- Wizard Host is a session app: a menu bar item, `NSRunningApplication` checks and distributed notifications to the
  Wizard window. It can't run outside the owner's login session.
- Apple's DTS says Virtualization.framework is not daemon-safe, and since macOS 15 starting a VM wants the unlocked
  login keychain that only a GUI login gives (Tart FAQ). Headless Mac fleets run VMs from a user agent with automatic
  login for this reason.
- FileVault stops a cold boot before any launchd job runs, daemon or agent, so a daemon would not get past a power cut
  either. macOS allows automatic login only with FileVault off: that is the owner's choice above.

## Done when (real Apple-silicon Mac mini)

The issue's own allowance decides the FileVault cases: a planned restart uses macOS's authenticated restart, and what
FileVault makes impossible without the owner's choice passes with the setting he chose (asked once, above). No route
gets a FileVault-on Mac past the unlock screen after a power cut without someone typing the password: the disk key is
not on the Mac until then, and keeping a copy of the password on the same disk would defeat FileVault.

- Restart with nobody at the Mac: WizardOS is back and the phone reconnects within 2 minutes (FileVault off and
  automatic login on: any restart; FileVault kept on: Restart This Mac…, the authenticated restart, and restarts
  macOS makes for its updates).
- Power pulled and plugged back in: back with no keyboard or screen (FileVault off), or after the password (kept on).
- A macOS update that restarts the Mac: back by itself either way.
- Turning it off: `pmset -g` shows the sleep and autorestart values from before.
