import XCTest
@testable import WizardAlwaysOn

/// try-wizard#453: Run 24/7 on this Mac. pmset parsing, the commands, the saved state and the status line.
final class AlwaysOnTests: XCTestCase {
    typealias A = WizardAlwaysOn

    /// `pmset -g custom` on a Mac mini (macOS 15): only an AC section.
    let mini = """
    AC Power:
     Sleep On Power Button 1
     autorestart          0
     powernap             1
     networkoversleep     0
     disksleep            10
     sleep                1
     ttyskeepawake        1
     displaysleep         10
     tcpkeepalive         1
     womp                 1
    """

    /// A MacBook: battery and AC sections, AC listed second.
    let laptop = """
    Battery Power:
     lidwake              1
     sleep                1
     displaysleep         2
    AC Power:
     lidwake              1
     autorestart          1
     sleep                0
     displaysleep         10
    """

    func testParsesTheACValuesOnAMiniAndALaptop() {
        XCTAssertEqual(A.parsePower(mini), A.Power(sleep: 1, autorestart: 0))
        XCTAssertEqual(A.parsePower(laptop), A.Power(sleep: 0, autorestart: 1))
        XCTAssertFalse(A.hasBattery(mini))
        XCTAssertTrue(A.hasBattery(laptop))
    }

    func testMissingAutorestartIsOffAndNonPmsetTextIsNil() {
        XCTAssertEqual(A.parsePower("AC Power:\n sleep 10\n displaysleep 10\n"), A.Power(sleep: 10, autorestart: 0))
        XCTAssertEqual(A.parsePower(" sleep 3\n autorestart 1\n"), A.Power(sleep: 3, autorestart: 1), "no header at all")
        XCTAssertNil(A.parsePower(""))
        XCTAssertNil(A.parsePower("pmset: command not found"))
    }

    func testCommandsSetOnlySleepAndAutorestartOnPowerAndNeverDisplaySleep() {
        XCTAssertEqual(A.pmsetCommand(A.onPower), "/usr/bin/pmset -c sleep 0 autorestart 1")
        XCTAssertFalse(A.pmsetCommand(A.onPower).contains("displaysleep"))
        let saved = A.Saved(on: true, before: A.Power(sleep: 15, autorestart: 0), fileVault: .keep, at: 1)
        XCTAssertEqual(A.restoreCommand(saved), "/usr/bin/pmset -c sleep 15 autorestart 0")
        XCTAssertEqual(A.restoreCommand(nil), "/usr/bin/pmset -c sleep 1 autorestart 0", "macOS defaults when nothing was saved")
        XCTAssertEqual(A.pmsetCommand(A.Power(sleep: -4, autorestart: 7)), "/usr/bin/pmset -c sleep 0 autorestart 1")
    }

    func testSavedStateRoundTrips() {
        let saved = A.Saved(on: true, before: A.Power(sleep: 1, autorestart: 0), fileVault: .off, at: 1_800_000_000)
        XCTAssertEqual(A.parse(A.encode(saved)), saved)
        XCTAssertNil(A.parse(nil))
        XCTAssertNil(A.parse(Data("not json".utf8)))
    }

    func testRoundTripOnThenOffPutsBackWhatWasThere() {
        let before = A.parsePower(mini)!
        let saved = A.Saved(on: true, before: before, fileVault: nil, at: 1)
        // After turning on, pmset reads onPower; turning off writes the saved values back.
        XCTAssertEqual(A.restoreCommand(A.parse(A.encode(saved))), A.pmsetCommand(before))
    }

    func facts(power: A.Power? = A.onPower, agent: A.Agent = .enabled, fileVault: Bool? = false,
               autoLogin: String? = "owner", choice: A.FileVaultChoice? = nil) -> A.Facts {
        A.Facts(power: power, agent: agent, fileVaultOn: fileVault, autoLoginUser: autoLogin, me: "owner", choice: choice)
    }

    func testAllSetSaysItComesBack() {
        let s = A.status(facts())
        XCTAssertTrue(s.allSet)
        XCTAssertEqual(s.headline, "WizardOS will come back by itself after a restart or power cut.")
        XCTAssertEqual(s.missing, [])
        XCTAssertNil(s.fix)
    }

    func testFileVaultKeptSaysPowerCutsWaitForThePassword() {
        let s = A.status(facts(fileVault: true, autoLogin: nil, choice: .keep))
        XCTAssertFalse(s.allSet)
        XCTAssertTrue(s.headline.contains("after macOS updates"))
        XCTAssertEqual(s.missing.count, 1)
        XCTAssertTrue(s.missing[0].contains("You kept FileVault on"))
        XCTAssertEqual(s.fix, .fileVault)
    }

    func testFileVaultStillOnAfterChoosingOffPointsAtFileVault() {
        let s = A.status(facts(fileVault: true, autoLogin: nil, choice: .off))
        XCTAssertFalse(s.allSet)
        XCTAssertTrue(s.missing[0].contains("FileVault is still on"))
        XCTAssertEqual(s.fix, .fileVault)
    }

    func testNoAutomaticLoginPointsAtUsersAndGroups() {
        for other in [nil, "someone-else"] as [String?] {
            let s = A.status(facts(autoLogin: other, choice: .off))
            XCTAssertFalse(s.allSet)
            XCTAssertEqual(s.missing.count, 1)
            XCTAssertTrue(s.missing[0].contains("Automatically log in as owner"))
            XCTAssertEqual(s.fix, .usersAndGroups)
        }
    }

    func testSleepAutorestartAndAgentEachSaySo() {
        let s = A.status(facts(power: A.Power(sleep: 10, autorestart: 0), agent: .requiresApproval))
        XCTAssertFalse(s.allSet)
        XCTAssertEqual(s.missing.count, 3)
        XCTAssertTrue(s.missing[0].contains("Login Items"))
        XCTAssertTrue(s.missing[1].contains("sleep after 10 minutes"))
        XCTAssertTrue(s.missing[2].contains("power cut"))
        XCTAssertEqual(s.fix, .loginItems, "the first missing thing decides the button")
        XCTAssertEqual(A.status(facts(agent: .notRegistered)).fix, .turnOnAgain)
        XCTAssertEqual(A.status(facts(power: nil)).missing, ["Couldn't read this Mac's power settings."])
    }

    func testFileVaultStatusParses() {
        XCTAssertEqual(A.parseFileVault("FileVault is On.\n"), true)
        XCTAssertEqual(A.parseFileVault("FileVault is Off.\n"), false)
        XCTAssertNil(A.parseFileVault(""))
        XCTAssertFalse(A.status(facts(fileVault: nil)).allSet)
    }

    func testTheQuestionNamesWhatTheOwnerChooses() {
        XCTAssertTrue(A.fileVaultQuestion.contains("never turns FileVault off for you"))
        XCTAssertTrue(A.fileVaultQuestion.contains("anyone who takes this Mac could read its disk"))
        XCTAssertGreaterThan(A.exitTimeOut, 90, "launchd must wait longer than the Host's clean 90 s stop")
    }

    func testAuthenticatedRestartInputIsThePasswordLineThenThePlist() throws {
        let data = try XCTUnwrap(A.authRestartInput(user: "owner", password: "p<&>\"'w"))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("p<&>\"'w\n<?xml"), "sudo reads the first line, fdesetup the plist after it")
        let plistData = data.suffix(from: data.firstIndex(of: UInt8(ascii: "\n"))! + 1)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(plistData), format: nil) as? [String: String])
        XCTAssertEqual(plist, ["Username": "owner", "Password": "p<&>\"'w"], "escaped, read back exactly")
        XCTAssertNil(A.authRestartInput(user: "owner", password: ""))
        XCTAssertNil(A.authRestartInput(user: "", password: "x"))
        XCTAssertNil(A.authRestartInput(user: "owner", password: "a\nb"), "a second line would reach fdesetup")
        XCTAssertEqual(A.authRestartArguments.prefix(2), ["-S", "-k"], "always read the password, never a cached ticket")
        XCTAssertTrue(A.authRestartArguments.contains("-inputplist"))
    }

    func testAuthenticatedRestartRefusalsInPlainWords() {
        XCTAssertEqual(A.authRestartRefusal("Sorry, try again.\nsudo: 1 incorrect password attempt"), "That password didn't work. Nothing was restarted.")
        XCTAssertTrue(A.authRestartRefusal("owner is not in the sudoers file.").contains("isn't an administrator"))
        XCTAssertEqual(A.authRestartRefusal(" Error: something \n"), "macOS said: Error: something")
        XCTAssertTrue(A.status(facts(fileVault: true, autoLogin: nil, choice: .keep)).missing[0].contains("Restart This Mac"))
    }
}
