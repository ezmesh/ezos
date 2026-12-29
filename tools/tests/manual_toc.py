#!/usr/bin/env python3
"""Host test: the manual's table of contents and the generated Menu reference.

Checks that lua/docs/manual/toc.json lists every manual page exactly once,
that the pages embedded in firmware are printable ASCII (the on-device
fonts draw nothing else), and that the menu parser still understands
lua/screens/menu.lua. Needs no third-party packages.
Run: python3 tools/tests/manual_toc.py
"""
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
