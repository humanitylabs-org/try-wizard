import Foundation

/// Robert's Mac onboarding (James-approved, 27 Dec 2026), screens 01 and 02.
///
/// 01 "Welcome to WizardOS" says what the Wizard is and offers "Set up on this Mac"; the disk space and install details
/// moved to 02, "Ready to install WizardOS", which names the drive and says the free space needed and the installed
/// size before anything downloads. Both numbers are the ones the installer already uses: the free space is the rule
/// WizardOSInstaller.checkFreeSpace applies just before the download (everything installed, plus the download kept
/// until it is unpacked, plus 1 GiB, and never less than 16 GiB), and the installed size is the feed's total
/// (WizardOS plus what downloads in the background, e.g. voice).
public enum WizardInstallReady {
    public static let welcomeTitle = "Welcome to WizardOS"
    /// Welcome copy, Robert's two lines; the second ends with the "How it works" link.
    public static let welcomeLine1 = "Your Wizard is an AI assistant that lives in a private space on your Mac."
    public static let welcomeLine2 = "It only sees what you share."
    public static let howItWorks = "How it works"
    /// No dedicated explainer page exists yet; aiwizards.com's "How it works" section is the best one.
    public static let howItWorksURL = "https://www.aiwizards.com/#process"
    public static let setUpButton = "Set up on this Mac"
    public static let connectLink = "Connect to an existing Wizard"

    public static let title = "Ready to install WizardOS"
    public static let installButton = "Install"
    public static let changeLocation = "Change location"
    /// The data folder's name inside a location the owner picks with Change location.
    public static let folderName = "Wizard MVP"

    /// Free space the install needs, the same rule checkFreeSpace applies (its error message says the same number).
    public static func freeSpaceNeeded(install: Int64) -> Int64 { max(install + (1 << 30), 16 << 30) }

    public static func gb(_ b: Int64) -> String { String(format: "%.1f GB", Double(b) / 1e9) }

    /// "Installs to Macintosh HD. Needs about 22 GB free.\nUses about 17.4 GB once installed."
    /// Without the feed (offline, or still loading) only the drive is named; the installer still checks the space.
    public static func text(drive: String, installBytes: Int64?, downloadBytes: Int64?) -> String {
        let first = "Installs to \(drive)."
        guard let installBytes, installBytes > 0 else { return first }
        let need = freeSpaceNeeded(install: installBytes + max(downloadBytes ?? 0, 0))
        return first + " Needs about \(Int((Double(need) / 1e9).rounded())) GB free.\n"
            + "Uses about \(gb(installBytes)) once installed."
    }

    /// The volume a path is on (the nearest existing folder up from it), by its Finder name, e.g. "Macintosh HD".
    public static func driveName(of url: URL) -> String? {
        var probe = url.resolvingSymlinksInPath()
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe = probe.deletingLastPathComponent() }
        var values = try? probe.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeNameKey, .volumeURLKey])
        // The home folder is on the startup disk's Data volume ("Macintosh HD - Data"); Finder calls it the startup
        // disk ("Macintosh HD"), so say that.
        if values?.volume?.path == "/System/Volumes/Data" {
            values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeNameKey, .volumeURLKey])
        }
        var name = values?.volumeLocalizedName ?? values?.volumeName
        if let n = name, n.hasSuffix(" - Data") { name = String(n.dropLast(" - Data".count)) }
        return (name?.isEmpty ?? true) ? nil : name
    }
}
