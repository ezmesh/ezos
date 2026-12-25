# Screenshots for PR #621 (resolution independence)

- sim-320x240.png, sim-480x222.png, sim-240x135.png: simulator after the change (tools/tests/sim_smoke/screens.sh).
- before-sim-*.png: simulator before the change (tools/sim/survey.sh on origin/test).
- device-after-6C9859.png: T-Deck 6C9859 at 320x240 running this branch (Desktop, Menu, Messages, Display settings, Calculator, Minesweeper). The device "before" captures caught the screensaver, so the before/after comparison at 320x240 is the pixel diff in the simulator (see the PR).
