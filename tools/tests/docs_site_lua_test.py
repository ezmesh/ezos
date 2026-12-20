import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lua_module_docs import module_pages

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

if __name__ == '__main__':
    unittest.main()
