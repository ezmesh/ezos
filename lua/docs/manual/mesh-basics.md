# How the mesh works

ezOS uses MeshCore, a protocol for text messages over LoRa radio. LoRa
reaches far on little power, but it is slow: a message is a few
hundred bytes, and every transmission occupies the shared frequency
for up to a few seconds. Most of the design below follows from that.

This page explains the ideas. For the steps, see
[Messages](messages.md), [Channels](channels.md) and
[Contacts](contacts.md). Short definitions are in the
[Glossary](glossary.md).

## Nodes, keys and adverts

Every device on the mesh is a node. A node has a key pair, made on
first boot. The public key is its identity: the three characters shown
on a row next to a name are the start of that key, the node ID.

A node announces itself with an advert: a signed packet with its name,
public key, role and, if you chose to broadcast one, a position. Other
nodes learn about you only from your advert. Adverts travel through
every repeater, so ezOS sends them on a timer only if you turn that on
in Settings > Radio. You can always send one by hand.

## Direct messages and channels

A direct message (DM) goes to one contact. It is encrypted with a
secret that only your device and theirs can work out from the two
keys, so you need the other node's public key first. That is what
adding a contact does.

A channel is a group chat. Everyone who has the channel's key can read
and write in it. `#Public` uses a key that every MeshCore device
knows, so treat it as readable by anyone in range.

## Hops, floods and routes

A repeater that hears a packet sends it again, which is one hop. A
flood is a packet that every repeater passes on once, so it spreads in
all directions. Channel messages and adverts always flood.

The first DM to a contact floods too. When their device confirms it,
it also sends back the route the message arrived by. Later messages
follow that route from repeater to repeater and leave the rest of the
mesh quiet. If a route stops working, ezOS retries and then floods
again.

## Moving mode

A route starts at the repeater that was near you when the route was
learned. After you travel a few kilometres that repeater may not hear
you, and a message would only arrive on the last retry. In Moving mode
(MV in the status bar) ezOS uses a stored route only if it was learned
less than 10 minutes ago and within 500 m of where you are. Otherwise
the first try floods. By default Moving mode follows the GPS when the
GPS is already on. Settings > Radio can force it on or off.

## Regions

Repeater owners can limit which floods their repeater passes on by
region, such as "nl" for a country or "nl-zh" for a province. A flood
carries one region tag, or none. A repeater passes on only the regions
it is set up for, and its owner decides whether untagged floods pass.
Regions keep local chatter from filling the airtime of a whole
country. Messages on a known route carry no region.

Your default region is in Settings > Radio. Each channel and contact
can use another one, called Reach in the menus.

## Repeaters and room servers

A repeater is a node, usually fixed and placed high, that passes
packets on. You do not connect to a repeater, and it cannot read your
DMs or private channels. A T-Deck repeats only if you turn that on,
see [Charging repeater](repeater.md).

A room server is a fixed node that hosts a group chat. In ezOS you
join it like a channel, with the room's name and the password from
its operator.

## Range

Range depends on antennas, height and what is in the way. Expect a few
hundred metres between two handhelds indoors and several kilometres
outdoors with a clear line of sight. A repeater on a roof or hill adds
much more than a better handheld antenna does.

## What other people can see

- Your advert: name, public key, role and a position if you broadcast
  one. Anyone in range can receive it.
- `#Public` messages: anyone.
- Private channel messages: everyone who has the channel key. A
  channel message names its sender by name only, and nothing proves
  the name, so any member can write under any name.
- DMs: only the recipient can read the text. Others can still see
  that a packet was sent, how long it is, and one byte of the sender's
  and the recipient's key.

## Requests to a home node

Some features ask your home node a question: settings, the mailbox,
the weather. With "LAN first, mesh fallback", the T-Deck sends the
request over Wi-Fi first when Wi-Fi is on, and waits about a second
and a half for the answer. Without Wi-Fi, or when the home node does
not answer there, the same request goes over the mesh. That works from
anywhere in range but is slower, because the answer has to fit in a
few radio packets. The home node runs a request only once, even when
it arrives both ways.
