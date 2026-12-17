import Foundation

/// What Reset WizardOS… erases, what it never touches and when it refuses (try-wizard#249).
///
/// Reset leaves the Mac as a first-time install sees it: this user's WizardOS data folder (with On this Mac, the local
/// Wizard's whole disk), its caches, web data, saved window state and both defaults domains. It never touches the
/// owner's files folder, anything in ~/Documents, any path outside ~/Library, or the optional Keychain backup key.
/// Pure decisions only: the caller lists the folders and passes resolved paths, so every rule here is testable.
enum WizardResetPlan {
    static let appBundleID = "org.humanitylabs.wizard.mvp"
    static let hostBundleID = "org.humanitylabs.wizard.mvp.host"
    /// Both defaults domains (`defaults delete`).
    static let domains = [appBundleID, hostBundleID]
    /// Folders in ~/Library whose entries named after the app (or the Host) belong to WizardOS.
    static let libraryFolders = ["Caches", "WebKit", "HTTPStorages", "Saved Application State"]
    /// The word the owner types to enable Erase and reset. Exact and case-sensitive.
    static let word = "RESET"

    static func confirms(_ typed: String) -> Bool { typed == word }

    /// An entry in one of `libraryFolders` that belongs to WizardOS: the bundle id itself or the bundle id followed by
    /// a dot (`….host`, `….savedState`, `….binarycookies`). `org.humanitylabs.wizard.mvpx` is someone else's.
    static func ownsEntry(_ name: String) -> Bool {
        name == appBundleID || name.hasPrefix(appBundleID + ".")
    }

    struct Facts: Equatable {
        /// The user's home folder (resolved).
        var home: URL
        /// WizardShared.supportDir, symlinks resolved (a DataHome override is respected here).
        var supportDir: URL
        /// The owner's files folder from files-folder.json (resolved), nil when none was chosen.
        var filesFolder: URL?
        /// Names inside supportDir (only used when the files folder sits inside it).
        var supportEntries: [String]
        /// Entry names found in each of `libraryFolders` (key = folder name).
        var libraryEntries: [String: [String]]
    }

    struct Plan: Equatable {
        /// Deleted, in this order.
        var delete: [URL]
        /// Left alone, with the reason (shown in logs; the sheet names the folders that are always kept).
        var keep: [Kept]
    }
    struct Kept: Equatable {
        var path: URL
        var reason: String
    }

    static func components(_ url: URL) -> [String] {
        url.standardizedFileURL.pathComponents.filter { $0 != "/" }
    }
    /// `inner` is `outer` or lies inside it (by path components, so /a/bc is not inside /a/b).
    static func isInside(_ inner: URL, _ outer: URL) -> Bool {
        let i = components(inner), o = components(outer)
        return i.count >= o.count && Array(i.prefix(o.count)) == o
    }

    static func plan(_ f: Facts) -> Plan {
        var delete: [URL] = []
        var keep: [Kept] = []
        let library = f.home.appendingPathComponent("Library", isDirectory: true)

        func refuse(_ url: URL) -> String? { refusal(url, f) }

        let support = f.supportDir.standardizedFileURL
        if let files = f.filesFolder, isInside(files, support), components(files).count > components(support).count {
            // An old choice put the files folder inside WizardOS's own folder: erase everything else in it.
            let holder = components(files)[components(support).count]
            for name in f.supportEntries.sorted() {
                let url = support.appendingPathComponent(name)
                if name == holder { keep.append(Kept(path: url, reason: "holds your files folder")); continue }
                if let why = refuse(url) { keep.append(Kept(path: url, reason: why)) } else { delete.append(url) }
            }
        } else if let why = refuse(support) {
            keep.append(Kept(path: support, reason: why))
        } else {
            delete.append(support)
        }

        for folder in libraryFolders {
            for name in (f.libraryEntries[folder] ?? []).sorted() where ownsEntry(name) {
                let url = library.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
                if let why = refuse(url) { keep.append(Kept(path: url, reason: why)) } else { delete.append(url) }
            }
        }
        return Plan(delete: delete, keep: keep)
    }

    /// Never delete a path that is, holds or lies inside the files folder or ~/Documents, or lies outside ~/Library.
    static func refusal(_ url: URL, _ f: Facts) -> String? {
        let library = f.home.appendingPathComponent("Library", isDirectory: true)
        let documents = f.home.appendingPathComponent("Documents", isDirectory: true)
        if let files = f.filesFolder, isInside(url, files) || isInside(files, url) { return "holds your files folder" }
        if isInside(url, documents) || isInside(documents, url) { return "is in Documents" }
        guard isInside(url, library), components(url).count >= components(library).count + 2 else {
            return "is outside your Library folder"
        }
        return nil
    }

    // MARK: Uninstall WizardOS… (Miguel, 17 Dec 2026)
    //
    // macOS has no hook when an app is dragged to the Trash, so the app offers Uninstall WizardOS…. It removes exactly
    // what `curl -fsSL https://aiwizards.com/mac | bash -s uninstall` (aiwizards.com public/mac.sh) removes:
    //   ~/Library/Application Support/Wizard MVP and …/Wizard, ~/Library/{Caches,WebKit,HTTPStorages}/<id>*,
    //   ~/Library/Saved Application State/<id>.savedState, both defaults domains,
    //   ~/Applications/WizardOS.app, ~/Applications/Wizard MVP.app, /Applications/WizardOS.app, /Applications/Wizard MVP.app
    // plus the Add to Dock launchers (~/Applications/Wizard Apps), which only open WizardOS. The ~/Library part goes
    // through the same eraser and safety rules as Reset; the apps go to the Trash (Finder's Put Back still works).

    /// The old Wizard app's data folder (mac.sh erases it too).
    static let legacySupportName = "Wizard"
    /// App bundles and folders mac.sh uninstall removes outside ~/Library, as names in ~/Applications and /Applications.
    static let appNames = ["WizardOS.app", "Wizard MVP.app"]
    static let dockLaunchersFolder = "Wizard Apps"

    /// Reset's plan plus the legacy data folder, under the same refusal rules.
    static func uninstallPlan(_ f: Facts) -> Plan {
        var p = plan(f)
        let legacy = f.home.appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(legacySupportName, isDirectory: true)
        if legacy.standardizedFileURL != f.supportDir.standardizedFileURL {
            if let why = refusal(legacy, f) { p.keep.append(Kept(path: legacy, reason: why)) } else { p.delete.append(legacy) }
        }
        return p
    }

    /// What Uninstall moves to the Trash: the running copy first, then every copy mac.sh removes, then the Dock
    /// launchers. Only `.app` bundles and the launchers folder, never anything else; duplicates dropped.
    static func uninstallTrash(home: URL, running: URL, systemApplications: URL = URL(fileURLWithPath: "/Applications", isDirectory: true)) -> [URL] {
        let userApps = home.appendingPathComponent("Applications", isDirectory: true)
        var out: [URL] = []
        var seen = Set<String>()
        func add(_ u: URL) {
            let k = u.standardizedFileURL.path
            guard !seen.contains(k) else { return }
            seen.insert(k); out.append(u.standardizedFileURL)
        }
        if running.pathExtension == "app", !running.path.contains("/.Trash/"), !running.path.hasPrefix("/Volumes/") { add(running) }
        for dir in [userApps, systemApplications] { for n in appNames { add(dir.appendingPathComponent(n, isDirectory: true)) } }
        add(userApps.appendingPathComponent(dockLaunchersFolder, isDirectory: true))
        return out
    }

    /// The one confirmation's text: what goes, what stays.
    static func uninstallWarning(localWizard: Bool, filesFolder: String?, name: String = "WizardOS") -> String {
        var gone = ["• the \(name) app and its Dock app icons (moved to the Trash)",
                    "• this Mac's \(name) data, settings, sign-ins and caches"]
        if localWizard { gone.append("• the Wizard on this Mac: its whole disk, with its chats, apps and memory") }
        let kept = ["• any Wizard on another computer or server you connect to",
                    "• your files folder\(filesFolder.map { " (\($0))" } ?? ", such as ~/Wizard")",
                    "• your backups, and the backup key saved in Keychain",
                    "• anything in your Documents folder"]
        return "Removed:\n" + gone.joined(separator: "\n") + "\n\nNot touched:\n" + kept.joined(separator: "\n")
            + "\n\n\(name) stops, quits and is gone. This can't be undone."
    }

    /// What is running that a reset must not cut short. nil = reset may go ahead.
    struct Activity: Equatable {
        var backup = false        // a backup, restore, undo or "Make This My Active Wizard" switch-over
        var appUpdate = false     // a WizardOS app update or guest upgrade in progress
        var hostUpdate = false    // the Host is updating WizardOS or applying a guest update
        var installing = false    // WizardOS is being downloaded or installed on this Mac
        var recording = false     // a meeting or voice recording
        var foreignHost = false   // a Wizard Host from another copy of the app is running
        var appRunning = false    // (Host menu only) the WizardOS app is open
    }

    static func refusal(_ a: Activity, name: String = "WizardOS") -> String? {
        if a.backup { return "A backup, restore or switch-over is running. Reset \(name) after it finishes." }
        if a.appUpdate || a.hostUpdate { return "\(name) is updating. Reset it after the update finishes." }
        if a.installing { return "\(name) is being installed on this Mac. Reset it after the install finishes." }
        if a.recording { return "A recording is running. Stop it first, then reset \(name)." }
        if a.foreignHost {
            return "Another copy of \(name) is running its Wizard Host on this Mac. Quit it from its menu-bar icon, then try again."
        }
        if a.appRunning { return "\(name) is open. Reset it from the \(name) menu in the app, or quit the app first." }
        return nil
    }

    /// Step 1's text: exactly what goes and what stays.
    static func warning(localWizard: Bool, filesFolder: String?, name: String = "WizardOS") -> String {
        var gone = ["• this Mac's \(name) app data, settings, sign-ins and caches"]
        if localWizard { gone.append("• the Wizard on this Mac: its whole disk, with its chats, apps and memory") }
        var kept = ["• any Wizard on another computer or server you connect to",
                    "• your files folder\(filesFolder.map { " (\($0))" } ?? ", such as ~/Wizard")",
                    "• your backups, and the backup key saved in Keychain",
                    "• anything in your Documents folder"]
        if !localWizard { kept.insert("• (there is no Wizard on this Mac to erase)", at: 0) }
        return "Erased:\n" + gone.joined(separator: "\n") + "\n\nNot touched:\n" + kept.joined(separator: "\n")
            + "\n\n\(name) then quits and opens next time like on a new Mac. This can't be undone."
    }

    /// Runs detached once the app (and the Host) have gone, so nothing writes the data back on its way out.
    /// `sh -c script wizard-reset <pids> <path>...`: waits up to 3 minutes for every pid to exit (and erases
    /// nothing if one doesn't), deletes the paths and both defaults domains, then checks for 6 s that nothing came
    /// back (deleting again if it did). Tools are looked up on PATH (the app sets /usr/bin:/bin:/usr/sbin).
    static let helperScript = """
    pids=$1; shift
    for p in $pids; do
      n=0
      while kill -0 "$p" 2>/dev/null; do
        n=$((n+1))
        if [ $n -gt 900 ]; then logger -t wizard-reset "process $p did not exit; nothing erased"; exit 3; fi
        sleep 0.2
      done
    done
    for round in 1 2 3 4; do
      for t in "$@"; do rm -rf -- "$t"; done
      for d in \(domains.joined(separator: " ")); do
        defaults delete "$d" >/dev/null 2>&1
        defaults -currentHost delete "$d" >/dev/null 2>&1
      done
      sleep 2
      left=0
      for t in "$@"; do if [ -e "$t" ] || [ -L "$t" ]; then left=1; fi; done
      if [ $left = 0 ] && [ $round -ge 3 ]; then logger -t wizard-reset "erased"; exit 0; fi
    done
    logger -t wizard-reset "some WizardOS data could not be erased"
    exit 4
    """
}
