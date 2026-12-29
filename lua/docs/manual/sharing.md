# Sharing

From a conversation you can send a contact, a channel invite, the
time, your location or an event. The other ezOS device shows it as a
card with actions. Someone using another MeshCore app sees a link to
ezme.sh instead.

## Send something

1. Open the conversation and press Alt+M.
2. Select one of the items below.

A direct message (DM) conversation offers all five. A channel offers
Share time, Share my location and Attach event...

- Share a contact...: pick one of your contacts. The receiver can add
  it. The card holds the contact's name and public key, which are
  public anyway.
- Invite to a channel...: pick one of your channels other than
  `#Public`. Only this one recipient can open the invite. It expires
  after 7 days and works once.
- Share time: sends your clock at once, for a device whose clock is
  not set.
- Share my location: sends your current GPS position. In a DM only
  the recipient can read it. In a channel every member can.
- Attach event...: fill in Title, Date, Time and Duration in minutes,
  and optionally switch on "Attach my GPS location". Date and time are
  in UTC. The title is limited to plain ASCII.

Share my location needs a GPS fix. If the GPS was asleep, the message
"GPS is starting, try again when it has a fix" appears. Without a fix,
a second try sends the home position you broadcast in adverts, if you
set one.

## Use what you received

Select the message (press Enter on it, or tap it) to open its menu. A
tap never acts on its own.

- Contact: "Add name to contacts", then confirm.
- Channel invite: "Join channel 'name'", then confirm.
- Time: "Sync clock to this time", then confirm. The menu first shows
  how old the time is. A stale time is marked as inaccurate.
- Location: Show on map, Navigate here or Copy coordinates. Show on
  map needs an offline map that covers the place.
- Event: Add to reminders gives a notification 10 minutes before the
  start and another at the start. Reminders are kept across restarts.
  Show on map appears when the sender attached a position.

An event that has started shows "Event has started/ended" and cannot
be added.

## When an invite does not open

- "Invite already used": an invite works once. After you join, the
  same invite is refused, also if you leave the channel later.
- "(cannot open)": the invite was made for someone else, was changed
  on the way, or has expired. Both devices need their clock set for
  the 7-day limit to work.
- "Invite from older ezOS, ask for a new one": the sender's ezOS uses
  an invite format this version no longer accepts.

In all three cases, ask the sender for a new invite.
