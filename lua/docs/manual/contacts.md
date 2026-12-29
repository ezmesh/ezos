# Contacts

A contact is a node you saved so you can send it direct messages
(DMs). Open Menu > Chat > Contacts, or Contacts on the Desktop dock.
The screen has two tabs, Added and Heard. Left and Right switch
between them.

## Add a contact

The other device has to be heard first. If it does not show up, ask
its owner to send an advert.

1. Go to the Heard tab. It lists every node your device has heard,
   with its role (Chat, Repeater or Room), how long ago and how many
   hops away. The right side shows the signal in dBm, or "--" when it
   was not measured.
2. Select the node (press Enter on it, or tap it). It is added, and
   its row now starts with "Contact".

Other ways to add a contact:

- Two ezOS devices next to each other:
  [Swap contacts (Wi-Fi)](nearby.md).
- A contact that someone shared in a message: select the message and
  choose "Add name to contacts". See [Sharing](sharing.md).
- From a phone: the MeshCore app can add contacts over
  [Bluetooth](settings/bluetooth.md).

To let someone with the MeshCore app add you, see
[Share your contact QR](contact-qr.md).

## Use a contact

On the Added tab, select a contact to open its menu:

- Send message: opens the conversation.
- Navigate to: points you to the position from the contact's last
  advert. Shown only when the advert had a position.
- Key: the start of the contact's public key, to compare with what
  the other person sees on their device.
- Relay filter...: block or allow this node when your device
  repeats. See [Spam filter](relay-filter.md).
- Remove contact: deletes the contact at once, without a question.

## The actions menu

Alt+M on this screen lists:

- Add from heard nodes: switches to the Heard tab.
- Swap contacts nearby.
- Show my QR.
- The relay filter actions for the selected row.

## Limits

The list holds up to 64 contacts. A name comes from the node's advert,
and anyone can pick any name. The public key identifies a node. When
it matters, compare the key with the owner in person.
