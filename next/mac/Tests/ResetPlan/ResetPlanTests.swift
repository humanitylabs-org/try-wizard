import XCTest
@testable import WizardResetPlan

/// try-wizard#249: Reset WizardOS… erases exactly this Mac's WizardOS data and never the owner's files, Documents or
/// anything outside ~/Library; it refuses while something it would cut short is running.
final class ResetPlanTests: XCTestCase {
    let home = URL(fileURLWithPath: "/Users/ana", isDirectory: true)
    var support: URL { home.appendingPathComponent("Library/Application Support/Wizard MVP", isDirectory: true) }
    let library: [String: [String]] = [
        "Caches": ["org.humanitylabs.wizard.mvp", "org.humanitylabs.wizard.mvp.host", "com.apple.Safari", "org.humanitylabs.wizard.mvpx"],
        "WebKit": ["org.humanitylabs.wizard.mvp"],
        "HTTPStorages": ["org.humanitylabs.wizard.mvp", "org.humanitylabs.wizard.mvp.binarycookies", "other.app"],
        "Saved Application State": ["org.humanitylabs.wizard.mvp.savedState", "org.humanitylabs.wizard.mvp.host.savedState"],
    ]
    func facts(support: URL? = nil, files: URL? = nil, entries: [String] = []) -> WizardResetPlan.Facts {
        .init(home: home, supportDir: support ?? self.support, filesFolder: files, supportEntries: entries, libraryEntries: library)
    }
    func paths(_ urls: [URL]) -> [String] { urls.map(\.path) }

    func testErasesTheDataFolderAndEveryWizardOSLibraryEntry() {
        let plan = WizardResetPlan.plan(facts(files: home.appendingPathComponent("Wizard")))
        XCTAssertEqual(paths(plan.delete), [
            "/Users/ana/Library/Application Support/Wizard MVP",
            "/Users/ana/Library/Caches/org.humanitylabs.wizard.mvp",
            "/Users/ana/Library/Caches/org.humanitylabs.wizard.mvp.host",
            "/Users/ana/Library/WebKit/org.humanitylabs.wizard.mvp",
            "/Users/ana/Library/HTTPStorages/org.humanitylabs.wizard.mvp",
            "/Users/ana/Library/HTTPStorages/org.humanitylabs.wizard.mvp.binarycookies",
            "/Users/ana/Library/Saved Application State/org.humanitylabs.wizard.mvp.host.savedState",
            "/Users/ana/Library/Saved Application State/org.humanitylabs.wizard.mvp.savedState",
        ])
        XCTAssertEqual(plan.keep, [])
    }

    func testOnlyEntriesNamedAfterTheAppBelongToIt() {
        XCTAssertTrue(WizardResetPlan.ownsEntry("org.humanitylabs.wizard.mvp"))
        XCTAssertTrue(WizardResetPlan.ownsEntry("org.humanitylabs.wizard.mvp.host"))
        XCTAssertFalse(WizardResetPlan.ownsEntry("org.humanitylabs.wizard.mvpx"))
        XCTAssertFalse(WizardResetPlan.ownsEntry("org.humanitylabs.wizard"))
        XCTAssertFalse(WizardResetPlan.ownsEntry("com.apple.Safari"))
    }

    func testADataHomeOutsideLibraryIsKept() {
        let qa = URL(fileURLWithPath: "/tmp/wizard-qa-home", isDirectory: true)
        let plan = WizardResetPlan.plan(facts(support: qa))
        XCTAssertFalse(plan.delete.contains(qa))
        XCTAssertEqual(plan.keep.first?.path, qa)
        XCTAssertEqual(plan.keep.first?.reason, "is outside your Library folder")
        // Its Library caches still go.
        XCTAssertTrue(paths(plan.delete).contains("/Users/ana/Library/Caches/org.humanitylabs.wizard.mvp"))
    }

    func testADataHomeInsideLibraryIsRespected() {
        let other = home.appendingPathComponent("Library/Application Support/Wizard QA", isDirectory: true)
        XCTAssertEqual(WizardResetPlan.plan(facts(support: other)).delete.first, other)
    }

    func testLibraryItselfOrApplicationSupportIsNeverTheDataFolder() {
        for p in ["Library", "Library/Application Support", ""] {
            let url = home.appendingPathComponent(p, isDirectory: true)
            XCTAssertFalse(WizardResetPlan.plan(facts(support: url)).delete.contains(url), p)
        }
    }

    func testDocumentsIsNeverErased() {
        let docs = home.appendingPathComponent("Documents/Wizard MVP", isDirectory: true)
        let plan = WizardResetPlan.plan(facts(support: docs))
        XCTAssertFalse(plan.delete.contains(docs))
        XCTAssertEqual(plan.keep.first?.reason, "is in Documents")
    }

    func testAFilesFolderInsideTheDataFolderSurvives() {
        let files = support.appendingPathComponent("files/mine", isDirectory: true)
        let plan = WizardResetPlan.plan(facts(files: files, entries: ["os", "logs", "files", "host-status.json"]))
        XCTAssertFalse(plan.delete.contains(support))
        XCTAssertEqual(paths(plan.delete.filter { $0.path.hasPrefix(support.path) }), [
            support.appendingPathComponent("host-status.json").path,
            support.appendingPathComponent("logs").path,
            support.appendingPathComponent("os").path,
        ])
        XCTAssertEqual(plan.keep.map(\.path), [support.appendingPathComponent("files")])
    }

    func testAFilesFolderThatHoldsTheDataFolderSurvives() {
        let plan = WizardResetPlan.plan(facts(files: home.appendingPathComponent("Library")))
        XCTAssertEqual(plan.delete, [])
    }

    func testSimilarNamesAreNotInside() {
        XCTAssertFalse(WizardResetPlan.isInside(URL(fileURLWithPath: "/a/bc"), URL(fileURLWithPath: "/a/b")))
        XCTAssertTrue(WizardResetPlan.isInside(URL(fileURLWithPath: "/a/b/c"), URL(fileURLWithPath: "/a/b")))
        XCTAssertTrue(WizardResetPlan.isInside(URL(fileURLWithPath: "/a/b/../b/c"), URL(fileURLWithPath: "/a/b")))
    }

    func testOnlyTheExactWordConfirms() {
        XCTAssertTrue(WizardResetPlan.confirms("RESET"))
        for typed in ["reset", "Reset", "RESET ", " RESET", "RESETT", "", "RESE"] { XCTAssertFalse(WizardResetPlan.confirms(typed), typed) }
    }

    func testRefusesWhileWorkRuns() {
        typealias A = WizardResetPlan.Activity
        XCTAssertNil(WizardResetPlan.refusal(A()))
        XCTAssertEqual(WizardResetPlan.refusal(A(backup: true)), "A backup, restore or switch-over is running. Reset WizardOS after it finishes.")
        XCTAssertEqual(WizardResetPlan.refusal(A(appUpdate: true)), "WizardOS is updating. Reset it after the update finishes.")
        XCTAssertEqual(WizardResetPlan.refusal(A(hostUpdate: true)), "WizardOS is updating. Reset it after the update finishes.")
        XCTAssertNotNil(WizardResetPlan.refusal(A(installing: true)))
        XCTAssertNotNil(WizardResetPlan.refusal(A(recording: true)))
        XCTAssertNotNil(WizardResetPlan.refusal(A(foreignHost: true)))
        XCTAssertNotNil(WizardResetPlan.refusal(A(appRunning: true)))
    }

    func testTheWarningSaysWhatGoesAndWhatStays() {
        let local = WizardResetPlan.warning(localWizard: true, filesFolder: "~/Wizard")
        XCTAssertTrue(local.contains("its whole disk, with its chats, apps and memory"))
        XCTAssertTrue(local.contains("your files folder (~/Wizard)"))
        XCTAssertTrue(local.contains("any Wizard on another computer or server you connect to"))
        XCTAssertTrue(local.contains("your backups, and the backup key saved in Keychain"))
        let remote = WizardResetPlan.warning(localWizard: false, filesFolder: nil)
        XCTAssertFalse(remote.contains("its whole disk"))
        XCTAssertTrue(remote.contains("such as ~/Wizard"))
    }

    // MARK: Uninstall WizardOS… removes exactly what `curl -fsSL https://aiwizards.com/mac | bash -s uninstall` does

    func testUninstallAlsoErasesTheOldWizardDataFolder() {
        let plan = WizardResetPlan.uninstallPlan(facts(files: home.appendingPathComponent("Wizard")))
        XCTAssertEqual(paths(plan.delete), paths(WizardResetPlan.plan(facts(files: home.appendingPathComponent("Wizard"))).delete)
                       + ["/Users/ana/Library/Application Support/Wizard"])
        XCTAssertEqual(plan.keep, [])
    }

    func testUninstallNeverErasesTheFilesFolder() {
        // ~/Wizard (the files folder) and ~/Library/Application Support/Wizard (old data) are different folders,
        // but a files folder chosen inside the old data folder keeps it.
        let legacy = home.appendingPathComponent("Library/Application Support/Wizard", isDirectory: true)
        let plan = WizardResetPlan.uninstallPlan(facts(files: legacy.appendingPathComponent("Files")))
        XCTAssertFalse(paths(plan.delete).contains(legacy.path))
        XCTAssertEqual(plan.keep.last?.reason, "holds your files folder")
    }

    func testUninstallTrashesEveryCopyMacShRemoves() {
        let running = URL(fileURLWithPath: "/Users/ana/Applications/WizardOS.app", isDirectory: true)
        XCTAssertEqual(paths(WizardResetPlan.uninstallTrash(home: home, running: running)), [
            "/Users/ana/Applications/WizardOS.app",
            "/Users/ana/Applications/Wizard MVP.app",
            "/Applications/WizardOS.app",
            "/Applications/Wizard MVP.app",
            "/Users/ana/Applications/Wizard Apps",
        ])
        // A copy run from elsewhere goes too, first; a mounted DMG or the Trash never.
        let other = URL(fileURLWithPath: "/Users/ana/Desktop/WizardOS.app", isDirectory: true)
        XCTAssertEqual(WizardResetPlan.uninstallTrash(home: home, running: other).first?.path, other.path)
        XCTAssertEqual(WizardResetPlan.uninstallTrash(home: home, running: URL(fileURLWithPath: "/Volumes/WizardOS/.WizardOS.app")).count, 5)
        for u in WizardResetPlan.uninstallTrash(home: home, running: running) {
            XCTAssertTrue(u.pathExtension == "app" || u.lastPathComponent == "Wizard Apps", u.path)
        }
    }

    func testTheUninstallWarningSaysWhatGoesAndWhatStays() {
        let w = WizardResetPlan.uninstallWarning(localWizard: true, filesFolder: "~/Wizard")
        XCTAssertTrue(w.contains("the WizardOS app and its Dock app icons (moved to the Trash)"))
        XCTAssertTrue(w.contains("its whole disk, with its chats, apps and memory"))
        XCTAssertTrue(w.contains("your files folder (~/Wizard)"))
        XCTAssertTrue(w.contains("your backups, and the backup key saved in Keychain"))
        XCTAssertFalse(WizardResetPlan.uninstallWarning(localWizard: false, filesFolder: nil).contains("its whole disk"))
    }
}
