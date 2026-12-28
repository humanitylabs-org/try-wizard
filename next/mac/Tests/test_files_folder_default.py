#!/usr/bin/env python3
"""The suggested shared folder is outside macOS's protected folders (issue #103).

Owner report: on a fresh Mac install, tapping "Use This Folder" made macOS ask "Wizard.app would like to access
files in your Documents folder", which reads as access to all of Documents. The suggestion was ~/Documents/Wizard MVP.
It is now ~/Wizard (home folder, not TCC-protected), so a default install shows no Documents prompt. A saved
files-folder.json is never rewritten, so existing installs keep their folder. CI does not compile the App target,
so this checks the source.
"""
import re
import unittest
from pathlib import Path

MAC = Path(__file__).resolve().parents[1]


def default_folder_body():
    src = (MAC / 'Shared/Shared.swift').read_text()
    m = re.search(r'static var defaultFilesFolder: URL \{(.*?)\n    \}', src, re.S)
    assert m, 'defaultFilesFolder not found'
    return m.group(1)


class FilesFolderDefaultTests(unittest.TestCase):
    def test_default_is_home_wizard(self):
        body = default_folder_body()
        self.assertIn('homeDirectoryForCurrentUser', body)
        self.assertIn('appendingPathComponent("Wizard", isDirectory: true)', body)

    def test_default_is_not_in_a_protected_folder(self):
        body = default_folder_body()
        for protected in ('documentDirectory', 'desktopDirectory', 'downloadsDirectory', 'Documents', 'Desktop', 'Downloads'):
            self.assertNotIn(protected, body)

    def test_saved_choice_still_wins(self):
        src = (MAC / 'Shared/Shared.swift').read_text()
        self.assertIn('static var filesFolderFile: URL { supportDir.appendingPathComponent("files-folder.json") }', src)
        main = (MAC / 'App/main.swift').read_text()
        self.assertIn('WizardShared.activeSharedFolder ?? WizardShared.defaultFilesFolder', main)
        # Only a first install (no saved folder) and explicit actions write the default; a saved folder is never
        # rewritten.
        self.assertNotRegex(main, r'WizardShared\.setFilesFolder\(WizardShared\.defaultFilesFolder\)')
        begin = main[main.index('    func begin() {'):]
        begin = begin[:begin.index('\n    }\n')]
        self.assertIn('guard WizardShared.filesFolder != nil else {', begin)

    def test_first_install_has_no_folder_screen(self):
        """Jan, 21 Dec 2026: most people keep the default, so a first install uses ~/Wizard without the "Choose your
        shared folder" screen. The screen stays reachable from the Wizard menu (Change Wizard Files Folder…)."""
        main = (MAC / 'App/main.swift').read_text()
        begin = main[main.index('    func begin() {'):]
        begin = begin[:begin.index('\n    }\n')]
        self.assertIn('if WizardShared.osInstalled { askFilesFolder() } else { useDefaultFilesFolder() }', begin)
        self.assertIn('@objc func useDefaultFilesFolder() { setFilesFolder(WizardShared.defaultFilesFolder) }', main)
        # setFilesFolder restarts the Host only when WizardOS is installed; its failure screen is kept.
        setf = main[main.index('    func setFilesFolder(_ url: URL) {'):]
        setf = setf[:setf.index('\n    }\n')]
        self.assertIn('if WizardShared.osInstalled { HostControl.send("restart") }', setf)
        self.assertIn('"Couldn\'t use that folder"', setf)
        self.assertIn('"Change Wizard Files Folder…", action: #selector(changeFilesFolder)', main)
        self.assertIn('@objc func changeFilesFolder() { controller.askFilesFolder() }', main)
        self.assertIn('func showFolderBlocked()', main)

    def test_welcome_screen(self):
        """Robert's onboarding (James-approved, 27 Dec 2026): what a Wizard is with an inline How it works link, one
        lavender "Set up on this Mac" button (Return), Connect as an underlined link; the sizes moved to screen 02."""
        main = (MAC / 'App/main.swift').read_text()
        copy = (MAC / 'Shared/InstallReady.swift').read_text()
        chooser = main[main.index('    func showChooser(sizeNote: String? = nil) {'):]
        chooser = chooser[:chooser.index('\n    }\n')]
        self.assertIn('public static let welcomeTitle = "Welcome to WizardOS"', copy)
        self.assertIn('static let welcomeTitle = WizardInstallReady.welcomeTitle', main)
        self.assertIn('"Your Wizard is an AI assistant that lives in a private space on your Mac."', copy)
        self.assertIn('"It only sees what you share."', copy)
        self.assertIn('public static let howItWorks = "How it works"', copy)
        self.assertIn('public static let setUpButton = "Set up on this Mac"', copy)
        self.assertIn('public static let connectLink = "Connect to an existing Wizard"', copy)
        self.assertIn('actions: [(WizardInstallReady.setUpButton, #selector(setUpOnThisMac))]', chooser)
        self.assertIn('footer: ("", (WizardInstallReady.connectLink, #selector(chooseRemote)))', chooser)
        self.assertIn('look: .onboarding', chooser)
        self.assertNotIn('note:', chooser)
        # Screen 02: the drive, the free space needed and the installed size, from the feed; then Install.
        ready = main[main.index('    func showInstallReady(feed: OSInstaller.Feed? = nil) {'):]
        ready = ready[:ready.index('\n    }\n')]
        self.assertIn('public static let title = "Ready to install WizardOS"', copy)
        self.assertIn('actions: [(WizardInstallReady.installButton, #selector(chooseThisMac))]', ready)
        self.assertIn('installer.fetchFeed', ready)
        self.assertIn('let need = WizardInstallReady.freeSpaceNeeded(install: install)', main)
        for gone in ('Where should Wizard live?', 'On another computer…', 'Your own AI assistant that lives on your Mac.',
                     'Already have a Wizard installed elsewhere?'):
            self.assertNotIn(gone, main)
        # The first action is the default (Return) button.
        self.assertIn('if i == 0 { b.keyEquivalent = "\\r" }', main)


if __name__ == '__main__':
    unittest.main()
