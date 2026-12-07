#!/usr/bin/env python3
"""The Mac shell tells Wizard UX how much room the window buttons take (issue #19, try-wizard#319).

The main window has a transparent full-size title bar, so the red/yellow/green buttons float over the top-left of
the page. The native shell sets `--wz-titlebar-left` (where the buttons end) and `--wz-titlebar-top` (how far down
they reach), each plus a 12 px gap, in page (CSS) pixels: they follow page zoom, and both are 0 in full screen,
where the buttons are hidden. Always, on every Wizard page: not behind `TitleBarDoubleClick` (try-wizard#319).
CI does not compile App/main.swift, so this is a source contract.
"""
import re
import sys
import unittest
from pathlib import Path

MAIN = Path(__file__).resolve().parents[1] / 'App/main.swift'


def block(source: str, start: str, end: str) -> str:
    i = source.find(start)
    j = source.find(end, i + len(start))
    if i < 0 or j < 0:
        raise AssertionError('%r not found in App/main.swift' % start)
    return source[i:j]


class TitlebarInsetTests(unittest.TestCase):
    def setUp(self):
        self.src = MAIN.read_text()
        self.inset = block(self.src, 'enum WizardTitleBarInset', '// MARK: - Zoom')
        self.publish = block(self.src, 'func publishTitleBarInset()', 'func updateDragRegions')
        self.app = block(self.src, 'final class AppDelegate', '@objc func switchBackend')

    def test_sets_both_css_variables_wizard_ux_reads(self):
        script = block(self.inset, 'static func script(', '\n    }\n')
        self.assertIn('static func script(left: Int, top: Int) -> String', script)
        self.assertIn("document.documentElement.style.setProperty('--wz-titlebar-left','\\(left)px')", script)
        self.assertIn("document.documentElement.style.setProperty('--wz-titlebar-top','\\(top)px')", script)
        self.assertIn('web.evaluateJavaScript(WizardTitleBarInset.script(left: left, top: top))', self.publish)

    def test_measures_the_real_window_buttons(self):
        for button in ('.closeButton', '.miniaturizeButton', '.zoomButton'):
            self.assertIn(button, self.publish)
        self.assertIn('window.standardWindowButton($0)', self.publish)
        self.assertIn('convert($0.bounds, to: nil)', self.publish)
        self.assertIn('frames.map(\\.maxX).max()', self.publish)
        self.assertIn('frames.map(\\.minY).min()', self.publish)
        self.assertIn('windowHeight: window.frame.height', self.publish)

    def test_follows_zoom_and_full_screen(self):
        fn = block(self.inset, 'static func cssLeft(', 'static func cssTop')
        self.assertRegex(fn, r'if fullScreen \|\| buttonsMaxX <= 0 \{ return 0 \}')
        self.assertIn('((buttonsMaxX + gap) / zoom).rounded(.up)', fn)
        top = block(self.inset, 'static func cssTop(', 'static func script')
        self.assertIn('cssTop(buttonsMinY: CGFloat, windowHeight: CGFloat, pageZoom: CGFloat, fullScreen: Bool) -> Int', top)
        self.assertIn('let reach = windowHeight - buttonsMinY', top)
        self.assertRegex(top, r'if fullScreen \|\| windowHeight <= 0 \|\| reach <= 0 \{ return 0 \}')
        self.assertIn('((reach + gap) / zoom).rounded(.up)', top)
        self.assertIn('let fullScreen = window.styleMask.contains(.fullScreen)', self.publish)
        self.assertEqual(self.publish.count('fullScreen: fullScreen'), 2)
        self.assertEqual(self.publish.count('pageZoom: web.pageZoom'), 2)

    def test_always_on_for_wizard_pages_not_behind_the_double_click_switch(self):
        # try-wizard#319: the page must know the button area whether or not TitleBarDoubleClick is set.
        self.assertNotIn('WizardTitleBarDoubleClick', self.publish)
        self.assertNotIn('TitleBarDoubleClick', self.inset.replace('`TitleBarDoubleClick` switch', ''))
        self.assertRegex(self.publish, r'guard isTrustedDocument, let window else \{ return \}')

    def test_republished_when_the_room_changes(self):
        finish = block(self.src, 'func webView(_ webView: WKWebView, didFinish navigation', '// Landed on the legacy')
        self.assertIn('publishTitleBarInset()', finish)
        for hook in ('func windowDidResize', 'func windowDidEnterFullScreen', 'func windowDidExitFullScreen',
                     'func setWizardZoom'):
            body = block(self.app, hook, '\n' if 'FullScreen' in hook else '\n    }\n')
            self.assertIn('publishTitleBarInset()', body, hook)


class InsetMathTests(unittest.TestCase):
    """Mirror of WizardTitleBarInset.cssLeft / cssTop, so the numbers Wizard UX gets are pinned."""

    @staticmethod
    def css_left(max_x, zoom, full_screen, gap=12):
        import math
        if full_screen or max_x <= 0:
            return 0
        return math.ceil((max_x + gap) / (zoom if zoom > 0 else 1))

    @staticmethod
    def css_top(min_y, height, zoom, full_screen, gap=12):
        import math
        reach = height - min_y
        if full_screen or height <= 0 or reach <= 0:
            return 0
        return math.ceil((reach + gap) / (zoom if zoom > 0 else 1))

    def test_top_values(self):
        # 780 pt window; buttons 14 pt tall, lowest edge 22 pt below the top (window coordinates start bottom left).
        self.assertEqual(self.css_top(758, 780, 1, False), 34)     # 100%
        self.assertEqual(self.css_top(758, 780, 2, False), 17)     # zoomed in
        self.assertEqual(self.css_top(758, 780, 0.5, False), 68)   # zoomed out
        self.assertEqual(self.css_top(758, 780, 1, True), 0)       # full screen hides the buttons
        self.assertEqual(self.css_top(780, 780, 1, False), 0)      # no buttons found

    def test_gap_constant_matches(self):
        self.assertRegex(MAIN.read_text(), r'static let gap: CGFloat = 12\n')

    def test_values(self):
        self.assertEqual(self.css_left(72, 1, False), 84)     # usual buttons, 100%
        self.assertEqual(self.css_left(72, 2, False), 42)     # zoomed in: fewer CSS px cover the same points
        self.assertEqual(self.css_left(72, 0.5, False), 168)  # zoomed out: more CSS px
        self.assertEqual(self.css_left(72, 1, True), 0)       # full screen hides the buttons


if __name__ == '__main__':
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
