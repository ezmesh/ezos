"""Read explicit --- @function blocks; never execute Lua source."""
import re


def module_pages(root):
    pages = {}
    links = ['# ezui framework', '', '[Getting started](../../manual/ezui.md)', '']
    for path in sorted((root / 'lua/ezui').rglob('*.lua')):
        name = '.'.join(path.relative_to(root / 'lua').with_suffix('').parts).removesuffix('.init')
        source = path.read_text(encoding='utf-8')
        intro = []
        for line in source.splitlines():
            if not line.startswith('--'):
                break
            intro.append(line[3:] if line.startswith('-- ') else line[2:])
        blocks = re.findall(r'(?:^---[^\n]*\n)+', source, re.M)
        entries = []
        for block in blocks:
            signature = re.search(r'^--- @function (.+)$', block, re.M)
            if not signature:
                continue
            prose = []
            for line in block.splitlines():
                value = line[3:].lstrip()
                if value.startswith('@function '):
                    continue
                if value.startswith('@param '):
                    value = '- Parameter: ' + value[7:]
                elif value.startswith('@return '):
                    value = '- Returns: ' + value[8:]
                prose.append(value)
            entries.extend(['## ' + signature[1], '', *prose, ''])
        if not entries:
            continue
        slug = name.replace('.', '/')
        content = '\n'.join(['# ' + name, '', '```lua', 'local module = require("' + name + '")', '```', '', *intro, '', *entries])
        pages['api/' + slug + '/index.md'] = (content, path.relative_to(root).as_posix())
        links.append('- [' + name + '](./' + slug.removeprefix('ezui/') + '/)' if name != 'ezui' else '- [ezui entry point](./entry/)')
    # The entry point gets its own page so the index can list every module.
    if 'api/ezui/index.md' in pages:
        pages['api/ezui/entry/index.md'] = pages.pop('api/ezui/index.md')
    pages['api/ezui/index.md'] = ('\n'.join(links) + '\n', 'lua/ezui/init.lua')
    return pages
