import Foundation

/// Where WizardOS installs itself (try-wizard#250).
///
/// Since 0.8.87 the app is Developer ID signed, notarized and stapled and the DMG is the classic drag to Applications
/// window; a copy dragged to /Applications starts there, and its first launch retires an older ~/Applications copy
/// (homeCopies below). The rest of this note is why the ~/Applications self-install still exists for an app opened
/// straight from the DMG or translocated. Before notarization (wizard-os#680), on some Macs
/// (macOS 26 and 27, seen on 27.2.1) Gatekeeper then holds every copy in /Applications before its first instruction
/// (`_dyld_start`, "launched-suspended", no window, no log of ours), while the same bytes in ~/Applications start
/// normally. Nothing in the app can run in that state, so the app never asks to live there: the DMG has no
/// /Applications shortcut, and when WizardOS is opened from the DMG (a read-only volume, or the translocated copy
/// Gatekeeper makes of a download) it copies itself to ~/Applications/WizardOS.app and reopens from there.
///
/// Any other copy stays where it is: one in an Applications folder started, so that place works on this Mac, and a
/// developer's dist/ build or the release upgrade test's temporary folder are not downloads. Nothing here deletes anything: an older copy in ~/Applications goes to the Trash only after the new one is
/// complete, and on any failure the app simply carries on from where it was opened.
enum WizardInstallLocation {
    static let fileName = "WizardOS.app"
    /// Update phases that still point at the running copy (WizardUpdater's transaction.json).
    static let updateInFlightPhases: Set<String> = ["prepared", "installing", "guest-activating"]

    /// Runs detached and brings the app back (try-wizard#488): `sh -c script wizard-reopen <app> <pid>...` waits (up to
    /// 150 s: an old Host stops WizardOS cleanly, and its quit allows 90 s) for every pid to exit, then opens <app> and
    /// looks whether it runs. Right after a quit macOS can still count the old copy as running; it then sends the open
    /// to a process that is gone (-600, procNotFound), starts nothing, and `open` still exits 0, so only the running
    /// process counts. It opens again until that is there, for about 15 s. `open` (never `-n`) only brings a running app
    /// forward, so this can't start a second copy. -128: a person pressed Cancel on macOS's question; don't ask again.
    static let reopenScript = """
    app=$1; shift
    t=0
    while [ $t -lt 750 ]; do
      a=0
      for p in "$@"; do /bin/kill -0 "$p" 2>/dev/null && a=1; done
      [ $a = 0 ] && break
      /bin/sleep 0.2; t=$((t+1))
    done
    n=0
    while [ $n -lt 15 ]; do
      n=$((n+1))
      said=$(/usr/bin/open "$app" 2>&1)
      k=0
      while [ $k -lt 5 ]; do
        if /bin/ps -xwwo comm= | /usr/bin/grep -qF "/${app##*/}/Contents/MacOS/"; then
          [ $n = 1 ] || /usr/bin/logger -t wizard-reopen "WizardOS came back at open $n"
          exit 0
        fi
        /bin/sleep 0.2; k=$((k+1))
      done
      case "$said" in *"error -128"*) break ;; esac
    done
    /usr/bin/logger -t wizard-reopen "WizardOS did not come back after $n opens: $said"
    exit 1
    """

    struct Facts: Equatable {
        /// The running app bundle (Bundle.main.bundleURL; a translocated path when Gatekeeper moved it).
        var bundle: URL
        /// The user's home folder.
        var home: URL
        /// This copy's CFBundleVersion.
        var build: Int
        /// CFBundleVersion of ~/Applications/WizardOS.app, nil when there is none (or it can't be read).
        var installedBuild: Int?
        /// The bundle is on a read-only volume (the mounted DMG).
        var readOnlyVolume: Bool
        /// Another WizardOS (any copy) or the Wizard Host is running.
        var otherAppRunning: Bool
        var hostRunning: Bool
        var updatePhase: String?
    }

    enum Decision: Equatable {
        /// Run from here, as before.
        case stay
        /// ~/Applications already has this build or a newer one: open that copy instead.
        case open(URL)
        /// Copy this app to the URL (replacing an older copy there) and reopen from it.
        case install(URL)
    }

    /// The folder WizardOS installs into: ~/Applications.
    static func target(home: URL) -> URL {
        home.appendingPathComponent("Applications", isDirectory: true).appendingPathComponent(fileName, isDirectory: true)
    }

    /// True when this copy was opened straight from the download: Gatekeeper's translocated copy, or the DMG itself.
    static func isDownload(_ bundle: URL, readOnlyVolume: Bool) -> Bool {
        bundle.standardizedFileURL.path.contains("/AppTranslocation/") || readOnlyVolume
    }

    static func decide(_ f: Facts) -> Decision {
        guard isDownload(f.bundle, readOnlyVolume: f.readOnlyVolume) else { return .stay }
        // Another copy or the Host already runs, or an update is half way: change nothing (the behaviour before #250).
        guard !f.otherAppRunning, !f.hostRunning, !updateInFlightPhases.contains(f.updatePhase ?? "") else { return .stay }
        let target = target(home: f.home)
        guard target.standardizedFileURL.path != f.bundle.standardizedFileURL.path else { return .stay }
        if let installed = f.installedBuild, installed >= f.build { return .open(target) }
        return .install(target)
    }

    /// The temporary name the copy is made under, next to the target, so a half-made copy never has the app's name.
    static func stagingURL(for target: URL, pid: Int32) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".WizardOS-install-\(pid).app", isDirectory: true)
    }

    /// CFBundleVersion of the app at `bundle`, nil when missing or unreadable.
    static func build(of bundle: URL) -> Int? {
        guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let v = info["CFBundleVersion"] as? String else { return nil }
        return Int(v.trimmingCharacters(in: .whitespaces))
    }

    /// Copies `source` to `target` the safe way: `copy` makes the staging copy, `clearQuarantine` removes the download
    /// flag from it (so the installed copy opens without asking again), then an older `target` goes to the Trash
    /// (`trash` returns where it went) and the staging copy takes the name. Returns false and leaves `target` as it
    /// was on any failure.
    static func install(_ source: URL, to target: URL, pid: Int32, fileManager fm: FileManager = .default,
                        copy: (URL, URL) -> Bool, clearQuarantine: (URL) -> Bool, trash: (URL) -> URL?) -> Bool {
        let staging = stagingURL(for: target, pid: pid)
        do { try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true) } catch { return false }
        try? fm.removeItem(at: staging)
        guard copy(source, staging), build(of: staging) != nil else {
            try? fm.removeItem(at: staging)
            return false
        }
        _ = clearQuarantine(staging)
        var trashed: URL?
        if fm.fileExists(atPath: target.path) {
            guard let t = trash(target), !fm.fileExists(atPath: target.path) else {
                try? fm.removeItem(at: staging)
                return false
            }
            trashed = t
        }
        do { try fm.moveItem(at: staging, to: target) } catch {
            try? fm.removeItem(at: staging)
            if let trashed { try? fm.moveItem(at: trashed, to: target) }   // put the older copy back
            return false
        }
        return true
    }

    // MARK: One copy only (Miguel, 18 Dec 2026; Jan, 21 Dec 2026)
    //
    // Since 0.8.87 the DMG is the classic drag-to-Applications window (the app is Developer ID signed, notarized and
    // stapled, so /Applications starts it). Installs from before live in ~/Applications (the Install WizardOS package
    // and aiwizards.com/mac put them there), and a Mac that tried the October private MVP may still have
    // /Applications/Wizard MVP.app (build 1, same bundle id). Two copies fight: Spotlight, Launchpad, the Dock and Launch
    // Services may open the old one (Jan opened a fresh 0.8.90 DMG and got the October MVP's old download screen),
    // and the Host of one blocks the other ("another candidate's Host is running"). So every launch from /Applications
    // OR ~/Applications moves every OLDER copy with this bundle id in either folder, under either name, to the Trash
    // (Put Back still works), after asking anything still running from them (their window, their Wizard Host) to quit
    // normally. A copy that is NEWER than this one is opened instead, so older code never runs on newer data. Copies
    // anywhere else (Downloads, a mounted DMG, a developer's dist/, a translocated path) are never touched.

    /// The names an install may have left (Wizard MVP.app: the October MVP and updates from before 0.8.0).
    /// Uninstall (ResetPlan.appNames) removes the same names from the same two folders.
    static let homeCopyNames = ["WizardOS.app", "Wizard MVP.app"]

    static let systemApplications = URL(fileURLWithPath: "/Applications", isDirectory: true)

    /// The two Applications folders a copy may be retired from: /Applications and ~/Applications.
    static func applicationsFolders(home: URL, systemApplications: URL = systemApplications) -> [URL] {
        [systemApplications, home.appendingPathComponent("Applications", isDirectory: true)]
    }

    /// The Applications folder `bundle` sits directly in, nil for anywhere else (a subfolder, Downloads, a DMG,
    /// a translocated copy, the Trash).
    static func applicationsFolder(of bundle: URL, home: URL, systemApplications: URL = systemApplications) -> URL? {
        let parent = bundle.standardizedFileURL.deletingLastPathComponent().path
        return applicationsFolders(home: home, systemApplications: systemApplications)
            .first { $0.standardizedFileURL.path == parent }
    }

    /// Every place an older copy may sit under a known name (the caller adds what Launch Services knows, filtered by
    /// `applicationsFolder(of:)`, and keeps only bundles with this app's bundle id).
    static func homeCopyCandidates(home: URL, systemApplications: URL = systemApplications) -> [URL] {
        applicationsFolders(home: home, systemApplications: systemApplications).flatMap { dir in
            homeCopyNames.map { dir.appendingPathComponent($0, isDirectory: true) }
        }
    }

    struct HomeCopyFacts: Equatable {
        /// The running app bundle.
        var bundle: URL
        var home: URL
        /// This copy's CFBundleVersion.
        var build: Int
        /// WizardOS copies found (same bundle id) and their builds; copies outside the Applications folders are ignored.
        var copies: [URL: Int]
        var updatePhase: String?
        var systemApplications = WizardInstallLocation.systemApplications
    }

    enum HomeCopyDecision: Equatable {
        /// Nothing to do.
        case keep
        /// A newer WizardOS (or the same build in /Applications) exists: open that one instead of this copy.
        case open(URL)
        /// Move these copies to the Trash (path order), once nothing runs from them.
        case retire([URL])
    }

    /// True when the app runs from the main Applications folder (a Finder drag from the DMG), not translocated.
    static func runsFromSystemApplications(_ bundle: URL, systemApplications: URL) -> Bool {
        bundle.standardizedFileURL.deletingLastPathComponent().path == systemApplications.standardizedFileURL.path
    }

    static func homeCopies(_ f: HomeCopyFacts) -> HomeCopyDecision {
        // Only a copy that lives in /Applications or ~/Applications retires anything.
        guard applicationsFolder(of: f.bundle, home: f.home, systemApplications: f.systemApplications) != nil else { return .keep }
        // An app update half way points at a copy; leave every copy alone until it is done.
        guard !updateInFlightPhases.contains(f.updatePhase ?? "") else { return .keep }
        let mine = f.bundle.standardizedFileURL.path
        let others = f.copies.filter {
            $0.key.standardizedFileURL.path != mine
                && applicationsFolder(of: $0.key, home: f.home, systemApplications: f.systemApplications) != nil
        }
        guard !others.isEmpty else { return .keep }
        if let newest = others.max(by: { $0.value == $1.value ? $0.key.path > $1.key.path : $0.value < $1.value }),
           newest.value > f.build {
            return .open(newest.key)
        }
        // Same build in both folders: the /Applications copy (the DMG drag) is the one that stays.
        if !runsFromSystemApplications(f.bundle, systemApplications: f.systemApplications),
           let twin = others.filter({ $0.value == f.build && runsFromSystemApplications($0.key, systemApplications: f.systemApplications) })
               .map(\.key).sorted(by: { $0.path < $1.path }).first {
            return .open(twin)
        }
        return .retire(others.keys.sorted { $0.path < $1.path })
    }

    /// The WizardOS.app that contains a Wizard Host (`<app>.app/Contents/Library/LoginItems/Wizard Host.app`), so the
    /// Host's Open Wizard opens its own app, never whichever copy Launch Services picks by bundle id. nil when the
    /// Host doesn't sit inside an app (then the caller falls back to Launch Services).
    static func containingApp(ofHost host: URL) -> URL? {
        let parts = host.standardizedFileURL.pathComponents
        guard parts.count >= 5, parts[parts.count - 2] == "LoginItems", parts[parts.count - 3] == "Library",
              parts[parts.count - 4] == "Contents" else { return nil }
        let app = host.standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    /// A running WizardOS or Wizard Host whose bundle is in the Trash or gone from disk (an old copy already retired
    /// while it ran, e.g. an October MVP Host started at login). It blocks this copy's Host, so it is asked to quit.
    static func isStaleRunner(_ path: URL?, home: URL, exists: (String) -> Bool) -> Bool {
        guard let p = path?.standardizedFileURL.path else { return false }
        return p.hasPrefix(home.standardizedFileURL.path + "/.Trash/") || p.contains("/.Trashes/") || !exists(p)
    }

    /// Gatekeeper may run a quarantined copy in /Applications from a translocated, read-only path (it does when the
    /// copy was not made by a person's Finder drag, e.g. a script). That copy belongs in /Applications: return it so
    /// the app clears its quarantine and reopens it there, instead of installing a second copy into ~/Applications.
    static func translocatedFromApplications(bundle: URL, original: URL?, systemApplications: URL) -> URL? {
        guard bundle.standardizedFileURL.path.contains("/AppTranslocation/"), let original,
              runsFromSystemApplications(original, systemApplications: systemApplications),
              original.lastPathComponent == fileName else { return nil }
        return original
    }

    /// True when `path` (a running process's bundle) lives inside one of `copies`, e.g. its Wizard Host.
    static func runsFrom(_ path: URL?, _ copies: [URL]) -> Bool {
        guard let p = path?.standardizedFileURL.path else { return false }
        return copies.contains { c in
            let root = c.standardizedFileURL.path
            return p == root || p.hasPrefix(root + "/")
        }
    }
}
