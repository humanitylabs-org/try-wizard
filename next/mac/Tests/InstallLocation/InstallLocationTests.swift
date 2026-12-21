import XCTest
@testable import WizardInstallLocation

/// try-wizard#250: some Macs never start an ad-hoc WizardOS from /Applications (held at `_dyld_start`), while the same
/// bytes run from ~/Applications. Opened from the DMG, the app installs itself into ~/Applications and reopens from
/// there; every other copy stays where it is, and nothing is ever lost on the way.
final class InstallLocationTests: XCTestCase {
    var dir: URL!
    var home: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("install-location-\(UUID().uuidString)", isDirectory: true)
        home = dir.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: dir) }

    func makeApp(_ at: URL, build: Int) throws -> URL {
        try fm.createDirectory(at: at.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let plist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>"
            + "<key>CFBundleVersion</key><string>\(build)</string></dict></plist>"
        try Data(plist.utf8).write(to: at.appendingPathComponent("Contents/Info.plist"))
        try Data("binary \(build)".utf8).write(to: at.appendingPathComponent("Contents/MacOS/Wizard"))
        return at
    }
    func facts(_ bundle: String, readOnly: Bool = false, build: Int = 347, installed: Int? = nil,
               other: Bool = false, host: Bool = false, phase: String? = nil) -> WizardInstallLocation.Facts {
        .init(bundle: URL(fileURLWithPath: bundle), home: home, build: build, installedBuild: installed,
              readOnlyVolume: readOnly, otherAppRunning: other, hostRunning: host, updatePhase: phase)
    }
    var target: URL { WizardInstallLocation.target(home: home) }

    func testOpenedFromTheDMGInstallsIntoHomeApplications() {
        XCTAssertEqual(WizardInstallLocation.decide(facts("/Volumes/WizardOS/WizardOS.app", readOnly: true)), .install(target))
        XCTAssertEqual(target.path, home.path + "/Applications/WizardOS.app")
    }

    func testTranslocatedDownloadInstallsIntoHomeApplications() {
        let translocated = "/private/var/folders/5n/x/T/AppTranslocation/DEE9110F-35FA/d/WizardOS.app"
        XCTAssertEqual(WizardInstallLocation.decide(facts(translocated)), .install(target))
    }

    func testCopiesThatAlreadyStartedStayWhereTheyAre() {
        // A copy that runs from /Applications started, so that place works on this Mac; dist/ and the upgrade
        // test's temporary folder are not downloads.
        for path in ["/Applications/WizardOS.app", home.path + "/Applications/WizardOS.app",
                     "/Users/dev/try-wizard/next/mac/dist/Wizard.app", "/tmp/upgrade/Applications-old/WizardOS.app",
                     "/Users/me/Downloads/WizardOS.app"] {
            XCTAssertEqual(WizardInstallLocation.decide(facts(path)), .stay, path)
        }
    }

    func testSameOrNewerInstalledCopyIsOpenedInstead() {
        XCTAssertEqual(WizardInstallLocation.decide(facts("/Volumes/WizardOS/WizardOS.app", readOnly: true, installed: 347)), .open(target))
        XCTAssertEqual(WizardInstallLocation.decide(facts("/Volumes/WizardOS/WizardOS.app", readOnly: true, installed: 350)), .open(target))
        XCTAssertEqual(WizardInstallLocation.decide(facts("/Volumes/WizardOS/WizardOS.app", readOnly: true, installed: 346)), .install(target))
    }

    func testNothingMovesWhileWizardRunsOrAnUpdateIsHalfWay() {
        let dmg = "/Volumes/WizardOS/WizardOS.app"
        XCTAssertEqual(WizardInstallLocation.decide(facts(dmg, readOnly: true, other: true)), .stay)
        XCTAssertEqual(WizardInstallLocation.decide(facts(dmg, readOnly: true, host: true)), .stay)
        for phase in ["prepared", "installing", "guest-activating"] {
            XCTAssertEqual(WizardInstallLocation.decide(facts(dmg, readOnly: true, phase: phase)), .stay, phase)
        }
        XCTAssertEqual(WizardInstallLocation.decide(facts(dmg, readOnly: true, phase: "done")), .install(target))
    }

    func testBuildIsReadFromTheBundle() throws {
        let app = try makeApp(dir.appendingPathComponent("A.app"), build: 346)
        XCTAssertEqual(WizardInstallLocation.build(of: app), 346)
        XCTAssertNil(WizardInstallLocation.build(of: dir.appendingPathComponent("missing.app")))
    }

    func copier(_ ok: Bool = true) -> (URL, URL) -> Bool {
        { src, dst in ok && (try? FileManager.default.copyItem(at: src, to: dst)) != nil }
    }

    func testInstallCopiesClearsQuarantineAndLeavesNoStagingCopy() throws {
        let src = try makeApp(dir.appendingPathComponent("dmg/WizardOS.app"), build: 347)
        var cleared: [URL] = []
        XCTAssertTrue(WizardInstallLocation.install(src, to: target, pid: 42, copy: copier(),
                                                    clearQuarantine: { cleared.append($0); return true }, trash: { _ in nil }))
        XCTAssertEqual(WizardInstallLocation.build(of: target), 347)
        XCTAssertEqual(cleared, [WizardInstallLocation.stagingURL(for: target, pid: 42)])
        XCTAssertFalse(fm.fileExists(atPath: WizardInstallLocation.stagingURL(for: target, pid: 42).path))
        XCTAssertTrue(fm.fileExists(atPath: src.path), "the DMG copy is never touched")
    }

    func testOlderCopyGoesToTheTrashOnlyOnceTheNewOneIsComplete() throws {
        let src = try makeApp(dir.appendingPathComponent("dmg/WizardOS.app"), build: 347)
        _ = try makeApp(target, build: 340)
        let trashDir = dir.appendingPathComponent("Trash", isDirectory: true)
        try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
        var trashed: [URL] = []
        let trash: (URL) -> URL? = { old in
            let to = trashDir.appendingPathComponent("WizardOS.app")
            guard (try? FileManager.default.moveItem(at: old, to: to)) != nil else { return nil }
            trashed.append(old); return to
        }
        // A failed copy leaves the older copy exactly where it was.
        XCTAssertFalse(WizardInstallLocation.install(src, to: target, pid: 7, copy: copier(false), clearQuarantine: { _ in true }, trash: trash))
        XCTAssertEqual(WizardInstallLocation.build(of: target), 340)
        XCTAssertTrue(trashed.isEmpty)
        // A good copy replaces it, and the old one is in the Trash, not deleted.
        XCTAssertTrue(WizardInstallLocation.install(src, to: target, pid: 7, copy: copier(), clearQuarantine: { _ in true }, trash: trash))
        XCTAssertEqual(WizardInstallLocation.build(of: target), 347)
        XCTAssertEqual(WizardInstallLocation.build(of: trashDir.appendingPathComponent("WizardOS.app")), 340)
    }

    func testRefusedTrashKeepsTheOlderCopy() throws {
        let src = try makeApp(dir.appendingPathComponent("dmg/WizardOS.app"), build: 347)
        _ = try makeApp(target, build: 340)
        XCTAssertFalse(WizardInstallLocation.install(src, to: target, pid: 9, copy: copier(), clearQuarantine: { _ in true }, trash: { _ in nil }))
        XCTAssertEqual(WizardInstallLocation.build(of: target), 340)
        XCTAssertFalse(fm.fileExists(atPath: WizardInstallLocation.stagingURL(for: target, pid: 9).path))
    }

    func testCopyWithoutAnAppIsRefused() throws {
        let src = try makeApp(dir.appendingPathComponent("dmg/WizardOS.app"), build: 347)
        let empty: (URL, URL) -> Bool = { _, dst in (try? FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)) != nil }
        XCTAssertFalse(WizardInstallLocation.install(src, to: target, pid: 3, copy: empty, clearQuarantine: { _ in true }, trash: { _ in nil }))
        XCTAssertFalse(fm.fileExists(atPath: target.path))
    }

    // MARK: One copy only: older copies in /Applications and ~/Applications retire (Miguel 18 Dec, Jan 21 Dec 2026)

    /// `copies` paths starting with "/" are absolute; others are relative to the test home.
    func homeFacts(_ bundle: String, build: Int = 400, copies: [String: Int], phase: String? = nil)
        -> WizardInstallLocation.HomeCopyFacts {
        var c: [URL: Int] = [:]
        for (path, b) in copies { c[url(path)] = b }
        return .init(bundle: url(bundle), home: home, build: build, copies: c, updatePhase: phase,
                     systemApplications: URL(fileURLWithPath: "/Applications", isDirectory: true))
    }
    func url(_ path: String) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : home.appendingPathComponent(path, isDirectory: true)
    }

    func testDraggedCopyRetiresTheOlderHomeCopy() {
        let d = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", copies: ["Applications/WizardOS.app": 397]))
        XCTAssertEqual(d, .retire([url("Applications/WizardOS.app")]))
    }

    func testSameBuildInHomeIsRetiredToo() {
        let d = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", copies: ["Applications/WizardOS.app": 400]))
        XCTAssertEqual(d, .retire([url("Applications/WizardOS.app")]))
    }

    func testOldWizardMVPNameIsRetiredAlongside() {
        let d = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app",
            copies: ["Applications/WizardOS.app": 390, "Applications/Wizard MVP.app": 200]))
        XCTAssertEqual(d, .retire([url("Applications/Wizard MVP.app"), url("Applications/WizardOS.app")]))
    }

    /// Jan, 21 Dec 2026: the October private MVP (/Applications/Wizard MVP.app, build 1, same bundle id) opened instead
    /// of a fresh 0.8.90. A launch from /Applications retires it.
    func testOctoberMVPInSystemApplicationsRetiresWhenRunningFromApplications() {
        let d = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", build: 402,
            copies: ["/Applications/Wizard MVP.app": 1]))
        XCTAssertEqual(d, .retire([URL(fileURLWithPath: "/Applications/Wizard MVP.app", isDirectory: true)]))
    }

    /// The same, when the new app runs from ~/Applications (mac.sh, or the DMG's own self-install).
    func testOctoberMVPInSystemApplicationsRetiresWhenRunningFromHomeApplications() {
        let bundle = url("Applications/WizardOS.app").path
        let d = WizardInstallLocation.homeCopies(homeFacts(bundle, build: 402,
            copies: ["/Applications/Wizard MVP.app": 1, "/Applications/WizardOS.app": 380, "Applications/Wizard MVP.app": 1]))
        XCTAssertEqual(d, .retire([URL(fileURLWithPath: "/Applications/Wizard MVP.app", isDirectory: true),
                                   URL(fileURLWithPath: "/Applications/WizardOS.app", isDirectory: true),
                                   url("Applications/Wizard MVP.app")]))
    }

    func testNewerHomeCopyIsOpenedInsteadOfTheOlderDrag() {
        // An old DMG dragged in after Sparkle already updated the ~/Applications copy: newer code wins, nothing trashed.
        let d = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", build: 395,
            copies: ["Applications/WizardOS.app": 400]))
        XCTAssertEqual(d, .open(url("Applications/WizardOS.app")))
    }

    func testNewerSystemCopyIsOpenedFromHomeApplications() {
        let d = WizardInstallLocation.homeCopies(homeFacts(url("Applications/WizardOS.app").path, build: 395,
            copies: ["/Applications/WizardOS.app": 402, "/Applications/Wizard MVP.app": 1]))
        XCTAssertEqual(d, .open(URL(fileURLWithPath: "/Applications/WizardOS.app", isDirectory: true)))
    }

    func testSameBuildPrefersTheSystemApplicationsCopy() {
        // Same build in both folders: the ~/Applications copy opens the /Applications one; that one retires it.
        let fromHome = WizardInstallLocation.homeCopies(homeFacts(url("Applications/WizardOS.app").path, build: 402,
            copies: ["/Applications/WizardOS.app": 402]))
        XCTAssertEqual(fromHome, .open(URL(fileURLWithPath: "/Applications/WizardOS.app", isDirectory: true)))
        let fromSystem = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", build: 402,
            copies: ["Applications/WizardOS.app": 402]))
        XCTAssertEqual(fromSystem, .retire([url("Applications/WizardOS.app")]))
    }

    func testOnlyACopyInAnApplicationsFolderRetiresAnything() {
        for bundle in ["/Volumes/WizardOS/WizardOS.app", "/private/var/folders/x/AppTranslocation/ABC/d/WizardOS.app",
                       "/Users/me/Downloads/WizardOS.app", "/Applications/Utilities/WizardOS.app",
                       url("Applications/Wizard Apps/WizardOS.app").path] {
            XCTAssertEqual(WizardInstallLocation.homeCopies(homeFacts(bundle, build: 402,
                copies: ["Applications/WizardOS.app": 397, "/Applications/Wizard MVP.app": 1])), .keep, bundle)
        }
    }

    func testNothingOutsideTheApplicationsFoldersIsTouched() {
        // Launch Services also knows copies in Downloads, on a mounted DMG, in a subfolder or the Trash: never retired,
        // never opened (even when newer).
        let d = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", build: 402, copies: [
            "/Users/me/Downloads/Wizard MVP.app": 1, "/Volumes/Wizard MVP/Wizard MVP.app": 1,
            "/Volumes/WizardOS/WizardOS.app": 500, "/Applications/Old/WizardOS.app": 1, ".Trash/WizardOS.app": 1,
            "Downloads/WizardOS.app": 600, "/Applications/Wizard MVP.app": 1]))
        XCTAssertEqual(d, .retire([URL(fileURLWithPath: "/Applications/Wizard MVP.app", isDirectory: true)]))
        let none = WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", build: 402,
            copies: ["/Users/me/Downloads/Wizard MVP.app": 1, "/Volumes/WizardOS/WizardOS.app": 500]))
        XCTAssertEqual(none, .keep)
    }

    func testCandidatesCoverBothFoldersAndBothNames() {
        let c = WizardInstallLocation.homeCopyCandidates(home: home, systemApplications: URL(fileURLWithPath: "/Applications"))
        XCTAssertEqual(Set(c.map(\.path)), ["/Applications/WizardOS.app", "/Applications/Wizard MVP.app",
                                             home.path + "/Applications/WizardOS.app", home.path + "/Applications/Wizard MVP.app"])
    }

    func testNothingToRetireOrAnUpdateInFlightKeeps() {
        XCTAssertEqual(WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app", copies: [:])), .keep)
        for phase in ["prepared", "installing", "guest-activating"] {
            XCTAssertEqual(WizardInstallLocation.homeCopies(homeFacts("/Applications/WizardOS.app",
                copies: ["Applications/WizardOS.app": 397, "/Applications/Wizard MVP.app": 1], phase: phase)), .keep, phase)
        }
    }

    func testHostOpensTheAppItLivesIn() {
        let host = URL(fileURLWithPath: "/Applications/WizardOS.app/Contents/Library/LoginItems/Wizard Host.app")
        XCTAssertEqual(WizardInstallLocation.containingApp(ofHost: host)?.path, "/Applications/WizardOS.app")
        let homeHost = url("Applications/WizardOS.app/Contents/Library/LoginItems/Wizard Host.app")
        XCTAssertEqual(WizardInstallLocation.containingApp(ofHost: homeHost)?.path, url("Applications/WizardOS.app").path)
        XCTAssertNil(WizardInstallLocation.containingApp(ofHost: URL(fileURLWithPath: "/tmp/Wizard Host.app")))
        XCTAssertNil(WizardInstallLocation.containingApp(ofHost: URL(fileURLWithPath: "/Applications/Wizard Host.app")))
    }

    func testStaleRunnerIsOneInTheTrashOrGone() {
        let exists: (String) -> Bool = { $0.hasPrefix("/Applications/") }
        XCTAssertTrue(WizardInstallLocation.isStaleRunner(url(".Trash/Wizard MVP.app/Contents/Library/LoginItems/Wizard Host.app"),
                                                          home: home, exists: { _ in true }))
        XCTAssertTrue(WizardInstallLocation.isStaleRunner(URL(fileURLWithPath: "/Users/x/gone/Wizard Host.app"), home: home, exists: exists))
        XCTAssertFalse(WizardInstallLocation.isStaleRunner(URL(fileURLWithPath: "/Applications/WizardOS.app"), home: home, exists: exists))
        XCTAssertFalse(WizardInstallLocation.isStaleRunner(nil, home: home, exists: exists))
    }

    func testRunsFromMatchesTheCopyAndItsHostOnly() {
        let old = [home.appendingPathComponent("Applications/WizardOS.app", isDirectory: true)]
        XCTAssertTrue(WizardInstallLocation.runsFrom(old[0], old))
        XCTAssertTrue(WizardInstallLocation.runsFrom(old[0].appendingPathComponent("Contents/Library/LoginItems/Wizard Host.app"), old))
        XCTAssertFalse(WizardInstallLocation.runsFrom(URL(fileURLWithPath: "/Applications/WizardOS.app"), old))
        XCTAssertFalse(WizardInstallLocation.runsFrom(home.appendingPathComponent("Applications/WizardOS.app2"), old))
        XCTAssertFalse(WizardInstallLocation.runsFrom(nil, old))
    }

    func testDraggedCopyInApplicationsStaysPut() {
        // decide() never moves a copy that already lives in /Applications into ~/Applications.
        XCTAssertEqual(WizardInstallLocation.decide(facts("/Applications/WizardOS.app", installed: 397)), .stay)
    }

    func testTranslocatedApplicationsCopyReopensWhereItLives() {
        let apps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let tl = URL(fileURLWithPath: "/private/var/folders/x/T/AppTranslocation/ABC/d/WizardOS.app")
        XCTAssertEqual(WizardInstallLocation.translocatedFromApplications(bundle: tl,
            original: URL(fileURLWithPath: "/Applications/WizardOS.app"), systemApplications: apps),
            URL(fileURLWithPath: "/Applications/WizardOS.app"))
        // From Downloads or the DMG: the ~/Applications self-install handles it, as before.
        XCTAssertNil(WizardInstallLocation.translocatedFromApplications(bundle: tl,
            original: URL(fileURLWithPath: "/Users/me/Downloads/WizardOS.app"), systemApplications: apps))
        XCTAssertNil(WizardInstallLocation.translocatedFromApplications(bundle: tl, original: nil, systemApplications: apps))
        XCTAssertNil(WizardInstallLocation.translocatedFromApplications(bundle: URL(fileURLWithPath: "/Applications/WizardOS.app"),
            original: URL(fileURLWithPath: "/Applications/WizardOS.app"), systemApplications: apps))
    }
}
