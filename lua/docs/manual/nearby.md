# Swap contacts (Wi-Fi)

Two ezOS devices near each other can swap contacts directly over
their Wi-Fi radios. No router is needed and no LoRa airtime is used.
The range is tens of metres, more in the open. This does not work
with phones or other MeshCore devices. For those, see
[Share your contact QR](contact-qr.md).

## Swap contacts

1. On both devices, open Menu > Chat > Swap contacts (Wi-Fi).
2. Wait a few seconds until the other device appears in the list.
3. On one device, select the other one. Your status line shows "Sent
   card" and a 6-digit code.
4. The other device asks "Add name?" and shows a code. Compare the
   two codes. If they match, select Add contact there.
5. That device sends its contact back. The same question, with the
   same code, appears on your device. Select Add contact.

If the codes differ, select Cancel. The device you reached is not the
one in front of you.

"No answer" means the other device did not reply. Check that the
Swap contacts screen is open on it, move closer and select it again.

## Send files the same way

File transfers between two contacts use the same link when the
devices are in range.

1. On the receiving device, open Files, press Alt+M and select Receive
   file here.
2. On the sending device, select the file, then Transfer, then the
   contact.

In range, the file goes directly, up to 64 MB or the free space. Out
of range, ezOS falls back to a transfer over the mesh and a Wi-Fi
hotspot, which is limited to 512 KB. Only contacts can send you files,
and only while you have Receive file here on.

## Battery and privacy

The Wi-Fi radio is on only while the Swap contacts screen is open,
while Receive file here is on, and during a transfer.

The link is encrypted with keys made from the two devices' mesh
identities and fresh random values, so a recording cannot be replayed.
While the Swap contacts screen is open, any ezOS device in range can
see your node name and send you its contact. Nothing is added until
you confirm.

## When two devices do not find each other

A device connected to a Wi-Fi network has to use that network's
channel. A device without a network listens on channel 1, and the
device that starts the swap tries every channel. Two devices connected
to different Wi-Fi networks on different channels cannot reach each
other. Disconnect one of them from Wi-Fi and try again.
