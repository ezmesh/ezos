#!/usr/bin/env python3
"""Host test: the manual's table of contents and the generated Menu reference.

Checks that lua/docs/manual/toc.json lists every manual page exactly once,
that the pages embedded in firmware are printable ASCII (the on-device
fonts draw nothing else), that every link between manual pages names its
target by that page's title, and that the menu parser still understands
lua/screens/menu.lua. Needs no third-party packages.
Run: python3 tools/tests/manual_toc.py
"""
import posixpath
import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))

import manual_toc  # noqa: E402
from generate_lua_docs import parse_menu_file  # noqa: E402

errors = manual_toc.check(ROOT)
assert not errors, "\n".join(errors)

# The checker itself: a missing page, a page listed twice, an entry
# without a source and an empty group must each be reported.
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    manual = root / manual_toc.MANUAL_DIR
    (manual / "settings").mkdir(parents=True)
    (root / manual_toc.WEB_DIR).mkdir(parents=True)
    for name in ("index", "messages", "settings/power", "orphan"):
        (manual / f"{name}.md").write_text(f"# {name}\n")
    (root / manual_toc.WEB_DIR / "install.md").write_text("# Install\n")
    (root / manual_toc.TOC_FILE).write_text(
        '{"groups": ['
        '{"title": "A", "pages": ["index", "messages", "install", "menu/index"]},'
        '{"title": "B", "section": "Developers", "pages": ["settings/power", "messages", "ghost"]},'
        '{"title": "C", "pages": []}]}')
    found = manual_toc.check(root)
    assert len(found) == 4, found
    for needle in ("messages is listed twice", "ghost is in the TOC", "orphan.md is not in",
                   "group 'C' has no pages"):
        assert any(needle in e for e in found), (needle, found)
    groups = manual_toc.load(root)
    assert groups[0][2] == "Manual" and groups[1][2] == "Developers"
    assert manual_toc.sources(root)["install"].name == "install.md"

for path in sorted((ROOT / manual_toc.MANUAL_DIR).rglob("*.md")):
    for number, line in enumerate(path.read_bytes().split(b"\n"), 1):
        bad = [b for b in line if not 0x20 <= b <= 0x7E]
        assert not bad, f"{path.relative_to(ROOT)}:{number}: byte 0x{bad[0]:02x} is not printable ASCII"
    # The device shows about 13 lines of 45 characters, so a long page is
    # many screens of scrolling with no way to jump. Longer material belongs
    # in docs/manual-web/. H3 draws at the size of H2, so it adds no level.
    lines = path.read_text().split("\n")
    assert len(lines) <= 125, f"{path.relative_to(ROOT)}: {len(lines)} lines; embedded pages stay under 125"
    assert not any(line.startswith("### ") for line in lines), (
        f"{path.relative_to(ROOT)}: use H2 only; H3 looks the same as H2 on the device")

# Links between manual pages. The on-device reader underlines a link but
# cannot follow it, so the label has to be the exact title the reader will
# look for in the Help list. A paragraph line that starts with "> " (a menu
# path wrapped at the wrong word) would render as a quotation.
sources = manual_toc.sources(ROOT)
titles = {}
for page_id, path in sources.items():
    heading = re.search(r"^# (.+)$", path.read_text(), re.M)
    assert heading, f"{path.relative_to(ROOT)}: no H1"
    titles[page_id] = heading.group(1).strip()
for page_id, path in sorted(sources.items()):
    text = path.read_text()
    prose = re.sub(r"^```.*?^```", "", text, flags=re.S | re.M)
    for number, line in enumerate(prose.split("\n"), 1):
        assert not line.lstrip().startswith("> "), (
            f"{path.relative_to(ROOT)}: a line starts with '> ' and would render as a quotation: {line!r}")
    flat = re.sub(r"\s*\n\s*", " ", prose)
    for label, target, anchor in re.findall(r"\[([^\]]+)\]\((?!https?:)([^)#\s]+\.md)(#[^)]*)?\)", flat):
        resolved = posixpath.normpath(posixpath.join(posixpath.dirname(page_id), target))[:-3]
        if resolved.startswith(".."):
            continue  # a technical note outside the manual, e.g. ../remote-control.md
        assert resolved in titles, f"{page_id}: link to missing page {target}"
        assert anchor or label == titles[resolved], (
            f"{page_id}: link label {label!r} should be the title {titles[resolved]!r}")

tabs = parse_menu_file(ROOT / "lua/screens/menu.lua")
by_id = {tab.id: tab for tab in tabs}
for wanted in ("comm", "apps", "tools", "system"):
    assert wanted in by_id and by_id[wanted].entries, f"menu tab {wanted!r} not parsed"
labels = [entry.label for entry in by_id["comm"].entries]
assert "Messages" in labels and "Contacts" in labels, labels
# Section labels inside the Settings tab are not screens.
assert "CONNECTIONS" not in [entry.label for entry in by_id["system"].entries]

print(f"manual_toc.py: ok ({sum(len(g[1]) for g in manual_toc.load(ROOT))} pages, "
      f"{sum(len(t.entries) for t in tabs)} menu entries)")
