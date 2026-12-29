# Spam filter

Menu > Settings > Radio > Spam filter has two parts. Channel rules hide
unwanted channel messages from you. The relay filter decides what this
T-Deck passes on while it works as a repeater, see
[Repeater](repeater.md).

Direct messages (DMs) to you are never filtered, and the filter never
stops your own messages.

## Hide channel messages

A channel message carries a name typed by its sender, not a key. So
the rules match on the name or on the text. They apply to every channel
you joined, Public included.

To add a rule from a message:

1. In the channel, move to the message and press Enter.
2. Select **Block sender** or **Block messages containing...**. For a
   text rule, edit the phrase before you save it.

To add one by hand, open the Spam filter screen and select **Add
sender rule...** or **Add text rule...**. To remove a rule, select it
there.

A matching message is dropped before it is stored. You get no
notification, and the T-Deck does not repeat it. The screen counts the
blocked messages since the last restart and lists the latest ones. Turn
on **Show blocked messages** to keep them in the chat, marked
`[blocked]`, without a notification.

## How rules match

- Sender rule: the whole name, up to 24 characters. Upper and lower
  case and spaces around the name do not count.
- Sender rule that ends in `#`: the name followed by digits. `Robin#`
  matches Robin629 and Robin12, but not Robin or Robinson1.
- Text rule: a phrase of 2 to 32 characters anywhere in the message.
  Case, accents and emoji in the message do not count.
- `*` in a text rule stands for any run of characters. Use at most two.
- A text rule in double quotes matches whole words only: `"spam"`
  matches "this is spam" but not "spammer".

You can have 32 rules of each kind.

## What a repeater can see

The relay filter can only use what a repeater can read:

- Adverts: the full key of the sender.
- DMs, requests and replies: one byte of the sender's key and one byte
  of the receiver's key. Many nodes share each byte.
- Channel messages: the channel only. The sender is inside the
  encrypted part. The path shows the first repeater, not the sender.

## Choose a relay filter mode

Under Mode, select **Filter** to pick one:

- **Off** (default): no lists. The rate limits still apply.
- **Block list**: drops adverts from a blocked key, DMs and requests
  whose sender byte matches a blocked node, and floods that a blocked
  repeater relayed first. A sender byte that one of your contacts
  shares is never dropped.
- **Allow list**: repeats only what belongs to an allowed node or a
  contact: their adverts, and DMs or requests from or to them. Small
  packets without a sender, such as acknowledgements, are always
  repeated.

In Allow list mode, **Channels** sets what happens to channel
messages: **Relay all** (default), **Relay none**, or **First relay
allowed**. The last one repeats a message when the first repeater on
its path is allowed. A message heard straight from its sender has no
repeater yet and is dropped.

**Add all contacts** copies your contacts to the allow list. With an
empty list only contacts are repeated, and the screen warns you.

## Block or allow a node

1. Open Contacts, move to a contact and press Enter, then select
   **Relay filter...**. For a node that is not a contact, move to it
   and press Alt+M.
2. Select **Block relays** for 1 h, 24 h, 7 days or permanently, or
   **Allow relays**.

Timed entries need the clock to be set. The list holds 32 entries. To
remove one, select it under Lists on the Spam filter screen.

## Rate limits

- **Adverts per node** (default 4, then 1 per 10 min): a node that
  adverts more often is not repeated until it slows down.
- **Per sender** (default no limit): repeated packets per minute per
  sender byte, or per first repeater for channel messages.
- **Drop malformed packets** (default on): packets too short to be
  valid.

Counters at the bottom show how many packets were checked and why any
were dropped. **Reset counters** sets them to zero.
