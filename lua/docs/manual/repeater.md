# Repeater

Your T-Deck can repeat mesh traffic for others, like a fixed repeater
does. It is off by default, because repeating keeps the radio
transmitting and shortens battery life. For a repeater that stays at
home, a home node is the better choice, see
[What a home node does](home-node/overview.md).

## Choose a mode

1. Open Menu > Settings > Power.
2. Select **Repeater** until it shows the mode you want.

- **off** (default): the T-Deck passes nothing on.
- **charging**: it repeats only while it is charging.
- **always**: it repeats on battery too. The battery drains faster.

Your own messages work the same in every mode.

## What you see while it repeats

The status bar shows `R` and a number, for example `R12`. The number
counts the packets queued for repeating since the device started, up to
`R999+`. It counts what was queued, not what arrived somewhere.

While it repeats, the T-Deck announces itself as a repeater in its
adverts. Other devices pick that up with the next advert they hear from
you, and again when you stop.

## How "charging" is decided

The T-Deck has no sensor for USB power. It estimates charging from the
battery voltage: high and not falling. Three things follow:

- After you plug in, or after a restart, it takes at least 3 minutes
  before repeating starts.
- After you unplug, it can take up to 30 seconds before repeating
  stops.
- A full battery that was unplugged a moment ago can still look like
  charging for a while.

The battery icon and the battery tiers use the same estimate.

## Limit what you pass on

Menu > Settings > Radio > Spam filter decides which packets the
repeater refuses: blocked nodes, an allow list, and limits for nodes
that send too often. See [Spam filter](spam-filter.md).

## Limits

- Switching to off cancels the packets still waiting, but not one that
  is already being sent.
- The T-Deck is a handheld. In a pocket or indoors it hears and reaches
  less than a repeater with a fixed antenna.
