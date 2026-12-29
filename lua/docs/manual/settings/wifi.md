# Wi-Fi

Menu > Settings > Wi-Fi connects the device to a wireless network.
Wi-Fi is optional. The mesh works without it. It is used for
firmware updates, internet time, weather, the home node on your
network and remote control.

## Connect to a network

1. Select Scan for networks. Networks appear strongest first, each
   with its signal in dBm and a word: GOOD, OK or WEAK. A lock marks
   a secured network.
2. Select a network. A secured network asks for the password.
3. Wait for "Connected. IP:" and the address. The network and its
   password are saved, and the device reconnects to it at boot.

If you see "Failed to connect to" and the network name, check the
password and the distance to the access point. The device saves one
network. Connecting to another replaces it.

The card at the top shows the connected network, the IP address of
the device and the signal.

## Forget the network

Select Forget network... A sheet opens at the bottom of the screen.
Left/Right pick Cancel or Forget, Enter confirms, Back (the
back-arrow key) cancels. Forget disconnects and deletes the saved
password.

To switch Wi-Fi off and keep the password, use the Wi-Fi switch in
quick settings (Q on the Desktop).

## Turn Wi-Fi off when idle

The dropdown below the card switches the Wi-Fi radio off after 2,
5, 15, 30 or 60 minutes with nothing using the network. The default
is Never turn off when idle. The saved network is kept.

Wi-Fi comes back by itself when something needs it: this screen,
the Firmware update, Home node and Remote control screens, a
background update check that is due, or an incoming file. It stays
on while remote control or a file transfer is active.

This saves a lot of battery, because the processor cannot sleep
while Wi-Fi is on. The power profiles set the same value: Balanced
15 min, Battery saver 5 min, Performance never. See
[Power](power.md).

## Wi-Fi power saving

Off by default. When on, the Wi-Fi radio dozes between the access
point's beacons while nothing uses the network. The connection is
kept, and data that arrives while it dozes comes in a fraction of a
second later. Once a minute the device checks that the router still
answers and reconnects if it does not.

This setting is off by default because a test device restarted once
in an hour of use with it on. Turn it off again if Wi-Fi becomes
unreliable or the device restarts by itself.
