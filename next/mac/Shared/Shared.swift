import Foundation
import Darwin

/// Contract shared by the Wizard app (front end) and Wizard Host (back-end runner).
enum WizardShared {
    static let hostBundleID = "org.humanitylabs.wizard.mvp.host"
    static let appBundleID = "org.humanitylabs.wizard.mvp"

    /// Mac loopback ports bridged into WizardOS over vsock.
    static let uxPort: UInt16 = 48023      // -> guest 8923 -> the wizard-shell app (Agent Service + Wizard UX)
    static let setupPort: UInt16 = 48030   // -> guest 8930 (front door / onboarding)
    static let guestUXPort: UInt32 = 8923
    static let guestSetupPort: UInt32 = 8930
    static let guestControlPort: UInt32 = 9100
    static let hostOpenURLPort: UInt32 = 9101
    static let devShellPort: UInt16 = 48000       // -> guest 9200, only when `dev-shell` exists (QA)
    static let guestDevShellPort: UInt32 = 9200
    static var devShell: Bool { FileManager.default.fileExists(atPath: supportDir.appendingPathComponent("dev-shell").path) }
    /// The WizardOS disk stack every Runtipi-based disk names in its manifest (next/guest/build-image.sh).
    static let runtipiStack = "wizard-os-0.2-runtipi"
    /// True when a disk manifest's "a.b.c" version is at or above `minimum` (try-wizard#266: disks newer than 0.4.0).
    static func diskVersion(_ version: String?, atLeast minimum: [Int]) -> Bool {
        guard let version else { return false }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count == 3, version.split(separator: ".", omittingEmptySubsequences: false).count == 3,
              parts.allSatisfy({ $0 >= 0 }) else { return false }
        return !parts.lexicographicallyPrecedes(minimum)
    }
    private static var validatedGuestPayload: (app: String, nonce: String, url: URL)?
    static var guestUpdatePayload: URL? {
        let journal = WizardUpdate.json(WizardUpdate.journal)
        guard journal["phase"] as? String == "guest-activating", journal["dataHome"] as? String == supportDir.path,
              let path = journal["appPath"] as? String else { return nil }
        let app = URL(fileURLWithPath: path)
        let nonce = journal["nonce"] as? String ?? ""
        if journal["kind"] as? String == "legacy-cold" {
            guard journal["diskIdentity"] as? String == diskIdentity,
                  let release = try? WizardRelease.read(app),
                  journal["releaseID"] as? String == release.releaseID else { return nil }
        }
        if let cached = validatedGuestPayload, cached.app == path, cached.nonce == nonce { return cached.url }
        guard let release = try? WizardRelease.read(app), release.guestPatch == "mac-stack-v1",
              (try? release.validate(app)) != nil else { return nil }
        let payload = app.appendingPathComponent("Contents/Resources/GuestUpdate")
        validatedGuestPayload = (path, nonce, payload)
        return payload
    }

    static var legacyBootstrapNeeded: Bool {
        guard osInstalled else { return false }
        let manifest = WizardUpdate.json(osDir.appendingPathComponent("manifest.json"))
        // 0.4.0 and every newer standard-install disk (try-wizard#266) already run the current stack.
        if diskVersion(manifest["version"] as? String, atLeast: [0, 4, 0]) { return false }
        let receipt = WizardUpdate.json(WizardUpdate.dir.appendingPathComponent("legacy-complete.json"))
        let modern = WizardUpdate.json(WizardUpdate.dir.appendingPathComponent("guest-receipt.json"))
        return !WizardDiskIdentity.completed(receipt, modern: modern, journal: WizardUpdate.json(WizardUpdate.journal),
                                             disk: osDir.appendingPathComponent("disk.img"), home: supportDir)
    }
    static var diskIdentity: String {
        WizardDiskIdentity.read(osDir.appendingPathComponent("disk.img")) ?? "unknown"
    }
    static var coldBootstrapToken: String? {
        let j = WizardUpdate.json(WizardUpdate.journal)
        guard j["kind"] as? String == "legacy-cold", j["phase"] as? String == "guest-activating",
              j["diskIdentity"] as? String == diskIdentity,
              let token = j["nonce"] as? String, UUID(uuidString: token) != nil,
              guestUpdatePayload != nil else { return nil }
        return token
    }
    static var supportDir: URL {
        // Pin the runner to the launching App's exact DataHome. Suite-only preference
        // lookup is not a reliable handoff across an NSWorkspace login-item launch.
        if Bundle.main.bundleIdentifier == hostBundleID,
           let i = CommandLine.arguments.firstIndex(of: "--wizard-data-home"), i + 1 < CommandLine.arguments.count,
           CommandLine.arguments[i + 1].hasPrefix("/") {
            return URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
        }
        // Dedicated internal-test identity; never opens or migrates the daily Wizard VM.
        let defaults = Bundle.main.bundleIdentifier == appBundleID ? UserDefaults.standard : UserDefaults(suiteName: appBundleID)
        if let p = defaults?.string(forKey: "DataHome"), p.hasPrefix("/") {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Wizard MVP", isDirectory: true)
    }
    static var osDir: URL { supportDir.appendingPathComponent("os", isDirectory: true) }
    /// Switch `VMResources` (try-wizard#434, off by default), read from the App's defaults in both App and Host:
    /// `defaults write org.humanitylabs.wizard.mvp VMResources -bool YES`. Off: the Host's sizes never change.
    static var vmResourcesOn: Bool {
        let defaults = Bundle.main.bundleIdentifier == appBundleID ? UserDefaults.standard : UserDefaults(suiteName: appBundleID)
        return defaults?.bool(forKey: "VMResources") ?? false
    }
    /// Switch `EncryptionCheck` (try-wizard#494, off by default): `defaults write org.humanitylabs.wizard.mvp EncryptionCheck -bool YES`.
    /// Off: no warning in the window, and WizardOS is told nothing about this Mac's encryption.
    static var encryptionCheckOn: Bool {
        let defaults = Bundle.main.bundleIdentifier == appBundleID ? UserDefaults.standard : UserDefaults(suiteName: appBundleID)
        return defaults?.bool(forKey: WizardMacEncryption.switchKey) ?? false
    }
    /// Switch `RunAlwaysOn` (try-wizard#453, off by default): `defaults write org.humanitylabs.wizard.mvp RunAlwaysOn -bool YES`.
    /// Off: no Settings section, no offer, no pmset or launchd change; Wizard Host starts the way it always did.
    static var alwaysOnOn: Bool {
        let defaults = Bundle.main.bundleIdentifier == appBundleID ? UserDefaults.standard : UserDefaults(suiteName: appBundleID)
        return defaults?.bool(forKey: "RunAlwaysOn") ?? false
    }
    /// Switch `TailscaleUpdate` (try-wizard#461, off by default): `defaults write org.humanitylabs.wizard.mvp TailscaleUpdate -bool YES`.
    /// Off: the Mac's WizardOS update never runs the guest's Tailscale step; Tailscale stays as the image installed it.
    static var tailscaleUpdateOn: Bool {
        let defaults = Bundle.main.bundleIdentifier == appBundleID ? UserDefaults.standard : UserDefaults(suiteName: appBundleID)
        return defaults?.bool(forKey: "TailscaleUpdate") ?? false
    }
    /// Run 24/7's saved state (Shared/AlwaysOn.swift `Saved`): on, and pmset's values before it changed them.
    static var alwaysOnFile: URL { supportDir.appendingPathComponent("always-on.json") }
    /// The owner's VM size (Shared/VMResources.swift), read by the Host at every VM start.
    static var vmResourcesFile: URL { supportDir.appendingPathComponent("vm-resources.json") }
    static var logsDir: URL { supportDir.appendingPathComponent("logs", isDirectory: true) }
    static var statusFile: URL { supportDir.appendingPathComponent("host-status.json") }

    /// The Mac folder shared into WizardOS as its user-files folder (Runtipi media root). Chosen on first run;
    /// nil = not chosen yet (the guest then keeps files on its own disk).
    static let filesShareTag = "wizard-files"
    static var filesFolderFile: URL { supportDir.appendingPathComponent("files-folder.json") }
    // User-created files belong in a Finder-visible folder. The suggestion is ~/Wizard, in the home folder and
    // outside macOS's protected folders (Documents, Desktop, Downloads), so sharing it into the VM shows no
    // "access files in your Documents folder" prompt (try-wizard#103). Changing this suggestion never changes a
    // persisted files-folder.json or moves an existing user's files.
    static var defaultFilesFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Wizard", isDirectory: true)
    }
    /// The raw saved choice, for display and for knowing a choice was made. Never mount or open it from here:
    /// use `activeSharedFolder`, which leaves out the old builds' automatic Documents share (try-wizard#109).
    static var filesFolder: URL? {
        guard let saved = savedFilesFolder else { return nil }
        return URL(fileURLWithPath: saved.path, isDirectory: true)
    }
    /// What files-folder.json says. Reads only that file in Wizard's own data folder, never the shared folder.
    static var savedFilesFolder: (path: String, explicit: Bool)? {
        guard let d = try? Data(contentsOf: filesFolderFile),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let p = o["path"] as? String, !p.isEmpty else { return nil }
        return (p, o["explicit"] as? Bool == true)
    }
    /// Older builds saved ~/Documents/Wizard MVP into files-folder.json by themselves at first run, without a
    /// marker, and mounting it at every boot made macOS ask for Documents access (try-wizard#109). A saved share
    /// that ends in Documents/Wizard MVP and has no `"explicit": true` marker is that automatic leftover. Decided
    /// from the string alone (trailing slashes, `.`/`..`, letter case and a symlinked home spelling all match),
    /// so the decision never creates, stats or opens anything under Documents.
    static func isLegacyAutoShare(path: String, explicit: Bool) -> Bool {
        guard !explicit else { return false }
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part.lowercased())
        }
        return parts.count >= 3 && Array(parts.suffix(2)) == ["documents", "wizard mvp"]
    }
    /// The ONE folder the VM may mount at boot, Show Wizard Files in Finder may open, and the blocked-folder
    /// message may name: the saved share, minus an unmarked legacy automatic one. nil = the guest uses its own
    /// disk. files-folder.json itself is never rewritten or removed.
    static var activeSharedFolder: URL? {
        guard let saved = savedFilesFolder, !isLegacyAutoShare(path: saved.path, explicit: saved.explicit) else { return nil }
        return URL(fileURLWithPath: saved.path, isDirectory: true)
    }
    /// A share is saved but deliberately not connected (the old automatic Documents default).
    static var legacyAutoShareIgnored: Bool { savedFilesFolder != nil && activeSharedFolder == nil }
    /// Only an owner's own sharing action calls this, so the saved choice carries the explicit marker.
    static func setFilesFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let d = try JSONSerialization.data(withJSONObject: ["path": url.path, "explicit": true], options: [.prettyPrinted, .sortedKeys])
        try d.write(to: filesFolderFile, options: .atomic)
    }

    static var localSetupURL: URL { URL(string: "http://127.0.0.1:\(setupPort)/")! }
    static var localHealthURL: URL { URL(string: "http://127.0.0.1:\(setupPort)/healthz")! }
    static var localUXHealthURL: URL { URL(string: "http://127.0.0.1:\(uxPort)/wizard/health")! }

    /// Whose Wizard answers on this Mac's Wizard ports, from this user's host-status.json (try-wizard#234).
    static var loopbackAccess: WizardLoopback.Access {
        WizardLoopback.access(status: WizardUpdate.json(statusFile), alive: { kill($0, 0) == 0 })
    }

    /// Ready = this user's own Host holds the Wizard ports (another macOS user's Wizard may answer on them,
    /// try-wizard#234) AND the front door AND the Wizard UX server both answer.
    static func probeReady(_ done: @escaping (Bool) -> Void) {
        guard loopbackAccess == .ours else { done(false); return }
        func check(_ url: URL, _ next: @escaping (Bool) -> Void) {
            var req = URLRequest(url: url); req.timeoutInterval = 1
            req.cachePolicy = .reloadIgnoringLocalCacheData
            URLSession.shared.dataTask(with: req) { _, resp, _ in
                next((resp as? HTTPURLResponse)?.statusCode == 200)
            }.resume()
        }
        check(localHealthURL) { ok in
            guard ok else { done(false); return }
            check(localUXHealthURL, done)
        }
    }

    static var osInstalled: Bool {
        let fm = FileManager.default
        return ["manifest.json", "boot/vmlinux", "boot/initrd", "disk.img"].allSatisfy {
            fm.fileExists(atPath: osDir.appendingPathComponent($0).path)
        }
    }
}
