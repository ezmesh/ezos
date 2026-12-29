"""Shared, deterministic web renderer invoked by generate_lua_docs.py."""
import html
import json
import posixpath
import re
import shutil
from pathlib import Path
from string import Template
from urllib.parse import urlsplit, urlunsplit

import markdown
from markdown.extensions.toc import slugify

REPO = "https://github.com/ezmesh/ezos/blob/main/"


def plain(value):
    return html.unescape(re.sub(r"<[^>]+>", "", value))


def render(content, anchors=None):
    anchors = anchors or {}
    def slug(value, separator):
        # Function names retain underscores, matching existing API links.
        return anchors.get(value, slugify(value, separator))
    md = markdown.Markdown(extensions=["fenced_code", "codehilite", "tables", "toc", "sane_lists"],
                           extension_configs={"toc": {"slugify": slug},
                                              "codehilite": {"guess_lang": False}}, tab_length=2)
    body = md.convert(content)
    toc = []
    def heading(match):
        level, ident, text = match.groups()
        title = plain(text)
        if level != "1":
            toc.append((ident, title, level))
        return (f'<h{level} id="{ident}">{text}<a class="anchor" href="#{ident}" '
                f'aria-label="Link to section: {html.escape(title, quote=True)}">#</a></h{level}>')
    body = re.sub(r'<h([1-6]) id="([^"]+)">(.*?)</h\1>', heading, body, flags=re.S)
    body = body.replace('<table>', '<div class="table-scroll" tabindex="0" role="region" aria-label="Reference table"><table>')
    body = body.replace('</table>', '</table></div>').replace('<pre>', '<pre tabindex="0">')
    return body, toc


def web_url(path):
    return "/" + path.removesuffix(".md") + ".html"


def navigation_group(url):
    """Keep Lua-only modules out of the C++ binding navigation group."""
    for group in ('ezui', 'services', 'engine', 'util'):
        prefix = '/api/' + group + '/'
        if url.startswith(prefix):
            return prefix
    for prefix in ('/manual/', '/api/'):
        if url.startswith(prefix):
            return prefix
    if url in ('/meshcore-protocol.html', '/remote-control.html'):
        return 'notes'
    return None


# Manual pages that end with a link into the browser simulator (docs/sim/,
# built by .github/workflows/docs.yml). The value is a ?screen= name from
# the whitelist in tools/sim/web/shell.html. HTML only: the on-device copy
# of the manual has no use for it.
SIM_LINKS = {
    "manual/basics.md": ("desktop", "Try the Desktop in the simulator"),
    "manual/first-message.md": ("contacts", "Do this tutorial in the simulator"),
    "manual/settings/display.md": ("settings", "Try Display settings in the simulator"),
    "manual/settings/radio.md": ("radio", "Try Radio settings in the simulator"),
    "manual/calculator.md": ("calculator", "Try the Calculator in the simulator"),
    "manual/simulator.md": ("desktop", "Open the browser simulator"),
    "manual/radio-monitor.md": ("radio-monitor", "Try Radio monitor in the simulator"),
    "manual/clock.md": ("clock", "Try the Clock in the simulator"),
    "manual/paint.md": ("paint", "Try Paint in the simulator"),
    "manual/games.md": ("tetris", "Try Tetris in the simulator"),
}


# URLs of pages that were merged into another page. Each gets a stub that
# forwards to the new address, so links from older releases, forum posts
# and search engines keep working.
REDIRECTS = {
    "manual/overview.html": "/manual/",
    "manual/getting-started.html": "/manual/first-boot.html",
    "manual/maps/index.html": "/manual/offline-maps.html",
    "offline-maps.html": "/manual/offline-maps.html",
    "manual/settings/remote-control.html": "/manual/remote-control.html",
    "manual/settings/home-node.html": "/manual/home-node/overview.html",
    "manual/relay-filter.html": "/manual/spam-filter.html",
    "manual/apps.html": "/manual/editor.html",
    "manual/settings/apps.html": "/manual/install-apps.html",
}


def nav_group(label, entries, url, toc):
    """One collapsible sidebar group; open when it holds the current page."""
    active = any(u == url for u, _ in entries)
    out = f'<details class="nav-group"{" open" if active else ""}><summary>{html.escape(label)}</summary><ul>'
    for u, name in entries:
        current = u == url
        out += f'<li><a href="{u}"' + (' aria-current="page"' if current else '') + f'>{html.escape(name)}</a>'
        if current and toc:
            out += '<details class="page-toc" open><summary>On this page</summary><ul class="toc">'
            out += ''.join(f'<li class="level-{level}"><a href="#{ident}">{html.escape(text)}</a></li>' for ident, text, level in toc)
            out += '</ul></details>'
        out += '</li>'
    return out + '</ul></details>'


def build_site(root, pages, manual_nav):
    """Render `pages` to docs/.

    manual_nav is the manual's table of contents from
    lua/docs/manual/toc.json: [(group title, [(url, page title), ...],
    sidebar section), ...] in reading order.
    """
    docs = root / "docs"
    assets = docs / "assets"
    assets.mkdir(exist_ok=True)
    sources = root / "tools/docs_site"
    for name in ("site.css", "site.js", "favicon.svg"):
        shutil.copyfile(sources / name, assets / name)
    shutil.copyfile(root / "assets/brand/ezos-logo-transparent.svg", assets / "ezos-logo.svg")
    shutil.copytree(sources / "screenshots", assets / "screenshots", dirs_exist_ok=True)
    screenshots = json.loads((sources / "screenshots.json").read_text())
    (docs / "CNAME").write_text("ezme.sh\n")
    (docs / ".nojekyll").write_text("")
    version = json.loads((root / "package.json").read_text())["version"]
    # Header shows the latest dated release; omit the date if none exists yet.
    dated = re.search(r"^## .*? - (\d{4}-\d{2}-\d{2})", (root / "CHANGELOG.md").read_text(), re.M)
    date = f"<span>Release updated {dated.group(1)}</span>" if dated else ""
    template = Template((sources / "page.html").read_text())
    rendered = {}
    for path, (content, source, anchors) in pages.items():
        heading = re.search(r"^# (.+)$", content, re.M)
        if not heading:
            raise ValueError(f"{source}: page {path} has no '# Title' heading")
        title = heading.group(1)
        body, toc = render(content, anchors)
        if path in SIM_LINKS:
            screen, label = SIM_LINKS[path]
            body += f'<p class="sim-link"><a class="button" href="/sim/?screen={screen}">{label} \u2197</a></p>'
        for shot in screenshots.get(path, []):
            figure = (f'<figure class="device-screen"><img src="/assets/screenshots/{shot["file"]}" '
                      f'width="320" height="240" loading="lazy" alt="{html.escape(shot["alt"], quote=True)}">'
                      f'<figcaption>{html.escape(shot["caption"])}</figcaption></figure>')
            marker = shot["after"]
            if marker not in body:
                raise ValueError(f"{path}: screenshot placement missing: {marker}")
            body = body.replace(marker, marker + figure, 1)
        # Resolve Markdown links against their source page, and serve HTML.
        def link(match):
            attr, href = match.groups()
            url = urlsplit(html.unescape(href))
            if url.scheme or url.netloc or not url.path:
                return match.group(0)
            target = posixpath.normpath(posixpath.join('/' + posixpath.dirname(path), url.path))
            if url.path.endswith('/'):
                target += '/'
            if target.lstrip('/') in pages:
                target = web_url(target.lstrip('/'))
            return f'{attr}="{html.escape(urlunsplit(("", "", target, url.query, url.fragment)), quote=True)}"'
        body = re.sub(r'(href|src)="([^"]+)"', link, body)
        rendered[web_url(path)] = (title, body, toc, source)

    cards = [
        ("Manual", "/manual/", "Use", "yellow", "First boot, messaging, maps, settings and troubleshooting, in reading order."),
        ("Install", "/manual/install.html", "Start", "green", "Flash a T-Deck Plus from your browser and set it up before first boot."),
        ("Simulator", "/sim/", "Try", "yellow", "Run ezOS in your browser, with a made-up mesh to explore."),
        ("Build apps", "/manual/ezui.html", "Develop", "blue", "Write a screen in Lua, then look up the API and the message bus."),
        ("Web console", "/console/", "Flash", "green", "The installer itself: pick a release, set your options, flash over USB."),
        ("Protocol notes", "/meshcore-protocol.html", "Understand", "red", "Read the MeshCore wire-format and interoperability notes."),
        ("GitHub", "https://github.com/ezmesh/ezos", "Source", "blue", "Browse the code, report an issue, or contribute a change."),
    ]
    home = '''<section id="share-panel" class="share-panel" hidden aria-labelledby="share-title"><p class="eyebrow">Shared with ezOS</p><h2 id="share-title">Device share</h2><p id="share-summary"></p><dl id="share-fields"></dl><p>Open this on your ezOS device / scan or paste it in the app.</p><p class="muted">This preview stays in your browser. The URL fragment is never sent to a server. It does not verify the sender or accept the share.</p></section>
<noscript><p>Received a share link? Open it on your ezOS device, or enable JavaScript for a local preview.</p></noscript>
<h1>Take your world<br><span class="accent">off-grid.</span></h1>
<p class="intro">ezOS is an open-source operating system for the LilyGo T-Deck Plus. It sends encrypted messages over a LoRa mesh (MeshCore) without a phone network, shows offline maps with GPS, and runs apps written in Lua.</p>
<p class="intro-need">You need a T-Deck Plus. A microSD card adds maps, and Wi-Fi adds firmware updates and the App Store. ezOS is in early development: expect changes between releases.</p>
<div class="hero-links"><a class="button" href="/manual/install.html">Install ezOS <span aria-hidden="true">↗</span></a><a href="/sim/">Try it in your browser →</a><a href="/manual/">Read the manual →</a></div>
<figure class="device"><img src="/tdeck-composite.png" width="1280" alt="LilyGo T-Deck Plus running ezOS, with its display, trackball and compact keyboard"><figcaption>ezOS on a LilyGo T-Deck Plus.</figcaption></figure>
<h2 id="explore">Explore ezOS<a class="anchor" href="#explore" aria-label="Link to Explore ezOS">#</a></h2><div class="cards">'''
    for title, href, tag, color, description in cards:
        home += f'<a class="card" href="{href}"><span class="tag {color}">{tag}</span><span class="card-arrow" aria-hidden="true">↗</span><h3>{title}</h3><p>{description}</p></a>'
    home += '</div>'
    rendered['/index.html'] = ('ezOS — an off-grid handheld OS', home, [], 'README.md')

    search = []
    for url, (title, body, toc, source) in rendered.items():
        nav = '<a class="nav-home" href="/"' + (' aria-current="page"' if url == '/index.html' else '') + '>Overview</a>'
        # Manual groups come from the TOC file in reading order. The API
        # groups have no hand-written order and stay sorted by title.
        listed = {u for _, entries, _ in manual_nav for u, _ in entries}
        missing = [u for u in rendered if navigation_group(u) == '/manual/' and u not in listed]
        if missing:
            raise ValueError(f"manual pages missing from the TOC: {missing}")
        sections = []
        for label, entries, section in manual_nav:
            if section not in sections:
                sections.append(section)
        if "Developers" not in sections:
            sections.append("Developers")
        for section in sections:
            nav += f'<p class="nav-section">{html.escape(section)}</p>'
            for label, entries, group_section in manual_nav:
                if group_section == section:
                    nav += nav_group(label, entries, url, toc)
            if section != "Developers":
                continue
            for prefix, label in (("/api/", "ez.* API (firmware)"),
                                  ("/api/ezui/", "Lua UI framework"),
                                  ("/api/services/", "Lua services"),
                                  ("/api/engine/", "Lua engines"),
                                  ("/api/util/", "Lua utilities"), ("notes", "Technical notes")):
                entries = [(u, data[0]) for u, data in rendered.items()
                           if navigation_group(u) == prefix]
                entries.sort(key=lambda e: (not e[0].endswith('/index.html') or e[0].count('/') > 2, e[1].lower()))
                nav += nav_group(label, entries, url, toc)
        nav += '<a class="nav-home" href="/console/">Web console / flasher ↗</a>'
        nav += '<a class="nav-home" href="/sim/">Simulator ↗</a>'
        description = re.sub(r'\s+', ' ', plain(body)).strip()[:180]
        output = template.substitute(title=html.escape(title), description=html.escape(description, quote=True),
                                     navigation=nav, version=html.escape(version), date=date,
                                     source=REPO + source, content=body)
        target = docs / url.lstrip('/')
        # A manual page may sit in a folder that holds no generated
        # Markdown (home-node/), so nothing created the folder earlier.
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(output, encoding='utf-8')
        search.append(dict(title=title, url=url, text=re.sub(r'\s+', ' ', plain(body))))
    for old, target in REDIRECTS.items():
        stub = docs / old
        stub.parent.mkdir(parents=True, exist_ok=True)
        stub.write_text('<!doctype html>\n<html lang="en"><head><meta charset="utf-8">'
                        f'<meta http-equiv="refresh" content="0; url={target}">'
                        f'<link rel="canonical" href="{target}"><title>Page moved</title></head>'
                        f'<body><p>This page moved to <a href="{target}">{target}</a>.</p></body></html>\n',
                        encoding='utf-8')
    (assets / 'search.json').write_text(json.dumps(search, ensure_ascii=False, separators=(',', ':')) + '\n')
