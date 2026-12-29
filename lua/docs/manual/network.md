# Network

Menu > Chat > Network lists the mesh nodes your device has heard, in
three groups: Repeaters, Room servers and Other clients. The number
after each heading counts its nodes. Within a group, the most recently
heard node is first. The list updates while it is open.

Other clients leaves out your own node and the nodes you saved as
contacts. Find those in [Contacts](contacts.md).

## What a row shows

- The first three characters of the node ID, and the name.
- How long ago the node's advert was heard: 33s, 33m, 3h or 1d.
- The signal of that advert in dBm. More negative is weaker. A node
  remembered from before a restart has no signal reading until it is
  heard again.
- On the right, the distance in hops: "direct", "1 hop", "2 hops".
  Each accent square is one repeater between you and the node, up to
  three.

## Keys

| Key   | Action                  |
|-------|-------------------------|
| Enter | Open the node's details |
| P     | Send your advert now    |
| Back  | Leave Network           |

P, or Alt+M > Send advert now, announces your node at once, so nearby
nodes learn about you and the list fills sooner. An advert travels
through every repeater in range, so P sends at most one every 15
seconds.

## Node details

Select a node to see its role (Chat client, Repeater or Room server),
the start of its public key, when it was last seen, the distance in
hops, the signal in dBm with the SNR, and the position from its advert
if it sent one. Below that:

- Chat client: Add as contact saves the node to Contacts. It reads
  "Already in contacts" if you saved it before.
- Room server: Join channel... opens the join form with the server's
  name filled in. Ask the operator for the password. See
  [Channels](channels.md).
- Repeater: information only. You do not connect to a repeater.

[How the mesh works](mesh-basics.md) explains adverts, hops and
repeaters.
