#!/usr/bin/env python3
"""Check local HTML links/assets and fragment IDs; optionally exercise HTTP serving."""
import argparse
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urljoin, urlsplit
from urllib.request import urlopen


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.ids = set()
        self.duplicates = []
        self.links = []
        self.feed(path.read_text(encoding='utf-8'))

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            if attrs['id'] in self.ids:
                self.duplicates.append(attrs['id'])
            self.ids.add(attrs['id'])
        for attr in ('href', 'src'):
            if attr in attrs:
                self.links.append(attrs[attr])


def check(root, base=None, required=()):
    pages = {p.resolve(): Page(p) for p in root.rglob('*.html')}
    errors = [f'missing required file {r}' for r in required if not (root / r).is_file()]
    checked = set()
    for path, page in pages.items():
        errors.extend(f'{path.relative_to(root)}: duplicate ID {ident}' for ident in page.duplicates)
        for link in page.links:
            url = urlsplit(link)
            if url.scheme or url.netloc:
                continue
            target = ((root / unquote(url.path).lstrip('/')) if url.path.startswith('/')
                      else path.parent / unquote(url.path)).resolve() if url.path else path
            if target.is_dir():
                target /= 'index.html'
            if not target.is_file():
                errors.append(f'{path.relative_to(root)}: missing {link}')
            elif url.fragment and target in pages and unquote(url.fragment) not in pages[target].ids:
                errors.append(f'{path.relative_to(root)}: missing anchor {link}')
            if base and target.is_file() and target not in checked:
                checked.add(target)
                with urlopen(urljoin(base, str(target.relative_to(root)))) as response:
                    if response.status != 200:
                        errors.append(f'HTTP {response.status}: {target}')
    print(f'Checked {len(pages)} HTML pages, {sum(len(p.links) for p in pages.values())} links; {len(errors)} errors.')
    for error in errors:
        print(error)
    return len(errors)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[1] / 'docs')
    parser.add_argument('--base-url', help='For example http://127.0.0.1:8765/')
    parser.add_argument('--require', action='append', default=[], metavar='PATH',
                        help='File under the root that must exist, e.g. sim/index.wasm (files only\n'
                             'fetched by scripts are not seen as links). Repeatable.')
    args = parser.parse_args()
    raise SystemExit(bool(check(args.root.resolve(), args.base_url, args.require)))
