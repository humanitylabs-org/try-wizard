#!/usr/bin/env python3
"""The Mac app zooms like every Mac app: View › Zoom In (⌘+ / ⌘=), Zoom Out (⌘−), Actual Size (⌘0).

WKWebView has no zoom of its own, so without these items ⌘− does nothing and a laptop screen can't fit more.
The zoom is kept across launches and restored when the window opens.
"""
import re
import sys
import unittest
from pathlib import Path

MAIN = Path(__file__).resolve().parents[1] / 'App/main.swift'


class ZoomTests(unittest.TestCase):
    def setUp(self):
        self.src = MAIN.read_text()
        start = self.src.find('let view = NSMenu(title: "View")')
        self.view = self.src[start:self.src.find('viewItem.submenu = view', start)]

    def test_view_menu_has_standard_zoom_items(self):
        for title, key, action in [('Actual Size', '0', 'zoomWizardReset'), ('Zoom In', '+', 'zoomWizardIn'),
                                   ('Zoom In', '=', 'zoomWizardIn'), ('Zoom Out', '-', 'zoomWizardOut')]:
            self.assertRegex(self.view, r'addItem\(withTitle: "%s", action: #selector\(%s\(_:\)\), keyEquivalent: "%s"\)\.target = self'
                             % (re.escape(title), action, re.escape(key)))

    def test_zoom_sets_page_zoom_and_is_saved(self):
        body = self.src[self.src.find('func setWizardZoom'):]
        body = body[:body.find('}')]
        self.assertIn('controller.web.pageZoom = zoom', body)
        self.assertIn('WizardZoom.saved = zoom', body)

    def test_saved_zoom_is_restored_on_the_main_web_view(self):
        self.assertRegex(self.src, r'web\.pageZoom = WizardZoom\.saved')

    def test_a_new_wizardos_disk_starts_at_actual_size(self):
        # try-wizard#266: the saved zoom outlives deleting the app and its WizardOS folder, so a Mac zoomed in once
        # opened its brand-new Wizard zoomed in. Installing a disk (download or a chosen file) clears it.
        reset = self.src[self.src.find('static func resetForFreshInstall'):]
        reset = reset[:reset.find('\n    }')]
        self.assertIn('UserDefaults.standard.removeObject(forKey: key)', reset)
        self.assertIn('web.pageZoom = 1', reset)
        done = self.src[self.src.find('installer.onDone = {'):]
        done = done[:done.find('installer.install()')]
        ok = done[done.find('} else {'):]
        self.assertRegex(ok, r'if self\.installer\.installedNewDisk \{\s*WizardZoom\.resetForFreshInstall\(self\.web\)')
        self.assertLess(ok.find('WizardZoom.resetForFreshInstall'), ok.find('admitFreshGuestUpdate'))
        # Only a new disk resets it: a reinstall that keeps the Wizard's disk keeps its zoom. Both install paths note
        # the disk they started from.
        self.assertEqual(self.src.count('diskBefore = WizardDiskIdentity.read(Self.diskURL)'), 2)
        new = self.src[self.src.find('var installedNewDisk: Bool {'):]
        self.assertIn('return now != diskBefore', new[:new.find('\n    }')])
        # Only one onDone: the download and "Choose WizardOS File…" both finish through it.
        self.assertEqual(self.src.count('installer.onDone = {'), 1)

    def test_steps_include_actual_size_and_are_sorted(self):
        m = re.search(r'static let steps: \[CGFloat\] = \[([^\]]+)\]', self.src)
        steps = [float(x) for x in m.group(1).split(',')]
        self.assertEqual(steps, sorted(steps))
        self.assertIn(1.0, steps)
        self.assertLessEqual(steps[0], 0.5)


if __name__ == '__main__':
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
