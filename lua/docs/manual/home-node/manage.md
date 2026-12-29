# Manage a paired home node

Menu > Settings > Home node lists the home nodes this T-Deck is paired
with. This page describes that screen. To pair a node, see
[Set up and pair a home node](setup.md).

## The list

Each row shows the node's name and, below it, its LAN address (or "mesh
only"), your role, the number of stored messages (`mbox`), the number
of linked home nodes (`link`) and the battery level.

- **Refresh all** asks every node for its status.
- **Collect from all** fetches the stored DMs from every node, see
  [Mailbox and weather](mailbox.md).
- **Add a home node** starts pairing.

Select a node to open it. Back (the back-arrow key) returns to the
list.

The line at the top shows the result of the last action, with "(via
LAN)" or "(via mesh)". "No answer. Check the node is on and in range."
appears when a node did not answer within 30 seconds.

## Status of one node

The first lines show the address, the node's ID, your role and the way
the last answer came. Below that:

- `rx` and `tx`: packets heard and sent. `nodes`: nodes the home node
  knows. `rssi`: signal of the last packet. `wifi`: its Wi-Fi state.
- **Battery**: charge in percent and millivolts, and charging,
  discharging or full. The line is red at 20 % or lower, and the T-Deck
  posts "Home node battery low" once when a node that is not charging
  drops that far.
- **Firmware**: the node's build, and the T-Deck's build when they
  differ. "older build without a version" means the node needs an
  update.

**Refresh status** under Node asks again.

## Radio

- **Repeat**: the node passes on mesh traffic. On by default.
- **Mute RF receive (bench)** (owners only): the node ignores
  everything it hears over the radio. For testing on a desk. Leave it
  off.
- **TX power** (owners only): -9 to 22 dBm. The node saves it.

## Update the node's firmware

The node updates itself over its Wi-Fi from the same release channels
as the T-Deck. Only an owner can do this. Admins see the state.

1. Under Firmware update, select **Check for update**. The line above
   it changes to "Up to date" or "Update available" with the new build.
2. Select **Update now** and confirm. The node downloads the build
   while it keeps repeating, shows the progress on its screen, checks
   the download against the signed release and restarts.

If the new build does not start, or the radio and Wi-Fi are not back
within 10 minutes, the node returns to the previous build. The screen
then shows "last update rolled back". "Update failed" is followed by
the reason.

## Admins

**Show admin list** lists every key on the node with its role: owner
(primary), owner or admin. Your own key is marked "(you)". An owner can
select a key and choose:

- **Make owner** or **Make admin**. The node refuses to demote its
  last owner.
- **Make primary owner**: the mailbox keeps this owner's DMs from now
  on. This deletes the messages stored so far.
- **Remove**: the key can no longer manage the node.

## Node

- **Reboot node** (owners only) restarts it.
- **Unpair** and **Forget locally** are described in
  [Set up and pair a home node](setup.md).

## What you cannot do from the T-Deck

The screen has no controls for the node's name, its Wi-Fi network, its
position, power saving, regions or the link between home nodes. Use
the serial terminal or the host tool for those, see the
[Home node command reference](commands.md) on the website.
