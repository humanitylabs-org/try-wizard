import Foundation

/// Where WizardOS installs itself (try-wizard#250).
///
/// The Mac app is ad-hoc signed and not notarized until the Apple Developer ID exists (wizard-os#680). On some Macs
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
}
