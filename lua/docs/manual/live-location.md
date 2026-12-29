# Live location

Live location sends your GPS position to people you choose, at an
interval, for a limited time. They see you as a pin on their Map. It
is not a tracking guarantee: each update is sent once, without
retries, and can get lost.

Sharing is off after every restart, and nothing starts it except you.

## Start sharing

You need a GPS fix and a set clock.

1. Open Menu > Apps > Live location, or press Alt+M in the Map and
   select Live location.
2. Choose how often to send: every 1, 5 or 15 minutes.
3. Choose how long to share: 15, 60 or 240 minutes.
4. Choose "Send even when still", or only after moving 25, 100 or
   500 m. With a distance set, a pin can disappear on the other side
   while you stand still.
5. Switch on up to eight contacts, or one private channel. `#Public`
   is not offered.
6. Select Start sharing and confirm with Share.

The first position goes out as soon as there is a fix. The status bar
shows LIVE for as long as sharing is on, also while it is paused.

Contacts receive your position as encrypted direct messages. In a
channel, every member can read it.

## Check or stop sharing

Open Live location. The screen shows the state and the minutes left:

- Sharing ON: the last update was sent.
- Waiting for GPS, Waiting for clock: no fix or no time yet.
- Waiting for movement: you have not moved the chosen distance.
- Paused: survival power: the battery is very low. Sharing resumes
  when it recovers, or while SOS is on.

Select Stop sharing to end it. The other devices are told to remove
your pin. If that message gets lost, the pin expires by itself. Back
(the back-arrow key) leaves the screen without stopping. Sharing
stops by itself when the chosen time is over.

In the Frugal battery tier the interval doubles. See
[Power](settings/power.md).

## See other people's positions

Accept incoming pins is off by default. Switch it on at the end of
the Live location screen to show positions from your contacts and
your private channels on the Map. Switching it off removes the
received pins at once.

A live pin replaces the contact's pin from their advert and shows
its age in minutes. A pin from a channel says "group", because a
channel message does not prove who sent it.

A pin disappears after two missed updates, after an hour at most, or
when the sender's sharing time ends. Pins are kept in memory only.
Receiving a position never starts sharing on your device and never
sends your position back.

## Limits

- Starting SOS does not start Live location or change who receives
  it.
- An update that was already queued can still arrive after you stop.
- Older ezOS versions and other MeshCore apps may show an update as
  a line of text in the conversation.
