# Messages

Messages holds your conversations. Open it from the Desktop dock or
from Menu > Chat > Messages. It has two tabs, Private and Channels.
Left and Right switch between them.

## The conversation list

Private lists your direct messages (DMs): conversations with one
person. Channels lists the group chats you joined. `#Public` is joined
from the start. The number on each tab counts unread messages.

Each row shows the start of the sender's node ID (Private), the name,
the last message, the time since it arrived (22m, 3h, 1d) and an
unread count.

| Key   | Action                                 |
|-------|----------------------------------------|
| Enter | Open the conversation                  |
| N     | Private: new message. Channels: join   |
| Alt+M | Actions                                |
| Back  | Leave Messages                         |

N on the Private tab opens Contacts: select a contact, then Send
message. To join or leave a channel, see [Channels](channels.md).

Alt+M > Known contacts only hides conversations started by people who
are not in your contacts. A line at the top says how many are hidden.
Alt+M > Show all senders brings them back.

"Awaiting advert" at the end of the Private tab counts messages for
you that the device cannot read yet, because it has not heard the
sender's advert. They appear as normal messages once it has.

## Send a message

1. Open a conversation. The message box names where the text goes, for
   example "Message Alice" or "Message #hiking | nl".
2. Type the message and press Enter.

A message to a channel is visible to everyone in it. `#Public` is
shared with every MeshCore user in range.

To put an emoji in a message, press Alt+M and choose Insert emoji...
Move with the trackball. Up from the top row reaches the tabs, where
Left and Right switch tab. Enter adds the emoji, Back (the back-arrow
key) closes the picker.

## Delivery state of a direct message

Under each DM you sent, a word shows its state:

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
them. Read receipts and late confirmations are set in
[Privacy](settings/privacy.md).

## Read a conversation

Received messages are on the left, your own on the right. Press Up
from the message box to move to the messages.

A time such as "14:05" ("Wed 14:05" or "24 Dec 14:05" for older
messages) appears above the first message, after a gap of more than 10
minutes and on a new day. Received times come from the sender's clock.
When your own clock is not set, no times are shown.

In a channel, a message heard through several repeaters shows once,
with "(x2)" or more after the sender's name. Some apps send the same
channel message several times. Copies with the same sender and text
within 30 minutes also show once, marked "sent 3x", and notify once.

Emoji are drawn as small pictures. Skin tones and combined emoji show
as the plain emoji, and an emoji the device does not know as a dotted
square. Other characters the fonts cannot draw show as "?".

## Message actions

Select a message (move to it and press Enter, or tap it) to open its
menu. A tap never acts on its own, so a stray touch cannot join a
channel or add a contact. The menu holds:

- Details: time, signal, SNR and hops. "--" means not measured, for
  example for a message collected from a home node.
- React... (DMs), see [Mentions and reactions](chat.md).
- Actions for a shared contact, invite, time, place or event, see
  [Sharing](sharing.md).
- Your own message: Repeat Send sends the text again. Retry Send
  appears on a DM that shows no ack or not delivered.
- Delete Message (DMs) removes it from this device only.
- Someone else's channel message: Reply, Message name, Add name to
  contacts, Show copies and the block actions of the
  [Spam filter](relay-filter.md).

A channel message carries only the sender's name. Message and Add
appear when exactly one node you have heard uses that name. If several
do, the menu says so, and you pick the right one in Contacts.

## Reach

Alt+M > Reach in a conversation chooses which repeaters carry it. For
a DM, Reach only matters while no route to the contact is known. See
[Channels](channels.md) for the choices.
