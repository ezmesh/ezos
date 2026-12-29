"""The What's New screen reads "@changelog.json" through ez.docs.read, so
the doc embedder must pick up lua/docs/changelog.json next to the
Markdown pages, and the file must carry the `versions` list the screen
parses."""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import embed_lua_scripts as embed  # noqa: E402

docs = dict(embed.find_doc_files(ROOT))
assert "@changelog.json" in docs, "changelog.json is not embedded"
assert "@manual/toc.json" in docs, "manual TOC is not embedded"

screen = (ROOT / "lua/screens/settings/whats_new.lua").read_text()
assert '"@changelog.json"' in screen, "whats_new.lua reads another path"

versions = json.loads(docs["@changelog.json"].read_text())["versions"]
assert isinstance(versions, list) and versions, "changelog has no versions"
print(f"embed_changelog: ok ({len(versions)} versions)")
