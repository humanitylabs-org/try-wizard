import XCTest
@testable import WizardFreshGuestCode

/// try-wizard#390: a fresh install skips the bundled guest update when the downloaded disk already carries its code.
final class FreshGuestCodeTests: XCTestCase {
    let bom: [String: Any] = [
        "files": ["source/next/guest/code-update.py": "s1",
                  "overlay/opt/wizard/bin/wizard-ctl": "a1",
                  "overlay/opt/wizard/host-capabilities.json": "h1"],
        "sources": ["source": "abc", "sourceTime": 1_000]]

    func disk(_ code: [String: String]?, time: Int? = nil) -> [String: Any] {
        var d: [String: Any] = ["version": "0.6.11", "sourceCommit": "abc"]
        if let code { d["guestCode"] = code }
        if let time { d["sourceTime"] = time }
        return d
    }

    func testSameFilesSkip() {
        let same = disk(["opt/wizard/bin/wizard-ctl": "a1", "opt/wizard/host-capabilities.json": "h1", "etc/other": "x"])
        XCTAssertEqual(WizardFreshGuestCode.verdict(bom: bom, disk: same), .same)
    }

    func testOlderDiskApplies() {
        // The app's wizard-ctl is newer than the disk's: the update must still run.
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, disk: disk(["opt/wizard/bin/wizard-ctl": "old", "opt/wizard/host-capabilities.json": "h1"], time: 900)))
        // No times known: a difference means apply.
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, disk: disk(["opt/wizard/bin/wizard-ctl": "old", "opt/wizard/host-capabilities.json": "h1"])))
    }

    func testNewerDiskSkips() {
        let newer = disk(["opt/wizard/bin/wizard-ctl": "new", "opt/wizard/host-capabilities.json": "h1"], time: 2_000)
        XCTAssertEqual(WizardFreshGuestCode.verdict(bom: bom, disk: newer), .newer)
    }

    func testMissingFileApplies() {
        // Disks before #390 never carried the Mac-only host-capabilities.json: even a newer one needs the update.
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, disk: disk(["opt/wizard/bin/wizard-ctl": "a1"], time: 2_000)))
    }

    func testDiskThatSaysNothingApplies() {
        // Every disk published before #390: same source commit, but no record of the files.
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, disk: disk(nil, time: 2_000)))
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: [:], disk: disk(["opt/wizard/bin/wizard-ctl": "a1"])))
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: ["files": ["source/next/guest/code-update.py": "s1"]],
                                                  disk: disk(["opt/wizard/bin/wizard-ctl": "a1"])))
    }

    func testReadsTheJSONTheFilesHold() throws {
        let bomData = #"{"files":{"overlay/opt/wizard/bin/wizard-ctl":"a1"},"sources":{"source":"abc","sourceTime":1000}}"#
        let diskData = #"{"guestCode":{"opt/wizard/bin/wizard-ctl":"b2"},"sourceTime":1001}"#
        let b = try JSONSerialization.jsonObject(with: Data(bomData.utf8)) as! [String: Any]
        let d = try JSONSerialization.jsonObject(with: Data(diskData.utf8)) as! [String: Any]
        XCTAssertEqual(WizardFreshGuestCode.verdict(bom: b, disk: d), .newer)
    }

    /// The skip speaks only for the disk this install unpacked and put in place: a reinstall that kept the existing
    /// disk (same stack) still moves in the new manifest.json, which must not decide for that older disk.
    func testOnlyTheDiskThatCameWithTheManifestSkips() {
        let manifest = disk(["opt/wizard/bin/wizard-ctl": "a1", "opt/wizard/host-capabilities.json": "h1"])
        // A new disk: the unpacked one is the one in place.
        let fresh = WizardFreshGuestCode.freshMarker(diskInPlace: "1:42", unpackedDisk: "1:42")
        XCTAssertEqual(fresh["manifestDisk"] as? String, "1:42")
        XCTAssertEqual(WizardFreshGuestCode.verdict(bom: bom, manifest: manifest, marker: fresh, diskInPlace: "1:42"), .same)
        // The existing disk was kept (finish answered nil): no manifestDisk, the update runs.
        let kept = WizardFreshGuestCode.freshMarker(diskInPlace: "1:7", unpackedDisk: nil)
        XCTAssertNil(kept["manifestDisk"])
        XCTAssertEqual(kept["state"] as? String, "pending")
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, manifest: manifest, marker: kept, diskInPlace: "1:7"))
        // An unpacked disk that isn't the one in place never ties the manifest to it.
        XCTAssertNil(WizardFreshGuestCode.freshMarker(diskInPlace: "1:7", unpackedDisk: "1:42")["manifestDisk"])
        // The disk changed after the marker was written (another install, a restore): apply as before.
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, manifest: manifest, marker: fresh, diskInPlace: "1:43"))
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, manifest: manifest, marker: fresh, diskInPlace: nil))
        // A marker from an older app (no manifestDisk): apply as before.
        XCTAssertNil(WizardFreshGuestCode.verdict(bom: bom, manifest: manifest, marker: ["diskIdentity": "1:42", "state": "pending"], diskInPlace: "1:42"))
    }
}
