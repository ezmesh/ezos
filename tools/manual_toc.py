"""Reading order of the manual, shared by the docs site and the checks.

lua/docs/manual/toc.json is the only place that orders manual pages. The
web sidebar (tools/docs_site.py), the /manual/ start page and the on-device
Help list (lua/util/manual_toc.lua) all read it. A page id is the path
under the manual without ".md": "messages", "settings/power". Ids in
GENERATED name reference pages that tools/generate_lua_docs.py writes
and that exist only on the web and on the SD card.
"""
import json
from pathlib import Path

MANUAL_DIR = Path("lua/docs/manual")
TOC_FILE = MANUAL_DIR / "toc.json"
# Web-only guides: too long or too host-bound to embed in firmware. Same
# id namespace as the embedded pages, so a page can move between the two
# directories without changing its URL or its place in the TOC.
WEB_DIR = Path("docs/manual-web")
GENERATED = ("menu/index", "settings/index")


def load(root):
    """Return the groups as [(title, [page id, ...], section), ...].

    `section` is the sidebar heading the group is listed under on the web:
    "Manual" unless the group names another one ("Developers"). The
    on-device Help list ignores it.
    """
    data = json.loads((Path(root) / TOC_FILE).read_text(encoding="ascii"))
    return [(group["title"], list(group["pages"]), group.get("section", "Manual"))
            for group in data["groups"]]


def sources(root):
    """Map every hand-written page id to its Markdown file."""
    root = Path(root)
    found = {}
    for directory in (MANUAL_DIR, WEB_DIR):
        if not (root / directory).is_dir():
            continue
        for path in sorted((root / directory).rglob("*.md")):
            page = path.relative_to(root / directory).with_suffix("").as_posix()
            if page in found:
                raise ValueError(f"{path}: page id {page} also exists as {found[page]}")
            found[page] = path
    return found


def check(root):
    """Return a list of problems; empty when every page is listed once."""
    errors = []
    pages = sources(root)
    seen = {}
    for title, ids, _section in load(root):
        if not ids:
            errors.append(f"group {title!r} has no pages")
        for page in ids:
            if page in seen:
                errors.append(f"{page} is listed twice ({seen[page]!r} and {title!r})")
            seen[page] = title
            if page not in pages and page not in GENERATED:
                errors.append(f"{page} is in the TOC but has no Markdown source")
    for page in pages:
        if page not in seen:
            errors.append(f"{pages[page]} is not in {TOC_FILE}")
    for page in GENERATED:
        if page in pages:
            errors.append(f"{pages[page]} collides with a generated reference page")
    return errors
