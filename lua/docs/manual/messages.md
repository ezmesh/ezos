# Messages

Messages holds your conversations. Open it from the Desktop dock or
the menu. It has two tabs; LEFT and RIGHT switch between them.

## Private

Direct messages (DMs) with one person, newest conversation first. Each
row shows the name, the last message and when it arrived.

- Enter opens the conversation.
- N starts a new message: pick a contact.
- Alt+M opens the actions: New message, Join channel, and Known
  contacts only / Show all senders.

With "Known contacts only" on, conversations started by people who are
not in your contacts are hidden. A line at the top says how many.

## Channels

Group chats. Everyone who knows a channel's name and password can read
and write in it. `#Public` is joined automatically.

- Enter opens the channel.
- N (or the Add channel row) joins a channel with a shared password.

Messages you send to a channel are visible to everyone in it. The
public channel is shared with every MeshCore user in range.

## In a conversation

Type and press Enter to send.

Under each direct message you sent, a word shows its state:

- sending: on its way, or being retried.
- sent: transmitted, no confirmation yet.
- delivered: the other device confirmed it.
- read: the other person opened it. Shown only when they have read
  receipts on.
- no ack (amber): no confirmation arrived within about a minute. The
  message may still have arrived, and a late confirmation changes
  the word to delivered.
- not delivered (red): the message could not be sent.

Channel messages have no delivery state, because nobody confirms
them. See [Settings -- Privacy](settings/privacy.md) for read
receipts and late confirmations.

When the other device confirms a message, it also sends back the
route it came in on, and later messages follow that route instead of
flooding the mesh. While you travel (MV in the status bar, see
Settings > Radio > Moving mode) a route learned elsewhere is skipped
and the message floods, so it does not wait for the retries.

Select a message (move to it and press Enter, or tap it) to open its
menu: React (DMs), Reply (channels), and actions for anything shared
in it (a contact, a channel invite, a location or an event). Nothing happens on a plain
tap without the menu, so a stray touch cannot join a channel or add a
contact.

React opens a row of eight emoji; LEFT and RIGHT choose, Enter sends.

To put an emoji in a message, press Alt+M while typing and choose
Insert emoji... The picker shows every emoji the screen can draw, in
tabs; the first tab, React, holds the reaction emoji. Move with the
trackball; Up from the top row reaches the tabs, where Left and Right
switch tab. Enter adds the emoji to your message, Backspace closes the
picker.

Alt+M -> Reach chooses which repeaters carry the conversation: the
default region from Settings > Radio, Everywhere (unscoped) or one
named region. For a channel the compose box shows it after a bar, for
example "Message #hiking | nl". See Reach in Mesh basics.

See also: Chat: mentions, Contacts, Sharing, Mesh basics.
