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
        """Jan's design: one primary Install button (Return), what happens next under it, Connect as a quiet footer."""
        main = (MAC / 'App/main.swift').read_text()
        chooser = main[main.index('    func showChooser(sizeNote: String? = nil) {'):]
        chooser = chooser[:chooser.index('\n    }\n')]
        self.assertIn('static let welcomeTitle = "Welcome to WizardOS"', main)
        self.assertIn('"Your own AI assistant that lives on your Mac."', chooser)
        self.assertIn('actions: [("Install on this Mac", #selector(chooseThisMac))]', chooser)
        self.assertIn('note: "Next: WizardOS downloads and sets itself up.', chooser)
        self.assertIn('installer.fetchSizeNote', chooser)
        self.assertIn('footer: ("Already have a Wizard installed elsewhere?", ("Connect to it", #selector(chooseRemote)))', chooser)
        for gone in ('Where should Wizard live?', 'On another computer…'):
            self.assertNotIn(gone, main)
        # The first action is the default (Return) button.
        self.assertIn('if i == 0 { b.keyEquivalent = "\\r" }', main)


if __name__ == '__main__':
    unittest.main()
