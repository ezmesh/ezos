# ezme.sh documentation site

`python tools/generate_lua_docs.py` is the entry point. Install the pinned
renderer first with `python -m pip install -r tools/requirements-docs.txt`.
Edit `page.html`, `site.css`, `site.js`, or `tools/docs_site.py`, then regenerate
to preview. The generated site under `docs/` is git-ignored: CI builds and
deploys it from `main`. Do not edit the generated copies.

The generator emits the landing page, manual, Lua API, message-bus reference,
two technical-note pages, shared assets/search index, CNAME and .nojekyll.
Generated Markdown remains available for copying to SD. Hand-written sources
under `lua/docs/manual/` remain ASCII and keep their on-device structure.
The header reports package.json's version and CHANGELOG.md's release date;
there are no build timestamps, Git history dependencies or CDN assets.

All web links resolve from the origin root. `/manual/settings/` and
`/manual/menu/` are the generated references; `/manual/settings.html` and the
other `.html` pages are the hand-written guides. `docs/console/` is built
separately and remains ignored by Git.

The manual's sidebar groups and their order come from
`lua/docs/manual/toc.json` (read through `tools/manual_toc.py`); the same file
orders the Help list on the device. The build stops when a manual page is not
in the TOC exactly once, or when the menu parser finds no entries in
`lua/screens/menu.lua`. `/manual/` is `lua/docs/manual/index.md` plus a
generated list of all pages. Web-only guides go in `docs/manual-web/`.
`REDIRECTS` in `docs_site.py` lists the addresses of pages that were merged
(`/offline-maps.html`, `/manual/maps/`, `/manual/overview.html`); each gets a
stub that forwards to the new page.

Lua-only references come from explicit comments in `lua/ezui`, `lua/services`,
`lua/engine` and `lua/util`. See CLAUDE.md for `@function`, `@bus`, `@pref` and
`@field` conventions. CI checks public-function and emitted-event coverage.
The sidebar keeps these four groups separate from the C++ bindings.

Fenced examples use build-time Pygments highlighting through Markdown's
`codehilite` extension. Language tags are required for highlighting; untagged
blocks and unknown languages stay plain (no language guessing). CSS uses the
system dark/light preference; code needs neither JavaScript nor CDN assets.

## Review findings

The original generated directories were absent from the checkout and ignored
by Git. The workflow's `git diff docs/` check therefore could not detect new,
untracked generated output. The original generator was run and its HTML read
before replacement. Concrete issues found:

- None of the 20 hand-written manual pages were copied or rendered; the
  message-bus reference existed only as Markdown.
- Manual settings links targeted fragment IDs that the renderer never emitted.
  The maps guide linked to `/tools/maps/README.md` and `maps/settings/`, neither
  of which exists in the publication. API Markdown's manual backlink climbed
  one directory too far. Cross-module bus links pointed at the current page.
- Three independent HTML/CSS paths disagreed on layout and theme. Manual
  navigation was only a Back link; API navigation was a flat module list.
- Numbered lists became paragraphs; nested lists lost their hierarchy. Heading
  and emphasis substitutions ran before fenced-code protection. Table rows
  containing `---` were discarded; pipe characters could split generated cells.
- No shared search, sidebar tree, TOC, manual heading permalinks, skip link or
  deliberate focus styling. Manual pages lacked a main landmark. Accent-colored
  text in the light palette had poor contrast; wide tables could overflow phones.
- The deployment overwrote the root with a redirect, preventing a useful share
  landing experience. Console links/base still assumed the old project prefix.
- Console referenced a nonexistent Apple touch icon; favicon references were
  rooted outside the console's own build output.

## Verification

```sh
python -m unittest discover -s tools/tests -p 'docs_site*test.py'
python tools/generate_lua_docs.py
(cd console && npm ci && npm run build)
python tools/check_docs_links.py
python -m http.server 8873 --bind 127.0.0.1 --directory docs
# In another terminal:
python tools/check_docs_links.py --base-url http://127.0.0.1:8873/
```

Optional browser regression checks use Playwright and installed Chromium:

```sh
npm install --prefix /tmp/ezos-browser playwright
NODE_PATH=/tmp/ezos-browser/node_modules node tools/tests/docs_site_smoke.cjs
```

Set `DOCS_URL` for another local port. Tests cover keyboard skip/focus, search,
TOC highlighting, mobile menu/overflow, no-JavaScript navigation, plain and
opaque shares, unsupported versions, malformed fields, HTML injection and
fragment privacy. Screenshots are written to `/tmp/ezos-{home,mobile,manual}.png`.
The share panel never decrypts, verifies, imports, or transmits a share; it only
shows allowlisted plain fields from sharing.lua. Every field uses textContent.

CI installs the renderer, checks Markdown regressions and regeneration (including
untracked output), builds the console, and checks all local links/fragment IDs.
Only pushes to main upload/deploy Pages. PRs and workflow_dispatch only validate.

## Owner's publication steps

1. Merge/push the commits to main when ready; this work does not push them.
2. In the ezmesh/ezos repository, Settings > Pages, use **GitHub Actions** as the
   source and set **Custom domain** to `ezme.sh`. A CNAME artifact alone does not
   configure a custom domain when deploying through Actions.
3. At the DNS provider, point the apex (`@`) to GitHub Pages with an ALIAS/ANAME
   to `ezmesh.github.io`, or use these A records: `185.199.108.153`,
   `185.199.109.153`, `185.199.110.153`, `185.199.111.153`.
   Optional IPv6 AAAA records: `2606:50c0:8000::153`, `2606:50c0:8001::153`,
   `2606:50c0:8002::153`, `2606:50c0:8003::153`.
   Optional `www` CNAME: `ezmesh.github.io` (no repository path).
4. After the DNS check and certificate provisioning complete, enable **Enforce
   HTTPS**. Check the home page, `/console/`, manual/API pages and a share URL.
   GitHub also supports verifying domain ownership through its account/org
   Pages settings with a TXT record; use the value GitHub supplies.

See GitHub's [custom domain instructions](https://docs.github.com/en/pages/configuring-a-custom-domain-for-your-github-pages-site/managing-a-custom-domain-for-your-github-pages-site)
and [HTTPS instructions](https://docs.github.com/en/pages/getting-started-with-github-pages/securing-your-github-pages-site-with-https).

No DNS or repository settings are changed by the generator. Browser checks do
not flash hardware. npm ci reports existing console dependency advisories;
upgrading the flasher's dependencies is outside this documentation change.

Manual screenshots are web-only: `screenshots.json` places figures after an
HTML marker in the specified page. The build fails if a placement disappears.
Neither embedded manuals nor generated SD Markdown receives image markup.
Original captures live in `screenshots/`, copied to `docs/assets/screenshots/`.
Capture with `tools/remote/ez_remote.py /dev/ttyACM0 -s capture.bmp`, then save
as an optimized PNG with Pillow. Review captures for private content before
committing. Captures cover Desktop, communication, apps, games and settings on a real
T-Deck. Chat/contact and reader/editor examples use temporary RAM-only data;
no example messages were sent or files saved. Desktop uses green-coastline;
wallpaper preferences were restored after capture. Home node shows the
unpaired setup view without changing pairing. Keep alt text and captions meaningful and update
placements when guide structure changes. The sidebar SVG is copied unchanged
from `assets/brand/ezos-logo-transparent.svg`.
