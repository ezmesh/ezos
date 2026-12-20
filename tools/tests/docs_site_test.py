"""Regression tests for the Markdown failures found in the old renderer."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from docs_site import render, plain, navigation_group
from generate_lua_docs import format_markdown_table


class RenderingTest(unittest.TestCase):
    def test_code_is_not_formatted_as_markdown(self):
        output, _ = render('# Example\n\n```lua\n# heading\n**literal** <tag> `code`\n```')
        self.assertIn('# heading\n**literal** <tag> `code`', plain(output))
        self.assertNotIn('<strong>', output)

    def test_highlighting_languages_and_literal_text(self):
        samples = {
            'lua': 'local x = "hello"', 'cpp': 'int x = 1;',
            'bash': 'echo "$HOME"', 'sh': 'echo "$HOME"',
            'python': 'print("hello")', 'json': '{"x": true}',
            'ini': '[section]\nx=1',
        }
        for language, code in samples.items():
            with self.subTest(language=language):
                output, _ = render('```' + language + '\n' + code + '\n```')
                self.assertIn('class="codehilite"', output)
                self.assertRegex(output, r'<span class="[a-z0-9]+">')
                self.assertIn(code, plain(output))
                self.assertNotIn('<script', output)
        for language in ('', 'text', 'unknown-language'):
            output, _ = render('```' + language + '\n<tag>& **literal**\n```')
            self.assertIn('&lt;tag&gt;&amp; **literal**', output)
            self.assertNotRegex(output, r'<span class="[a-z0-9]+">')

    def test_nested_and_ordered_lists(self):
        output, _ = render('1. First\n2. Second\n\n- Parent\n  - Child\n    continued\n- Sibling')
        self.assertIn('<ol>', output)
        self.assertIn('<li>Parent<ul>', output)
        self.assertIn('Child\n  continued', output)
        self.assertEqual(output.count('<ul>'), 2)

    def test_table_pipe_and_rule_text(self):
        output, _ = render(format_markdown_table(['Type', 'Notes'], [['a|b', 'Keep --- here']]))
        self.assertIn('<td>a|b</td>', output)
        self.assertIn('<td>Keep --- here</td>', output)
        self.assertIn('<thead>', output)

    def test_unique_and_custom_anchors(self):
        output, toc = render('# Page\n\n## draw_text\n\n## Repeat\n\n## Repeat\n\n#### key/down', {'key/down': 'bus-key-down'})
        self.assertIn('id="draw_text"', output)
        self.assertEqual(len({entry[0] for entry in toc}), 4)
        self.assertIn('id="bus-key-down"', output)
        self.assertIn('aria-label="Link to section: draw_text"', output)

    def test_navigation_groups_are_disjoint(self):
        for group in ('ezui', 'services', 'engine', 'util'):
            self.assertEqual(navigation_group('/api/' + group + '/sample/index.html'),
                             '/api/' + group + '/')
        self.assertEqual(navigation_group('/api/ez.storage/index.html'), '/api/')
        self.assertEqual(navigation_group('/api/index.html'), '/api/')
        self.assertEqual(navigation_group('/manual/lua-modules.html'), '/manual/')
        self.assertEqual(navigation_group('/remote-control.html'), 'notes')
        self.assertIsNone(navigation_group('/index.html'))

    def test_autolink(self):
        output, _ = render('Visit <https://ezme.sh/console/>.')
        self.assertIn('href="https://ezme.sh/console/"', output)


if __name__ == '__main__':
    unittest.main()
