# Mesh basics

ezOS speaks MeshCore over LoRa. This is a long-range, low-bandwidth
radio protocol designed for off-grid messaging without infrastructure.

## Channels vs DMs

Two kinds of message exist:

- Channel messages are broadcast to anyone tuned to a channel. The
  default `#Public` channel is unencrypted and shared with everyone in
  range. Custom channels use a shared password (AES-128) so only
  members can read them.
- Direct Messages (DMs) are encrypted point-to-point with the
  recipient's public key. Add a contact first; you cannot DM a node
  you have not met.

## Joining a channel by key

The MeshCore app and meshcore-cli share a private channel as its key:
32 hex digits, such as `3f9a1c0e7b25d4e86a0c19f2b7e3d541`. To join
one, add a channel and type the 32 digits in the "Password or key"
field. Spaces between groups are allowed. Anything else in that field
is a password.

The MeshCore app's channel QR code holds a link such as
`meshcore://channel/add?name=Hiking&secret=3f9a...`. Pasting that
link into either field joins with its name, key and region scope;
the name field can stay empty.

To share an ezOS channel with someone using the MeshCore app, open the
channel, press Alt+M and open the channel settings. "Channel key"
shows the 32 hex digits for that channel; they enter them as the
channel secret. "Show share QR" shows the same QR code the MeshCore
app uses for channels, so a phone can scan it.

A channel added with no password uses its own name, so `#hiking` on
ezOS and the hashtag channel `#hiking` in the MeshCore app use the
same key.

## Reach (region scope)

MeshCore repeaters can limit flooding to regions, such as "nl" for the
Netherlands or "nl-zh" for Zuid-Holland. Your messages carry a region
tag, and a repeater only passes on regions it is set up for.

By default every channel uses the region from Settings > Radio. To
change it for one channel, open the channel, press Alt+M and choose
"Reach" (also in the channel settings). The choices are:

- Default: the region from Settings > Radio (shown in brackets)
- Everywhere (unscoped): no region tag. Every repeater that allows
  untagged traffic passes it on, which uses more airtime.
- Region...: type one region name, such as nl-zh. Agree it with your
  local community first.

The compose box shows where a channel reaches, for example
"Message #hiking | nl".

Direct messages have the same Reach choice in the conversation's
Alt+M menu. It only matters while no route to the contact is known:
once a route is known, messages go hop by hop and carry no region.
Adverts always use the default region.

Near a border, keep the default a narrow home region and set channels
that cross the border to Everywhere.

## Adding a contact

When another node sends an ADVERT in range, it shows up on the
Heard tab of Contacts, with the first three characters of its node ID
and its signal in dBm ("--" when not measured). Press Enter on the row to add it; it then
appears on the Added tab. The first DM you send to a brand-new contact
triggers an auto-ADVERT so they can answer back.

## Messages

Messages has two tabs: Private (direct messages) and Channels. Switch
with Left / Right. The accent number on the Private tab counts unread
direct messages; the grey number on Channels counts unread channel
messages.

Each conversation row shows the first three characters of the
sender's node ID, their name, the last message, the time since it
arrived (22m, 1h, 3h, 1d) and an unread count. Enter opens the
conversation, N starts a new one (Private: pick a contact; Channels:
join a channel) and M or Alt+M opens the actions menu. "Known contacts only"
hides DMs from nodes you have not added.

In a conversation, received messages sit on the left and your own on
the right. A time line such as "14:05" (or "Wed 14:05", "24 Dec 14:05"
for older messages) appears above the first message and again after a
gap of more than 10 minutes or a new day. Received times come from the
sender's clock. When your clock is not set, no times are shown.

In a private conversation the sender's name is not repeated (the top
bar shows it). Under each of your messages a word shows its state:
sending, sent, delivered, read, no ack, or not delivered (in red). In
a channel the sender's name appears on the first message of each run.

Enter on a message opens its actions (react, retry, delete, and for
shared contacts, channels, times, places and events the matching
action) plus its details: time, and for received messages the signal,
SNR and hops. "--" means no signal was measured, for example for a
message collected from a home node.

The message box names where it sends ("Message #Public", "Message
Alice") and keeps that text visible until you type. The hint bar
under it changes with what is selected: Enter sends and Up moves to
the messages while typing; on a message, Enter opens its actions and
Back leaves.

Emoji in messages are drawn as small pictures. A message that is only
one to three emoji is shown bigger. To type one, press Alt+M in the
conversation and choose "Insert emoji...": move with the trackball,
press Up from the top row to reach the tabs (React, Faces, People,
Nature, Food, Places, Fun, Objects, Symbols, Flags), Left and Right to
switch tabs, and Enter to add the emoji to your message. Skin tones and
combined emoji (such as families) from phones show as the plain base
emoji, country flags as a plain flag, and emoji the device does not know
as a dotted square.

Reactions (Enter on a message, then React) are the eight emoji on the
React tab. Older ezOS versions show the same reactions as text such as
+1 or <3.

In a channel, the actions for someone else's message also offer:

- Reply: puts "@name " in the message box.
- Message name: opens a private conversation with the sender.
- Add name to contacts: shown when the sender has been heard but is
  not a contact yet.

A channel message only carries the sender's name, so Message and Add
appear only when exactly one node you have heard uses that name. If
several do, the menu says so; pick the right one in Contacts.

The same message heard through several repeaters shows once, with
"(x2)", "(x3)" and so on after the sender name. Some apps send a
channel message again with an extra space after the sender name, so
repeaters pass it on a second time. Copies with the same sender and
text within 30 minutes of the first also show once, marked "sent 3x"
(for three transmissions). They count as one unread message and
notify once. Enter on the message and "Show copies" lists each
transmission with its time, signal, SNR and hops (the first and the
latest seven are kept).

## Range and coverage

Direct line-of-sight LoRa range is highly variable -- a few hundred
meters indoors, several kilometers outdoors with good antennas.
Repeaters relay packets and extend coverage.

## Browsing the network

Open Menu > Chat > Network to see every node we've heard,
grouped by role: repeaters, room servers, and unsaved chat clients.
The number after each section label counts its entries. Each row
shows the first three characters of the node ID, the name, time since
the last ADVERT (33s, 33m, 3h, 1d) and the signal in dBm (more
negative is weaker). The three squares on the right are hops: each
accent square is one relay between you and the node; all grey means
heard directly. Press P to send your own ADVERT now so nearby nodes
answer sooner. Tap a row to open an info pane with the node's pubkey,
last advert time, distance, and (where applicable) an action:

- Chat clients -- "Add as contact" saves the node so you can DM them.
- Room servers -- "Join channel..." opens the join form prefilled
  with the room's name. The password is not broadcast in adverts;
  the operator shares it out-of-band.
- Repeaters    -- info only. Repeaters relay packets transparently;
  you don't subscribe to them.

Contacts you've already saved are filtered out of the "Other clients"
group; manage those from Contacts instead.

Received chat names and messages replace unsupported bytes (including control
characters) with `?` before they enter chat history and notifications.
