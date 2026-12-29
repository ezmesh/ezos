# Channels

A channel is a group chat on the mesh. Everyone who has the channel's
key can read and write in it. The key comes from a password, or is
shared as 32 hex digits. `#Public` is joined from the start and cannot
be left.

Channels are on the Channels tab of Menu > Chat > Messages.

## Join with a name and password

1. On the Channels tab press N, or select Add channel.
2. Under "Channel name", type the name. ezOS adds the `#` in front.
3. Under "Password or key (optional)", type the password. Everyone in
   the channel must use the same name and password.
4. Select Join channel.
5. "Save history?" asks whether to keep this channel's messages after
   a restart. Select Save or No. You can change it later.

With the password left empty, the name is the password. `#hiking`
joined that way is the same channel as the hashtag channel `#hiking`
in the MeshCore app, and anyone who guesses the name can read it.

## Join with a key from the MeshCore app

The MeshCore app and meshcore-cli share a private channel as its key,
32 hex digits such as `3f9a1c0e7b25d4e86a0c19f2b7e3d541`.

1. Open the join form as above and type a channel name.
2. Under "Password or key (optional)", type the 32 digits. Spaces
   between groups are allowed.
3. Select Join channel.

Exactly 32 hex digits are used as the key. Anything else in that field
is a password.

The form also accepts a MeshCore channel link, which is what the
app's channel QR code holds:

```text
meshcore://channel/add?name=Hiking&secret=3f9a...
```

A link in either field joins with its name, key and region, and the
name field can stay empty. The T-Deck has no camera, so it cannot scan
the QR code. In practice, typing the 32 digits is shorter.

## Join from an invite or a room server

- A contact can send you an invite in a direct message. Select the
  message and choose Join channel. See [Sharing](sharing.md).
- For a room server, open it in Menu > Chat > Network and select Join
  channel... The form opens with the room's name. Ask the operator
  for the password.

## Share a channel

1. Open the channel and press Alt+M.
2. Select Channel settings.
3. "Channel key" shows the 32 hex digits. Someone with the MeshCore
   app or another ezOS device enters them as the channel key.
4. Or select Show share QR and let a phone with the MeshCore app scan
   the code. Back (the back-arrow key) closes it.

Anyone who gets the key or sees the QR code can read the channel. To
give the channel to one contact without showing the key, send an
invite from the direct-message conversation instead.

## Set Reach

Reach decides which repeaters pass on the channel's messages.
[How the mesh works](mesh-basics.md) explains regions.

1. Open the channel and press Alt+M.
2. Select Reach.
3. Choose one:

- Default: the region from Settings > Radio, shown in brackets.
- Everywhere (unscoped): no region tag. Every repeater that allows
  untagged traffic passes the message on, which uses more airtime.
- Region...: type one region name, such as nl-zh. Agree on it with
  the people in the channel first, or they will not all hear you.

The message box shows the result after a bar: "Message #hiking | nl".
Near a border, keep a narrow home region as the default and set
channels that cross the border to Everywhere.

## Notifications and history

Alt+M > Channel settings also has:

- Notifications: All messages, Mentions only or None. `#Public`
  starts on Mentions only, other channels on All messages.
- History: how many messages to keep, from none to the last 1000.
  `#Public` starts at 50, other channels at 200.
- Save history: keep the messages after a restart, encrypted on the
  device. Off means they are gone after a restart.
- Clear history: deletes this channel's messages from the device.
- Hide channel: removes the channel from the list in Messages. To
  show it again, open the Channels tab, press Alt+M > Show hidden
  channels, select the channel and choose Show.

## Leave a channel

1. Open the channel and press Alt+M.
2. Select Channel settings.
3. Select Leave channel at the end of the list.

The channel and its saved messages are deleted at once, without a
question. To come back you need the name and password, or the key,
again.
