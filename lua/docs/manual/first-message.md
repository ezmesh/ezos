# Your first message

In this tutorial you add a contact, send a direct message and read
whether it arrived. It takes about five minutes.

You need a second MeshCore node within radio range whose owner can
answer: another T-Deck, or a phone with the MeshCore app and its
radio. Both devices must use the same region (Settings > Radio).

No second device? Do the same steps in the simulator at
[ezme.sh/sim](https://ezme.sh/sim/). Its made-up mesh has a contact
named Juniper who answers.

## 1. Check that you hear the other node

On the desktop, look at the number next to the accent square in the
top bar. It counts the nodes your device has heard. If it is 0, ask
the other person to send an advert. On ezOS that is Menu > Chat >
Network, then P.

## 2. Add the contact

1. On the desktop, open Contacts.
2. Press Right to go to the Heard tab. It lists every node your
   device has heard, with its signal strength.
3. Move down to the other node and press Enter. The row now says
   "Contact".
4. Press Left to go back to the Added tab. The node is in your list.

Is the node not on the Heard tab? Wait a minute, or have it send
an advert again. A node only appears after your device receives its
advert.

## 3. Send the message

1. On the Added tab, press Enter on the contact, then Enter again on
   "Send message". The conversation opens with the cursor in the
   message box.
2. Type `hello` and press Enter.

Your message appears on the right with the word "sending" under it.

## 4. Read the delivery state

Within a few seconds the word changes:

- "delivered": the other device received the message and confirmed
  it. You are done.
- "no ack": no confirmation came back within about a minute. The
  message may still have arrived. Move closer, or wait until the
  other node is heard again, then press Up to select the message,
  press Enter and choose "Retry Send".
- "not delivered": the message could not be sent at all.

When the other person answers, their message appears on the left.
A banner at the top shows it if you are on another screen.

## What you did

The other device sent an advert, which gave yours its public key.
Adding it as a contact let your device encrypt a message that only
that contact can read. The "delivered" word is the other device's
confirmation coming back over the mesh.

Next:

- [Messages](messages.md) for channels and everything a conversation
  can do.
- [How the mesh works](mesh-basics.md) for how far a message travels.
