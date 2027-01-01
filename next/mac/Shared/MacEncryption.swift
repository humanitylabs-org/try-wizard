import Foundation

/// Is this Mac's Wizard readable by whoever takes the Mac? (try-wizard#494, switch `EncryptionCheck`, off by default:
/// `defaults write org.humanitylabs.wizard.mvp EncryptionCheck -bool YES`.) The rules, with no system calls: which drive
/// holds what, whether that drive is covered, the one warning the window shows and what Wizard Host tells WizardOS for
/// Health. Shared/MacEncryptionReader.swift asks macOS; how it fits together is in next/mac/ENCRYPTION.md.
enum WizardMacEncryption {
    static let switchKey = "EncryptionCheck"

    /// What a drive holds. The disk image, its copies from before an update, the logs and the downloads all live in the
    /// Wizard data folder, so one place stands for them.
    enum Holding: String, CaseIterable { case wizard, files }

    struct Volume: Equatable {
        var name: String
        /// Where it is mounted ("/" for the Mac's own disk); empty when the drive isn't there right now.
        var mount: String
        var holds: [Holding]
        /// The Mac's own disk, the one FileVault is for.
        var startup: Bool
        /// nil = macOS couldn't say (a network drive, a drive that isn't plugged in).
        var encrypted: Bool?
    }

    struct Report: Equatable {
        /// `fdesetup status`; nil = it said neither On nor Off.
        var fileVault: Bool?
        var volumes: [Volume]
    }

    /// One place to check: `mount` is the mount point that holds it, nil when its drive isn't there.
    struct Place: Equatable {
        var holding: Holding
        var path: String
        var mount: String?
    }

    /// macOS splits the Mac's own disk in a system and a data volume; FileVault covers the pair.
    static func isStartup(_ mount: String) -> Bool { mount == "/" || mount.hasPrefix("/System/Volumes/") }

    /// The drive a path names when that drive isn't plugged in: /Volumes/<name>/… → <name>.
    static func driveName(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count > 1 && parts[0] == "Volumes" ? parts[1] : "another drive"
    }

    /// `diskutil info -plist <mount>` → the drive's name and whether taking the drive gives nothing away. `FileVault` is
    /// true for a volume locked with a password, external ones too. `Encryption` is not enough when both are there: on Apple
    /// silicon and T2 Macs it is also true for an internal volume that unlocks by itself. exFAT and the like have neither
    /// key: nothing encrypts them. A network drive gives an error, so nobody claims anything about it.
    static func parseDiskutil(_ data: Data?) -> (name: String?, encrypted: Bool?) {
        guard let data, let o = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              o["Error"] as? Bool != true else { return (nil, nil) }
        let name = (o["VolumeName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard o["MountPoint"] is String else { return (name, nil) }
        return (name, o["FileVault"] as? Bool ?? o["Encryption"] as? Bool ?? false)
    }

    /// Joins the places by drive, in order. `info` is asked only for drives other than the Mac's own.
    static func report(fileVault: Bool?, startupName: String, places: [Place], info: (String) -> Data?) -> Report {
        var volumes: [Volume] = []
        func add(_ holding: Holding, key: String, _ make: () -> Volume) {
            if let i = volumes.firstIndex(where: { ($0.mount.isEmpty ? $0.name : $0.mount) == key }) {
                if !volumes[i].holds.contains(holding) { volumes[i].holds.append(holding) }
            } else { volumes.append(make()) }
        }
        for p in places {
            guard let mount = p.mount else {
                let name = driveName(p.path)
                add(p.holding, key: name) { Volume(name: name, mount: "", holds: [p.holding], startup: false, encrypted: nil) }
                continue
            }
            if isStartup(mount) {
                add(p.holding, key: "/") { Volume(name: startupName, mount: "/", holds: [p.holding], startup: true, encrypted: fileVault) }
            } else {
                add(p.holding, key: mount) {
                    let d = parseDiskutil(info(mount))
                    return Volume(name: d.name ?? (mount as NSString).lastPathComponent, mount: mount, holds: [p.holding],
                                  startup: false, encrypted: d.encrypted)
                }
            }
        }
        return Report(fileVault: fileVault, volumes: volumes)
    }

    // MARK: The warning

    enum Fix: Equatable { case fileVault, showDrive(String) }
    struct Warning: Equatable { var text: String; var button: String; var fix: Fix }

    static let fileVaultOff = "Your Mac isn't encrypted, so anyone who takes it can read your Wizard. Turn on FileVault."
    static let fileVaultButton = "Open FileVault Settings"
    static let driveButton = "Show Drive in Finder"

    /// The one warning, or nil when there is nothing to say. Only a clear "not encrypted" warns: what macOS couldn't
    /// tell is Health's to report. `choseOff`: the owner turned FileVault off himself for Run 24/7 (#453), after being
    /// told what that means, so the card doesn't ask him to undo it.
    static func warning(_ r: Report, choseOff: Bool = false) -> Warning? {
        let open = r.volumes.filter { !$0.startup && $0.encrypted == false }
        if r.fileVault == false, !choseOff {
            let also = open.isEmpty ? "" : " \(names(open)) \(open.count == 1 ? "isn't" : "aren't") encrypted either."
            return Warning(text: fileVaultOff + also, button: fileVaultButton, fix: .fileVault)
        }
        guard let first = open.first else { return nil }
        let what = open.contains { $0.holds.contains(.wizard) } ? "your Wizard" : "your Wizard's files"
        let (verb, them) = open.count == 1 ? ("isn't", "it") : ("aren't", "them")
        return Warning(text: "\(names(open)) \(verb) encrypted, so anyone who takes \(them) can read \(what). "
                           + "Encrypt \(them) in Finder, or use an encrypted drive.",
                       button: driveButton, fix: .showDrive(first.mount))
    }

    private static func names(_ v: [Volume]) -> String {
        (v.count == 1 ? "The drive " : "The drives ") + v.map { "“\($0.name)”" }.joined(separator: " and ")
    }

    // MARK: What WizardOS is told (Health)

    /// /run/wizard-host/disk.json in the guest, which the App Manager reads (wizard-app-manager wam/disk.py).
    static func payload(_ r: Report) -> Data {
        func word(_ b: Bool?) -> String { b.map { $0 ? "on" : "off" } ?? "unknown" }
        let volumes: [[String: Any]] = r.volumes.map {
            ["name": String($0.name.prefix(80)), "holds": $0.holds.map(\.rawValue), "startup": $0.startup,
             "encrypted": $0.encrypted.map { $0 as Any } ?? NSNull()]
        }
        return (try? JSONSerialization.data(withJSONObject: ["filevault": word(r.fileVault), "volumes": volumes],
                                            options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    /// The control channel's one line (next/guest wizard-ctl `host-disk`): base64, so a drive's name can hold anything.
    static func command(_ r: Report) -> String { "host-disk " + payload(r).base64EncodedString() }
    /// The switch went off while WizardOS runs: take the facts away again.
    static let clearCommand = "host-disk -"
    static func accepted(_ reply: Data?) -> Bool {
        reply.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["ok"] as? Bool == true
    }
}
