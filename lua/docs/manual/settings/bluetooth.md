# Bluetooth (MeshCore app)

Settings > Bluetooth lets the official MeshCore phone app (Android and
iOS) use your T-Deck the same way it uses a stock MeshCore companion
radio. The app and the T-Deck share one set of contacts, channels and
conversations: a message you send from the app appears in the same chat
on the device, and messages received on the device reach the app.

Bluetooth is off by default. While it is on it uses extra battery and
the device does not enter light sleep, so turn it off when you do not
use the app.

## Turn it on

1. Open Settings > Bluetooth and switch on "Bluetooth (MeshCore app)".
2. The first time, the device asks for a restart: Bluetooth memory is
   only reserved at boot, so a device with Bluetooth off loses no
   memory. Choose "Restart now". After the restart Bluetooth is on.
3. The status bar shows `BT` while Bluetooth is on and `BT+` while a
   paired phone is connected.

## Pair a phone

New phones can only pair while pairing is open on the T-Deck.

1. On Settings > Bluetooth choose "Pair a new phone". Pairing stays
   open for 2 minutes (switching Bluetooth on from this page opens it
   too).
2. In the MeshCore app, add a Bluetooth device and pick
   `MeshCore-<your node name>`.
3. The phone asks for a PIN. The T-Deck shows a 6-digit pairing code in
   a notification and on the Settings > Bluetooth page. Enter that code
   on the phone.
4. Every attempt gets a new code. After three failed attempts pairing
   closes; choose "Pair a new phone" again to retry. A phone that has
   paired once reconnects without a code, also while pairing is closed.

Nobody can connect without the code shown on your screen, and the link
is encrypted. If a phone that forgot its pairing wants to pair again,
open pairing on the T-Deck first.

## What the app can do

- See your contacts, and add, rename or remove them.
- Read and send direct messages and channel messages.
- Join channels by name and key, and leave them (up to 8 channels).
- Set the device clock, send an advert and change your node name.

Messages that arrive while the app is not connected are kept for it (up
to 32) as long as Bluetooth stays on. They are always in the chats on
the device too.

Not supported yet: room server logins, repeater admin, telemetry,
signed messages and Bluetooth keyboards.

## Paired phones

The Paired phones list (shown while Bluetooth is on) has every phone
that paired. Select one and confirm to forget it; it must pair again
with a new code. Up to 4 phones can be paired.

## During a firmware update

Bluetooth and Wi-Fi together leave too little memory for a firmware
update, so Bluetooth is paused while the Firmware update screen is open.
The phone app shows the device as disconnected. When you leave the
screen (also after a failed or cancelled update), Bluetooth starts again
by itself; after a successful update the device
restarts with Bluetooth on as before. If Bluetooth can not start again
after a failed update, a message asks you to restart the device.
