"""Render explicit Lua documentation comments without executing Lua.

Contiguous --- blocks support @function, @bus, @pref and @field declarations,
@param/@return, @payload, and @example ... @end fenced Lua examples.
Only explicit declarations are public; local and underscore helpers stay hidden.
"""
import re

GROUPS = {'ezui': 'ezui framework', 'services': 'Lua services',
          'engine': 'Lua engines', 'util': 'Lua utilities'}
BLOCK = re.compile(r'(?:^[ \t]*---[^\n]*(?:\n|$))+', re.M)
DECLARATION = re.compile(r'^@(function|bus|pref|field) (.+)$')


def entries(source):
    sections = []
    for match in BLOCK.finditer(source):
        values = [re.sub(r'^\s*--- ?', '', line) for line in match[0].splitlines()]
        declarations = [(i, DECLARATION.match(v)) for i, v in enumerate(values)]
        declarations = [(i, m) for i, m in declarations if m]
        if not declarations:
            continue
        # One declaration per block avoids ambiguous ownership of prose/tags.
        if len(declarations) != 1:
            raise ValueError('Use one @function/@bus/@pref/@field per --- block')
        index, declaration = declarations[0]
        kind, signature = declaration.groups()
        prefix = {'function': '', 'bus': 'Bus: ', 'pref': 'Preference: ', 'field': 'Field: '}[kind]
        heading = signature if kind == 'function' else '`' + signature + '`'
        sections.extend(['## ' + prefix + heading, ''])
        example = False
        for i, value in enumerate(values):
            if i == index:
                continue
            if value == '@example':
                sections.extend(['', '```lua'])
                example = True
            elif value == '@end' and example:
                sections.extend(['```', ''])
                example = False
            elif example:
                sections.append(value)
            elif value.startswith(('@param ', '@return ', '@payload ')):
                tag, text = value.split(' ', 1)
                sections.extend(['', '- ' + {'@param': 'Parameter: ', '@return': 'Returns: ',
                                            '@payload': 'Payload: '}[tag] + text])
            else:
                sections.append(value)
        if example:
            raise ValueError('Unclosed @example in ' + signature)
        sections.append('')
    return sections


def module_pages(root):
    pages = {}
    for group, title in GROUPS.items():
        links = ['# ' + title, '']
        if group == 'ezui':
            links.extend(['[Build screens with ezui](../../manual/ezui.md)', ''])
        else:
            links.extend(['[Use services and Lua modules](../../manual/lua-modules.md)', ''])
        for path in sorted((root / 'lua' / group).rglob('*.lua')):
            name = '.'.join(path.relative_to(root / 'lua').with_suffix('').parts).removesuffix('.init')
            source = path.read_text(encoding='utf-8')
            intro = []
            for line in source.splitlines():
                if not line.startswith('--') or line.startswith('---'):
                    break
                intro.append(line[3:] if line.startswith('-- ') else line[2:])
            try:
                body = entries(source)
            except ValueError as exc:
                raise ValueError(f'{path}: {exc}') from exc
            if not body:
                continue
            slug = name.replace('.', '/')
            if name == group:
                slug += '/entry'
            content = '\n'.join(['# ' + name, '', '```lua', 'local module = require("' + name + '")',
                                 '```', '', *intro, '', *body])
            pages['api/' + slug + '/index.md'] = (content, path.relative_to(root).as_posix())
            links.append('- [' + name + '](./' + slug.removeprefix(group + '/') + '/)')
        pages['api/' + group + '/index.md'] = ('\n'.join(links) + '\n', 'tools/lua_module_docs.py')
    return pages
