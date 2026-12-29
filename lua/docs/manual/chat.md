# Mentions and reactions

A mention calls one person's attention in a conversation. A reaction
answers a direct message with one emoji instead of a new message.

## Mention someone

Type `@[`, the person's name and `]`, for example `@[Alice]`. This is
the MeshCore format, so other MeshCore apps highlight it too.

In a channel there is a shortcut: select a message from that person
and choose Reply. The message box then starts with their mention.

The conversation shows a mention as `@Alice` in the accent colour. A
mention of your own node name gets an accent background. An `@[`
without a closing `]` stays plain text.

## Follow a mention

Select a message that contains a mention (press Enter on it, or tap
it). For each name its menu offers:

- Go to last message from Alice: moves to that person's most recent
  message before this one, in the same conversation. When there is
  none, the row reads "No earlier message from Alice".
- Open DM with Alice: opens a direct message (DM) conversation. Shown
  when the name belongs to exactly one of your contacts.

## When a mention notifies you

A channel set to Mentions only notifies you when a message contains
your node name or one of your trigger words. A mention can also pass
Do Not Disturb and plays its own sound. Set the channel's mode in
[Channels](channels.md) and the rest in
[Notification settings](settings/notifications.md).

## React to a direct message

1. In a DM conversation, select the message.
2. Choose React...
3. Left and Right choose one of the eight emoji. Enter sends it. Back
   (the back-arrow key) closes the row without sending.

The reaction appears on the message on both devices. It is sent
once, without retries, so it can get lost. Reactions are kept in
memory and are gone after a restart.

Channel messages cannot be reacted to. Older ezOS versions show the
same reactions as text such as +1 or <3. Reactions are an ezOS
feature, and other MeshCore apps do not show them.
