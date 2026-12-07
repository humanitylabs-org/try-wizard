#!/usr/bin/env python3
"""Mac setup's brain step: a brain and its details are one card, and links use the page palette (try-wizard#317).

The details of the chosen brain (#sub-<kind>) used to sit after every choice, so Claude's code field opened under
Tinfoil, ChatGPT and the API key. Each choice and its panel now share one `.brainopt` card. The page's `<style>` had
no rule for `a`, so the "Claude sign-in page" link showed in the browser's dark blue on the near-black card.
"""
import re
import unittest
from html.parser import HTMLParser
from pathlib import Path

PAGE = Path(__file__).resolve().parents[1] / 'overlay/opt/wizard/setup/static/index.html'
VOID = {'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'source', 'track', 'wbr'}


class Tree(HTMLParser):
    """A small element tree: each node is (tag, attrs, parent)."""

    def __init__(self):
        super().__init__()
        self.stack = [None]
        self.nodes = []

    def handle_starttag(self, tag, attrs):
        node = {'tag': tag, 'attrs': dict(attrs), 'parent': self.stack[-1]}
        self.nodes.append(node)
        if tag not in VOID:
            self.stack.append(node)

    def handle_endtag(self, tag):
        if tag in VOID:
            return
        while len(self.stack) > 1:
            node = self.stack.pop()
            if node['tag'] == tag:
                break


def classes(node):
    return (node['attrs'].get('class') or '').split()


def ancestors(node):
    node = node['parent']
    while node:
        yield node
        node = node['parent']


class BrainCards(unittest.TestCase):
    def setUp(self):
        self.html = PAGE.read_text()
        self.tree = Tree()
        self.tree.feed(self.html)

    def card_of(self, node):
        return next((a for a in ancestors(node) if 'brainopt' in classes(a)), None)

    def test_each_brain_and_its_details_share_one_card(self):
        for kind in ('private', 'claude', 'chatgpt', 'apikey'):
            sub = [n for n in self.tree.nodes if n['attrs'].get('id') == f'sub-{kind}']
            choice = [n for n in self.tree.nodes if 'choice' in classes(n) and n['attrs'].get('data-kind') == kind]
            self.assertEqual((len(sub), len(choice)), (1, 1), kind)
            card = self.card_of(sub[0])
            self.assertIsNotNone(card, f'#sub-{kind} is not inside a .brainopt card')
            self.assertIs(self.card_of(choice[0]), card, f'#sub-{kind} and its choice are in different cards')
            self.assertEqual(card['attrs'].get('data-kind'), kind)

    def test_choosing_a_brain_opens_its_card_and_closes_the_others(self):
        self.assertIn("$$('.brainopt').forEach((o) => o.classList.toggle('sel', o.contains(btn)))", self.html)
        self.assertRegex(self.html, r"\n  \.brainopt\.sel \{[^}]*border-color: var\(--accent\);[^}]*#17142b")
        # Tinfoil moves between the private-first list and the other ways as a whole card, details included.
        self.assertIn("const tinfoil = $('.brainopt[data-kind=\"private\"]')", self.html)
        # The opened card scrolls into view, not the step's buttons below the other options.
        self.assertIn("btn.closest('.brainopt')?.scrollIntoView({ block: 'nearest' })", self.html)

    def test_links_use_the_page_palette(self):
        style = re.search(r'<style>(.*?)</style>', self.html, re.S).group(1)
        rule = re.search(r'(?m)^\s*a \{([^}]*)\}', style)
        self.assertIsNotNone(rule, 'no rule for links in the page style')
        self.assertIn('color: var(--accent2)', rule.group(1))
        self.assertIn('text-underline-offset', rule.group(1))
        self.assertRegex(style, r'(?m)^\s*a:visited \{[^}]*color: var\(--accent2\)')
        self.assertRegex(style, r'(?m)^\s*a:hover \{[^}]*color: var\(--text\)')


if __name__ == '__main__':
    unittest.main()
