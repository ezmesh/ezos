# Settings -- Apps

Apps can be installed as packages instead of being built into the
firmware. A package is a single `.ezpkg` file. Installed apps show up
in the Menu next to the built-in ones, on the tab their package asks
for (Games, Tools, ...; anything else goes to Apps).

Open it from Menu -> Settings -> Apps.

## Installed apps

The list shows every installed package with its version. Extra tags:

- `sideload` -- the package is not signed by the ezOS store.
- `SD` -- the package is installed on the SD card.
- `unavailable (SD missing)` -- put the card back to use it.
- `needs update` -- built for an older firmware; install a newer
  version of the package.

Press Enter on an app for its details, **Open** and **Uninstall**.
Uninstalling removes the app's files. Saved high scores and settings
stay, so reinstalling brings them back.

## Get more apps

Opens the App Store: signed apps over WiFi, for your firmware release
channel. See the Everyday apps guide for its keys and list.

## Install from SD

1. On a computer, copy the `.ezpkg` file to `/pkg/inbox/` on the SD
   card.
2. Put the card in the T-Deck and open Apps -> Install from SD.
3. Pick the file. The confirmation screen shows the name, version,
   size, what the app says it uses, and whether it is signed.
4. Choose **Install**.

You can also open an `.ezpkg` file from the Files app.

Packages built from this repository (for example `wasteland.ezpkg` and
`shooter.ezpkg`) are attached to every ezOS release on GitHub. They are
signed by the ezOS store, so they install with sideloading off.

Before checking anything, the installer verifies every file against
the checksums in the package. If something fails, the previously
installed version stays as it was.

## Allow sideloading

Store apps are signed and do not need this setting. Packages that are
not signed by the ezOS store install only when
**Allow sideloading** is on. It is off by default, so a file that
happens to be on an SD card cannot install itself.

An unsigned package can run any code on this device: read your
messages, send on the mesh, change settings. Only install packages
from people you trust.

A package whose signature is present but does not match is always
refused, because it has been modified.

## Where apps are stored

Apps go to internal flash (`/fs/pkg/<id>/`). Large packages (over
512 KB) go to the SD card (`/sd/pkg/<id>/`) when one is inserted.
Firmware updates do not remove installed apps.

## For developers

Package format, manifest fields and the build tool are described in
`tools/pkg/build_pkg.py` and in the project's CLAUDE.md. Build a
package with:

    python tools/pkg/build_pkg.py build packages/<id>
