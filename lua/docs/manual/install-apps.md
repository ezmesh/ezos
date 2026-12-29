# Install apps

Extra apps are installed from the App Store over Wi-Fi, or from a
package file (`.ezpkg`) on the SD card. An installed app appears in
the Menu next to the built-in ones, on the tab it belongs to.

Menu > Settings > Apps lists what is installed.

## Install from the App Store

1. Connect to Wi-Fi (Menu > Settings > Wi-Fi).
2. Open Menu > Apps > Get more apps.
3. Select an app under Available and choose Install.

The screen stays on during the download. Wait for "Installed" before
you leave. If Wi-Fi drops, the install stops and nothing changes.
Bluetooth pauses while the store is open.

The list has three groups:

- Update available: select the app to update it.
- Installed: select the app to open it. `withdrawn` means this version
  was pulled from the store. Update or uninstall it.
- Available: apps you do not have. Apps that need newer firmware are
  not listed.

Alt+M on an app has Install or Update, Open, Uninstall, Details and
Refresh.

The store follows your firmware channel, main or test (Menu >
Settings > Firmware). Every store app is signed by the ezOS store, and
the T-Deck checks the signature before it installs.

## Install from the SD card

1. On a computer, copy the `.ezpkg` file to the folder `pkg/inbox` on
   the card. Packages for ezOS apps are attached to each release at
   [github.com/ezmesh/ezos](https://github.com/ezmesh/ezos/releases).
2. Put the card in the T-Deck. Open Menu > Settings > Apps > Install
   from SD and select the file.
3. Read the confirmation. It shows the name, version, size, what the
   app says it uses, and whether it is signed.
4. Choose Install.

You can also select an `.ezpkg` file anywhere in [Files](files.md).

If the package is damaged or the install fails, the version you had
stays as it was.

## Packages that are not signed

A package not signed by the ezOS store installs only when "Allow
sideloading" is on in Menu > Settings > Apps. It is off by default.

An unsigned app can run any code on the T-Deck: read your messages,
send on the mesh, change settings. Install only packages from people
you trust. The list of what an app "uses" is the author's own
statement. ezOS does not enforce it.

A package whose signature does not match its contents is always
refused.

## Update, open and uninstall

In Menu > Settings > Apps each app shows its version, and sometimes a
tag:

- `sideload`: not signed by the ezOS store.
- `SD`: installed on the SD card.
- `unavailable (SD missing)`: put the card back to use it.
- `needs update`: made for older firmware. Install a newer version.
- `needs newer firmware`: update the firmware first.

Select an app for its details, Open and Uninstall. Uninstalling
removes the app's files. Its saved scores and settings stay, so they
are back when you install it again.

Updates are not installed automatically. Open the App Store to see
them.

Apps are stored on the internal flash. An app larger than 512 KB goes
to the SD card when one is inserted, and then works only with that
card in. Firmware updates keep installed apps.
