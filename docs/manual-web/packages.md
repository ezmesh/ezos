# Build and publish a package

A package is one `.ezpkg` file that holds an app: its Lua files, optional
data files and a manifest. Users install it from an SD card or from the
App Store, and it appears in the Menu next to the built-in apps. This page
shows how to build one, test it, and get it into the App Store.

You need Python 3, a clone of the
[ezOS repository](https://github.com/ezmesh/ezos) and a screen that works.
[Your first app](first-app.md) gets you that far.

Packages run with the same access as built-in Lua. There is no sandbox.

## 1. Lay out the folder

Each package has a folder under `packages/` named after its id:

```text
packages/counter/
    manifest.json
    main.lua
```

The entry file returns a screen definition. It does not push the screen:
the launcher creates it with the result of `initial_state()` (or an empty
table) and pushes it.

```lua
local ui = require("ezui")

local Counter = { title = "Counter" }

function Counter.initial_state()
    return { count = 0 }
end

function Counter:build(state)
    return ui.vbox({ gap = 8, padding = 12 }, {
        ui.text_widget("Count: " .. state.count),
        ui.button("Add one", { on_press = function()
            self:set_state({ count = state.count + 1 })
        end }),
    })
end

return Counter
```

To split the app over several files, list them in the manifest and load
them with `require("pkg.<id>.<module>")`. For example
`require("pkg.counter.lib.score")` loads `lib/score.lua` from the
package.

## 2. Write the manifest

`packages/counter/manifest.json`:

```json
{
  "id": "counter",
  "name": "Counter",
  "summary": "Counts button presses",
  "version": "1.0.0",
  "api": 1,
  "category": "tools",
  "entry": "main.lua",
  "icon": "hash",
  "permissions": [],
  "files": ["main.lua"]
}
```

| Field | Required | Rules |
|-------|----------|-------|
| `id` | yes | 1 to 12 characters from `a-z`, `0-9` and `_`. `inbox` and `store` are reserved. It names the install folder and the `pkg.<id>` module prefix. |
| `name` | yes | 1 to 32 printable ASCII characters. Shown in the Menu. |
| `summary` | no | Up to 80 printable ASCII characters. Shown under the name. |
| `version` | yes | `MAJOR.MINOR.PATCH`. |
| `api` | yes | The package API level you built against. Use the current `packages.PKG_API`, which is 1. |
| `min_firmware` | no | `MAJOR.MINOR.PATCH`. Older firmware refuses the install. |
| `category` | no | Menu tab: `comm` (Chat), `apps`, `tools`, `games` or `system` (Settings). Anything else goes to Apps. |
| `entry` | yes | A listed `.lua` file that returns a screen definition. |
| `icon` | no | Name of a built-in pixel icon, for example `hash`, `gamepad`, `rocket`, `map`, `clock` or `file_text`. The names are the keys in `lua/ezui/pixel_icons.lua`. |
| `permissions` | no | List of lowercase words describing what the app uses. Shown to the user before install as "Uses: ...". Nothing enforces it. |
| `files` | no | Paths to include, relative to the folder. When you leave it out, every file in the folder except `manifest.json` is included. |

A `files` entry can also be an object such as
`{"path": "main.lua", "src": "../../lua/screens/games/example.lua"}` to
take the content from another place in the repository.

Limits: at most 256 entries per archive, 1 MiB per file, paths of at most
four segments made of letters, digits, `_`, `.` and `-`, no segment
starting with a dot. The App Store refuses archives over 4 MiB.

Do not reuse the name of a built-in app as the id. The Menu hides a
package whose id equals the module name of a built-in entry (for example
`calculator` or `snake`).

## 3. Build the archive

Build with the folder as argument:

```sh
python3 tools/pkg/build_pkg.py build packages/counter -o counter.ezpkg
```

```text
wrote counter.ezpkg (583 bytes)
{
  "id": "counter",
  "name": "Counter",
  "summary": "Counts button presses",
  "version": "1.0.0",
  "api": 1,
  "min_firmware": null,
  "category": "tools",
  "size": 583,
  "sha256": "5106146d26dfa53438f0d0a295ce0da09d97fe44720cca939ebbcbf7b00b1a9e",
  "manifest_sha256": "338a44e49ce1227b4c6f99a80a351f941b615bb46c7d70a25b625f0723ed9420",
  "signed": false
}
```

The tool checks the manifest, adds the size and SHA-256 of every file to
it and compresses the files. Without `-o` it writes
`build/packages/<id>-<version>.ezpkg`. A manifest error stops the build
with a message such as `id must be 1-12 chars of a-z 0-9 _`.

To look inside an archive:

```sh
python3 tools/pkg/build_pkg.py inspect counter.ezpkg
```

The output is the stored manifest fields followed by one line per entry:

```text
  manifest.json                            raw       298
  main.lua                                 zlib      410  ok
```

## 4. Install it from SD

Your own build is not signed by the ezOS store, so the device treats it as
a sideload.

1. Copy `counter.ezpkg` to the folder `pkg/inbox` on the SD card. In the
   native simulator that is `sim-data/sd/pkg/inbox/`.
2. On the device, open **Menu > Settings > Apps** and turn on **Allow
   sideloading**. Without it the install stops with "Sideloading is off".
3. Select **Install from SD**, then `counter.ezpkg`.
4. The sheet **Install unsigned?** shows the name, version, size and
   declared permissions. Select **Install**.
5. The device reports "Counter 1.0.0 is installed. Find it in the Menu
   under tools." Open **Menu > Tools** and select **Counter**. Its
   subtitle starts with `[sideload]`.

The installer extracts to a staging folder, checks every file against its
SHA-256, and only then replaces an installed version. A failed install
leaves the previous version in place. Small packages go to internal
storage (`/fs/pkg/<id>/`); a package with more than 512 KB of files goes
to the SD card when one is inserted.

Installing a package that is already installed replaces it, and the sheet
says which version it replaces. For a lower version it adds "This is OLDER
than the installed version."

## 5. Publish it in the App Store

The App Store lists the packages in the `packages/` folder of the ezOS
repository. To publish yours, open a pull request that adds
`packages/<id>/`. You do not sign anything yourself.

After the pull request is merged:

1. The release workflow for the branch (`test-artifacts.yml` for `test`,
   `main-artifacts.yml` for `main`) builds every folder under `packages/`
   with `build_pkg.py`.
2. Its publish job signs each manifest with the store key
   (`tools/pkg/store.py publish`), writes `index.json` with the name,
   version, size and hash of every package, signs the index, and checks
   the result with `tools/pkg/verify_store.py`. The signed archives are
   also attached to the GitHub release for SD installs.
3. The docs workflow downloads those files, verifies them against the
   public key in `src/store_pubkey.cpp` and publishes them under
   `https://ezme.sh/packages/<channel>/`.

A device reads the index of its firmware update channel (main or test),
verifies the index signature and each archive, and shows the packages
under **Menu > Apps > Get more apps**. An update is a pull request that
raises `version`.

To withdraw a version, add it to `packages/revoked.json` with `id` and
`version` (or `manifest_sha256`) and an optional `reason`. Devices refuse
to install a revoked version once they have fetched the new index.

To try the store tooling locally, generate a throwaway key with
`python3 tools/ota/gen_signing_key.py` and pass its two halves:

```sh
export STORE_SIGNING_PRIVKEY="<base64 private key>"
python3 tools/pkg/store.py publish --channel test \
    --base-url https://example.org/packages/test --out store counter.ezpkg
python3 tools/pkg/verify_store.py store --channel test \
    --base-url https://example.org/packages/test --pubkey <hex public key>
```

```text
signed counter 1.0.0 -> counter-2362365f936e.ezpkg
wrote store/index.json (1 packages)
ok: test index 2026-12-29T21:29:22Z, 1 packages
```

A release firmware accepts only the real store key, so a package signed
this way still installs as a sideload. `store.py` and `--pubkey` need
PyNaCl (`pip install pynacl`).

## API level

`packages.PKG_API` in `lua/services/packages.lua` is the package API level
of the firmware. It is raised when a module that packages may use (`ez.*`,
`ezui.*`, `engine.*`) is removed or changes incompatibly. Adding functions
does not raise it.

- A package with a higher `api` than the firmware is refused at install:
  "needs package API 2, firmware has 1".
- A package more than one level behind the firmware stays installed and
  is listed as "needs update". It does not start.

## Check your work

`lua tools/tests/packages.lua`, run from the repository root, builds test
archives and runs the archive reader and installer against them on the
host. Run it when you change `build_pkg.py`, `lua/util/ezpkg.lua` or
`lua/services/packages.lua`. It needs the `lua` command (Lua 5.4).

The archive layout is documented at the top of `tools/pkg/build_pkg.py`.
