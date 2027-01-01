import Foundation

/// Asks macOS what WizardMacEncryption needs (try-wizard#494). Read-only, no admin rights, no password. Call it off the
/// main thread: a drive that doesn't answer can hold `statfs`, and each tool may take its few seconds.
enum WizardMacEncryptionReader {
    static func read() -> WizardMacEncryption.Report {
        // Before the install these are where WizardOS will go. No shared folder = the files are in the disk image.
        var places = [place(.wizard, WizardShared.supportDir.path)]
        if let folder = WizardShared.activeSharedFolder { places.append(place(.files, folder.path)) }
        return WizardMacEncryption.report(
            fileVault: WizardAlwaysOn.parseFileVault(run("/usr/bin/fdesetup", ["status"])),
            startupName: FileManager.default.displayName(atPath: "/"), places: places,
            info: { Data(run("/usr/sbin/diskutil", ["info", "-plist", $0]).utf8) })
    }

    /// The mount point that holds `path`, or its nearest folder that exists. A path on a drive that isn't plugged in
    /// ends at /Volumes, which is the Mac's own disk: that says nothing about the drive.
    private static func place(_ holding: WizardMacEncryption.Holding, _ path: String) -> WizardMacEncryption.Place {
        var at = URL(fileURLWithPath: path).standardizedFileURL
        var fs = statfs()
        while statfs(at.path, &fs) != 0, at.path != "/" { at.deleteLastPathComponent() }
        guard at.path != "/Volumes" else { return .init(holding: holding, path: path, mount: nil) }
        let mount = withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return .init(holding: holding, path: path, mount: mount.isEmpty ? nil : mount)
    }

    private static func run(_ tool: String, _ args: [String]) -> String {
        WizardBoundedProcess.run(tool, args, timeout: 10).output
    }
}
