import XCTest
@testable import WizardMacEncryption

/// try-wizard#494: which drive holds the Wizard, whether it is covered, the one warning and what WizardOS is told.
final class MacEncryptionTests: XCTestCase {
    typealias E = WizardMacEncryption

    /// The keys `diskutil info -plist` gives (macOS 26): an APFS volume, locked with a password or not.
    private func apfs(_ name: String, fileVault: Bool, encryption: Bool? = nil) -> Data {
        plist(["VolumeName": name, "FilesystemType": "apfs", "MountPoint": "/Volumes/\(name)",
               "FileVault": fileVault, "Encryption": encryption ?? fileVault])
    }
    private func plist(_ o: [String: Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList: o, format: .xml, options: 0) }

    private func report(_ fileVault: Bool?, wizard: String? = "/System/Volumes/Data", files: String? = "/System/Volumes/Data",
                        info: @escaping (String) -> Data? = { _ in nil }) -> E.Report {
        E.report(fileVault: fileVault, startupName: "Macintosh HD",
                 places: [.init(holding: .wizard, path: wizard ?? "/Volumes/Gone/Wizard", mount: wizard),
                          .init(holding: .files, path: files ?? "/Volumes/Gone/Files", mount: files)], info: info)
    }

    func testFileVaultCoversTheMacsOwnDisk() {
        let r = report(true, info: { XCTFail("asked diskutil about \($0)"); return nil })
        XCTAssertEqual(r.volumes, [.init(name: "Macintosh HD", mount: "/", holds: [.wizard, .files], startup: true, encrypted: true)])
        XCTAssertNil(E.warning(r))
    }

    func testFileVaultOffGivesTheOneWarningWithItsButton() {
        let w = E.warning(report(false))
        XCTAssertEqual(w?.text, "Your Mac isn't encrypted, so anyone who takes it can read your Wizard. Turn on FileVault.")
        XCTAssertEqual(w?.fix, .fileVault)
    }

    func testAnUnencryptedExternalDriveWarnsWithFileVaultOn() {
        let files = E.warning(report(true, files: "/Volumes/T7", info: { _ in self.apfs("T7", fileVault: false) }))
        XCTAssertEqual(files?.text, "The drive “T7” isn't encrypted, so anyone who takes it can read your Wizard's files. "
                       + "Encrypt it in Finder, or use an encrypted drive.")
        XCTAssertEqual(files?.fix, .showDrive("/Volumes/T7"))
        let both = report(true, wizard: "/Volumes/T7", files: "/Volumes/T7", info: { _ in self.apfs("T7", fileVault: false) })
        XCTAssertEqual(both.volumes.count, 1)
        XCTAssertTrue(E.warning(both)!.text.contains("can read your Wizard. "))
    }

    func testAnEncryptedExternalDriveIsFine() {
        XCTAssertNil(E.warning(report(true, files: "/Volumes/T7", info: { _ in self.apfs("T7", fileVault: true) })))
    }

    func testBothOpenIsStillOneWarning() {
        let w = E.warning(report(false, files: "/Volumes/T7", info: { _ in self.apfs("T7", fileVault: false) }))
        XCTAssertEqual(w?.text, E.fileVaultOff + " The drive “T7” isn't encrypted either.")
        XCTAssertEqual(w?.fix, .fileVault)
    }

    func testAnExternalDriveDoesNotHideFileVaultBeingOff() {
        let r = report(false, wizard: "/Volumes/T7", files: "/Volumes/T7", info: { _ in self.apfs("T7", fileVault: true) })
        XCTAssertEqual(E.warning(r)?.text, E.fileVaultOff)
    }

    func testDiskutilAnswers() {
        // Encrypted at rest by the chip but unlocking by itself: taking the Mac gives it away.
        XCTAssertEqual(E.parseDiskutil(apfs("Two", fileVault: false, encryption: true)).encrypted, false)
        // exFAT has neither key.
        let exfat = E.parseDiskutil(plist(["VolumeName": "STICK", "FilesystemType": "exfat", "MountPoint": "/Volumes/STICK"]))
        XCTAssertEqual(exfat.name, "STICK"); XCTAssertEqual(exfat.encrypted, false)
        // A network drive, and no answer at all.
        XCTAssertNil(E.parseDiskutil(plist(["Error": true, "ErrorMessage": "Could not find disk: /Volumes/nas", "ExitCode": 1])).encrypted)
        XCTAssertNil(E.parseDiskutil(Data()).encrypted)
        XCTAssertNil(E.parseDiskutil(nil).encrypted)
    }

    func testWhatMacOSCannotTellNeverWarns() {
        XCTAssertNil(E.warning(report(nil)))
        let r = report(true, wizard: "/Volumes/nas", files: nil)
        XCTAssertEqual(r.volumes.map(\.name), ["nas", "Gone"])
        XCTAssertEqual(r.volumes.map(\.encrypted), [nil, nil])
        XCTAssertNil(E.warning(r))
    }

    func testFileVaultTurnedOffForRun247IsNotNaggedAbout() {
        XCTAssertNil(E.warning(report(false), choseOff: true))
        // A drive without encryption was not part of that choice.
        let r = report(false, files: "/Volumes/T7", info: { _ in self.apfs("T7", fileVault: false) })
        XCTAssertEqual(E.warning(r, choseOff: true)?.fix, .showDrive("/Volumes/T7"))
    }

    func testWhatWizardOSIsTold() throws {
        let r = report(true, files: "/Volumes/nas")
        let sent = E.command(r).split(separator: " ")
        XCTAssertEqual(sent.count, 2); XCTAssertEqual(sent[0], "host-disk")
        let o = try JSONSerialization.jsonObject(with: Data(base64Encoded: String(sent[1]))!) as! NSDictionary
        XCTAssertEqual(o, ["filevault": "on", "volumes": [
            ["name": "Macintosh HD", "holds": ["wizard"], "startup": true, "encrypted": true],
            ["name": "nas", "holds": ["files"], "startup": false, "encrypted": NSNull()]]] as NSDictionary)
    }

    func testOnlyAYesCounts() {
        XCTAssertTrue(E.accepted(Data(#"{"ok": true}"#.utf8)))
        XCTAssertFalse(E.accepted(Data("unknown\n".utf8)))   // an older WizardOS
        XCTAssertFalse(E.accepted(nil))
    }
}
