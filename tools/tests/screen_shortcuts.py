"""Every bare-letter shortcut on a screen must also be in its actions menu.

Issues #547 / #548: trackball-only and touch-only users cannot type a
letter, so an action bound only to one is unreachable for them. Screens
reach their actions sheet through Alt+M, the top bar "more" icon or (on
fullscreen screens) a top-right corner hold, so a menu item covers every
input method.

The scan is textual. A screen file binds a letter when it compares a key
character against a one-character literal, e.g. `key.character == "p"`,
`c == "f"` or `ch == 'z'`. Each such letter must appear in the file as a
menu item's `key = "p"` field (shown on the right of the menu row), or in
a `-- menu-keys: e y r` comment next to menu items whose keys are built
from a table. Letters that are not actions (q as a Back alias, WASD as
arrows, keys typed into a text editor) go in ALLOW with the reason.
"""
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parents[2]
SCREENS = root / "lua" / "screens"

BIND = re.compile(
    r"""\b(?:key\.character|k\.character|c|ch|lc|letter)\s*==\s*["']([A-Za-z0-9])["']""")
MENU_KEY = re.compile(r"""\bkey\s*=\s*["']([A-Za-z0-9])["']""")
MENU_KEYS_NOTE = re.compile(r"--\s*menu-keys:\s*([A-Za-z0-9 ]+)")
HAS_MENU = re.compile(r"function\s+\w+[:.]menu\s*\(|\bmenu\s*=\s*function")

# path relative to lua/screens -> {letter: reason}
ALLOW = {
    "desktop.lua": {
        "q": "quick settings; its hint-bar keycap is tappable",
        "n": "notifications; its hint-bar keycap is tappable",
        "s": "search; its hint-bar keycap is tappable",
        "m": "opens the main menu; the 'Alt+M menu' hint is tappable",
        "u": "only while an update notice is shown, and the notice is tappable",
        "w": "next wallpaper; also Settings > Display > Wallpaper",
    },
    "apps/editor.lua": {
        c: "Alt chords inside the text editor (text entry; Alt+S/O/N/Z/Q)"
        for c in "qzson"
    },
    "chat/messages.lua": {"m": "opens this screen's actions menu"},
    "tools/pixel_fix.lua": {"q": "alias for Back"},
    "tools/file_manager.lua": {"q": "alias for Back in the file action dialogs"},
    "tools/map_loader.lua": {
        "q": "alias for Back in the archive actions page",
        "m": "bare M opens the archive actions that Alt+M also lists",
    },
    "games/snake.lua": {c: "WASD alias for the arrow keys" for c in "wasd"},
    "games/tetris.lua": dict(
        {c: "WASD alias for the arrow keys" for c in "wasd"},
        q="alias for Back"),
    "games/breakout.lua": {"q": "alias for Back"},
    "apps/calculator.lua": {"m": "Alt+M check that hands the chord to the actions menu"},
    "games/solitaire.lua": {"q": "alias for Back"},
    "games/sudoku.lua": {"q": "alias for Back"},
    "games/minesweeper.lua": {"q": "alias for Back"},
}

failures = []
seen_allow = set()
for path in sorted(SCREENS.rglob("*.lua")):
    rel = path.relative_to(SCREENS).as_posix()
    src = path.read_text()
    bound = {m.lower() for m in BIND.findall(src)}
    if not bound:
        continue
    allow = ALLOW.get(rel, {})
    seen_allow.add(rel)
    keys = {m.lower() for m in MENU_KEY.findall(src)}
    for note in MENU_KEYS_NOTE.findall(src):
        keys.update(note.lower().split())
    missing = sorted(bound - keys - set(allow))
    if missing:
        if not HAS_MENU.search(src):
            failures.append(f"{rel}: binds {', '.join(missing)} but defines no menu(self)")
        else:
            failures.append(f"{rel}: binds {', '.join(missing)} with no menu item key")
    stale = sorted(set(allow) - bound)
    if stale:
        failures.append(f"{rel}: ALLOW lists {', '.join(stale)}, which is no longer bound")

for rel in sorted(set(ALLOW) - seen_allow):
    failures.append(f"{rel}: in ALLOW but binds no letters (remove the entry)")

if failures:
    print("Letter shortcuts missing from the actions menu (#547):")
    for f in failures:
        print("  " + f)
    sys.exit(1)
print("screen_shortcuts: ok")
