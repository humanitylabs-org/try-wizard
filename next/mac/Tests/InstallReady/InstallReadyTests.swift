import XCTest
@testable import WizardInstallReady

/// Robert's onboarding screen 02 (27 Dec 2026): the drive, the free space needed and the installed size.
final class InstallReadyTests: XCTestCase {
    func testRobertsNumbers() {
        // Today's feed: 17.4 GB installed in all (with voice), 3.3 GB to download. checkFreeSpace needs 21.8 GB.
        let text = WizardInstallReady.text(drive: "Macintosh HD", installBytes: 17_400_000_000, downloadBytes: 3_300_000_000)
        XCTAssertEqual(text, "Installs to Macintosh HD. Needs about 22 GB free.\nUses about 17.4 GB once installed.")
    }

    func testFreeSpaceIsTheInstallersRule() {
        XCTAssertEqual(WizardInstallReady.freeSpaceNeeded(install: 1 << 30), 16 << 30)
        XCTAssertEqual(WizardInstallReady.freeSpaceNeeded(install: 20 << 30), 21 << 30)
    }

    func testWithoutTheFeedOnlyTheDrive() {
        XCTAssertEqual(WizardInstallReady.text(drive: "Macintosh HD", installBytes: nil, downloadBytes: nil), "Installs to Macintosh HD.")
        XCTAssertEqual(WizardInstallReady.text(drive: "Macintosh HD", installBytes: 0, downloadBytes: 5), "Installs to Macintosh HD.")
    }

    func testDriveNameOfAMissingFolderIsItsVolume() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)/Wizard MVP")
        XCTAssertEqual(WizardInstallReady.driveName(of: missing), WizardInstallReady.driveName(of: FileManager.default.temporaryDirectory))
    }

    func testWelcomeCopy() {
        XCTAssertEqual(WizardInstallReady.welcomeLine1 + " " + WizardInstallReady.welcomeLine2 + " " + WizardInstallReady.howItWorks,
                       "Your Wizard is an AI assistant that lives in a private space on your Mac. It only sees what you share. How it works")
    }
}
