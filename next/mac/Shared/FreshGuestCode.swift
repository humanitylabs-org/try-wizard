import Foundation

/// Whether a freshly downloaded WizardOS disk already carries the guest code this app bundles (try-wizard#390).
///
/// A fresh install used to apply the app's bundled code-only guest update (Contents/Resources/GuestUpdate) on every new
/// disk, up to 4 minutes of snapshot and maintenance boot, although the disk train rebuilds the disk from the same
/// try-wizard code the app is released from. The disk build now records what it carries (next/guest/guest-code.py:
/// `guestCode` {guest path: sha256} read back from the built rootfs, and `sourceTime`, the commit time of its source) in
/// the disk's manifest.json and the feed (os/latest.json). The app's runtime-bom.json lists the same files as
/// `overlay/<guest path>` with their sha256, and `sources.sourceTime`.
///
///   - `same`: every file the app would install is on the disk with the same bytes. Nothing to apply.
///   - `newer`: the disk was built from later code than the app (its source commit is newer) and carries every file the
///     app would install, some changed since: applying the app's would put older files back. Nothing to apply.
///   - nil: apply as before. The app carries files the disk lacks or has older, or the disk says nothing (every disk
///     published before #390), or the app's payload has no files.
enum WizardFreshGuestCode {
    enum Verdict: String, Equatable { case same, newer }

    static func verdict(bom: [String: Any], disk: [String: Any]) -> Verdict? {
        guard let files = bom["files"] as? [String: Any], let carried = disk["guestCode"] as? [String: Any] else { return nil }
        var wanted: [String: String] = [:]
        for (rel, hash) in files where rel.hasPrefix("overlay/") {
            guard let hash = hash as? String, !hash.isEmpty else { return nil }
            wanted[String(rel.dropFirst("overlay/".count))] = hash
        }
        guard !wanted.isEmpty else { return nil }
        var differs = false
        for (path, hash) in wanted {
            guard let onDisk = carried[path] as? String, !onDisk.isEmpty else { return nil }   // missing on the disk
            if onDisk != hash { differs = true }
        }
        if !differs { return .same }
        let appTime = number((bom["sources"] as? [String: Any])?["sourceTime"])
        let diskTime = number(disk["sourceTime"])
        if let appTime, let diskTime, diskTime > appTime { return .newer }
        return nil
    }

    /// The fresh-install marker (Updates/fresh-install.json) for the disk in place. `unpackedDisk` is the identity of the
    /// disk the install unpacked when that disk is the one in place (OSInstaller.finish); the marker keeps it as
    /// `manifestDisk`. A reinstall that kept the existing disk still moves in the new os/manifest.json, so without
    /// `manifestDisk` the manifest says nothing about the disk that boots.
    static func freshMarker(diskInPlace: String, unpackedDisk: String?) -> [String: Any] {
        var marker: [String: Any] = ["diskIdentity": diskInPlace, "state": "pending"]
        if let unpackedDisk, unpackedDisk == diskInPlace { marker["manifestDisk"] = unpackedDisk }
        return marker
    }

    /// The one decision for a fresh install: does the disk that will boot (`diskInPlace`) already carry the app's guest
    /// code? Only when the marker ties os/manifest.json (`manifest`) to that disk; otherwise nil (apply as before).
    static func verdict(bom: [String: Any], manifest: [String: Any], marker: [String: Any], diskInPlace: String?) -> Verdict? {
        guard let diskInPlace, marker["diskIdentity"] as? String == diskInPlace,
              marker["manifestDisk"] as? String == diskInPlace else { return nil }
        return verdict(bom: bom, disk: manifest)
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }
}
