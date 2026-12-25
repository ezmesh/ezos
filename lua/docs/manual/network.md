# Network

Menu > Chat > Network lists the mesh nodes your device has heard that
are not in your contacts, grouped as Repeaters, Room servers and Other
clients. Within each group, the most recently heard node is first. The
list updates by itself while it is open.

Each row shows the start of the node's key, its name, how long ago it
was heard, and the signal strength of its last packet (or "direct" /
the number of hops when there is no signal reading). The squares and
the word on the right show the distance in hops.

Nodes you saved as contacts and your own node are not listed; find
those in Contacts.

## Keys

| Key       | Action                                         |
|-----------|------------------------------------------------|
| Enter     | Open the node's details                        |
| P         | Send your advert now                           |
| Backspace | Back                                           |

P (or Alt+M, Send advert now) announces your node to the mesh at once,
so nearby nodes answer and the list fills sooner. An advert travels
through every repeater in range, so P sends at most one advert every
15 seconds.

## Node details

The details screen shows the role (Chat client, Repeater or Room
server), the start of the public key, when it was last seen, the
distance in hops, the signal (dBm and SNR) and the advertised location
if there is one. Below that:

- Chat client: Add as contact saves the node to Contacts. It shows
  "Already in contacts" if you saved it before.
- Room server: Join channel... opens the join form with the server's
  name filled in. Ask the operator for the password.
- Repeater: information only.

See also: Mesh basics, Contacts.
