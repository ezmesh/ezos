# What is ezOS

ezOS is an operating system for the LilyGo T-Deck Plus, a handheld
with a keyboard, a trackball, a touchscreen, a LoRa radio and GPS.
It replaces the firmware the device ships with.

## What it does

- Messages without a phone network. The T-Deck talks to other
  devices over LoRa radio, and messages hop from device to device.
  ezOS uses the MeshCore protocol, so it works with MeshCore
  companions, repeaters and room servers.
- Direct messages to one person are encrypted. Channels are group
  chats that everyone with the channel's password can read.
- Offline maps from files on the SD card, with your GPS position and
  the positions other nodes share.
- Apps: a file manager, a text editor, a calculator, a clock, a
  reader, games. Apps are written in Lua, and you can install more
  or write your own.

## What you need

- A LilyGo T-Deck Plus. ezOS is tested on no other device.
- A microSD card for maps, recorded routes and larger apps.
  Messaging works without one.
- Wi-Fi for firmware updates, the App Store and setting the clock
  from the internet. Messaging does not use it. Without Wi-Fi the
  clock is set from GPS.
- Other MeshCore nodes within radio range. Alone you can use the
  maps and apps, but you have nobody to message.

## What to expect

ezOS is in early development. Settings and file formats can change
between releases, and some features are unfinished. The pages of this
manual say where that is the case.

To look around before you install, run ezOS in a browser at
[ezme.sh/sim](https://ezme.sh/sim/). The mesh there is made up.

Next: [First boot](first-boot.md).
