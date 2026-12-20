import re
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lua_module_docs import module_pages
from docs_site import render

class LuaDocsTests(unittest.TestCase):
    def test_explicit_blocks_and_nested_modules(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / 'lua/ezui/widgets'
            path.mkdir(parents=True)
            (path / 'sample.lua').write_text('''--- Create a row.
--- @function row(props)
--- @param props Row options
--- @return A node
local function row(props) end
-- Hidden helper
local function hidden() end
''')
            pages = module_pages(root)
            content, source = pages['api/ezui/widgets/sample/index.md']
            self.assertIn('## row(props)', content)
            self.assertIn('- Parameter: props Row options', content)
            self.assertIn('- Returns: A node', content)
            self.assertNotIn('hidden', content)
            self.assertEqual(source, 'lua/ezui/widgets/sample.lua')
            self.assertIn('./widgets/sample/', pages['api/ezui/index.md'][0])

    def test_metadata_examples_and_all_groups(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for group in ('services', 'engine', 'util'):
                path = root / 'lua' / group
                path.mkdir(parents=True)
                (path / 'sample.lua').write_text("""-- Module overview.

--- @function run(opts)
--- Start work.
--- @param opts Options table
--- @return Boolean acceptance
--- @example
--- local x = { value = 1 }
--- @end
local function run(opts) end

--- @bus sample/changed
--- Changed after success.
--- @payload {count}

--- @pref sample_key
--- String, default empty.

--- @field CHOICES
--- Ordered options.
""")
                content, _ = module_pages(root)['api/' + group + '/sample/index.md']
                for expected in ('## run(opts)', 'Bus: `sample/changed`',
                                 'Preference: `sample_key`', 'Field: `CHOICES`',
                                 '```lua\nlocal x = { value = 1 }\n```'):
                    self.assertIn(expected, content)
                self.assertEqual(content.count('Start work.'), 1)

    def test_module_prose_does_not_create_raw_text_html_elements(self):
        # In particular, the sharing URL placeholder <title> must be fenced.
        # Newer Python HTMLParser versions treat it as RCDATA and swallow
        # subsequent headings until </title>, breaking every TOC fragment.
        root = Path(__file__).resolve().parents[2]
        for path, (content, _) in module_pages(root).items():
            output, _ = render(content)
            self.assertNotRegex(output, r'<(?:title|script|style|textarea|xmp|iframe|noembed|noframes|plaintext)\b', path)

    def test_public_functions_and_emitted_topics_have_docs(self):
        root = Path(__file__).resolve().parents[2]
        pages = module_pages(root)
        for group in ('services', 'engine', 'util'):
            for path in (root / 'lua' / group).glob('*.lua'):
                source = path.read_text()
                page, _ = pages['api/' + group + '/' + path.stem + '/index.md']
                declarations = re.findall(r'^--- @function (.+)$', source, re.M)
                for receiver, sep, name, args in re.findall(
                        r'^function ([\w.]+)([.:])(\w+)\(([^)]*)\)', source, re.M):
                    if name.startswith('_'):
                        continue
                    signature = (receiver + ':' if sep == ':' else
                                 receiver.partition('.')[2] + '.' if '.' in receiver else '') + name + '(' + args + ')'
                    self.assertIn(signature, declarations, str(path))
                for topic in re.findall(r'ez\.bus\.post\(["\']([^"\']+)', source):
                    self.assertIn('Bus: `' + topic + '`', page, str(path))
                self.assertNotIn('## _reset(', page)
                self.assertNotIn('## _send(', page)

if __name__ == '__main__':
    unittest.main()
