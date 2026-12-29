# Glossary

Terms used in this manual, in alphabetical order.
[How the mesh works](mesh-basics.md) explains how they fit together.

- ack: the confirmation a device sends back when a direct message
  arrived. "no ack" under a message means none came.
- advert: a signed packet in which a node announces its name, public
  key, role and optional position. Other nodes know you from it.
- channel: a group chat. Everyone with the channel's key can read and
  write in it. See [Channels](channels.md).
- contact: a node you saved, so you can send it direct messages.
- direct message (DM): a message to one contact, encrypted so that
  only the two of you can read it. Shown on the Private tab.
- flood: a packet that every repeater in range passes on, so it
  spreads in all directions. Costs the most airtime.
- home hub: a program for a computer at home that stores what your
  home nodes hear and shows it in a web page.
- home node: a small ezOS radio that stays at home. It repeats, and it
  keeps direct messages for you while you are away.
- hop: one repeater passing a packet on. "2 hops" means two repeaters
  were between you and the sender. "direct" means none.
- Key lock: blocks the keyboard and touchscreen so the device can go
  in a pocket. Shift+Alt+L locks, Shift+Alt+U unlocks.
- LoRa: the long-range, low-speed radio the mesh uses.
- mailbox: the store in a home node that holds direct messages for
  you until your T-Deck collects them.
- MeshCore: the mesh protocol ezOS speaks. ezOS works with other
  MeshCore devices and apps.
- Moving mode: makes ezOS distrust old routes while you travel. MV in
  the status bar.
- node: any device on the mesh, such as a T-Deck, a repeater or a
  room server.
- node ID: the start of a node's public key. Rows show its first
  three characters next to the name.
- public key: the part of a node's key pair that everyone may know.
  It identifies the node, and a name does not.
- Reach: the setting that chooses the region for a channel or
  contact.
- region: a tag on a flood, such as "nl". A repeater passes on only
  the regions its owner set.
- repeater: a node that passes packets on to extend range. It cannot
  read your direct messages.
- room server: a fixed node that hosts a group chat. You join it like
  a channel.
- route: the list of repeaters a direct message follows to a contact
  once the first message has been confirmed.
- RSSI: received signal strength in dBm. Closer to zero is stronger,
  so -70 is better than -110.
- SNR: signal-to-noise ratio in dB. Higher is better. LoRa still
  works a little below zero.
