# Battery log

The battery log records how the battery drains, minute by minute, on
the SD card. Use it to compare two firmware builds or two settings.
It needs an SD card.

## Record a run

1. Open Menu > Settings > Power > Battery log...
2. Optional: select **Label** and type a note such as `desk, screen
   on`. The label is written in the header of the file. Changing it
   while logging starts a new file.
3. Turn on **Log battery every minute**. A new file starts in
   `/sd/batlog/`.
4. Unplug USB and use the device, or leave it, for as long as the
   test takes.

Logging continues after a restart until you turn it off. The logger
does not keep the screen or the processor awake. Each row is written
and closed by itself, so a flat battery loses at most the last
minute.

Files are named `<start time>-<build>.csv`, or `n<number>-<build>.csv`
when the clock was not set.

## Read a log on the device

Select a log in the list to see its graph:

- battery percentage in the accent colour, 0 to 100 on the left axis;
- voltage in amber, 3.0 to 4.4 V on the right axis;
- hours since USB was unplugged along the bottom.

The part recorded while a computer was connected is left out, so a
run can wait on USB before the test starts. "still on USB" means the
device has not been unplugged yet. Enter shows the whole log. Left
and Right switch between logs.

## Compare runs on a computer

Copy the files from the card, then run this in the ezOS repository:

```sh
python tools/battery/plot_batlog.py a.csv b.csv -o runs.png
```

To fetch the logs over USB instead, give the serial port of the
T-Deck:

```sh
python tools/battery/plot_batlog.py --pull <port> -o runs.png
```

The script draws all runs in one chart, each starting when USB was
unplugged. For each run it prints the hours logged, the hours to 0 %,
and the drain in % per hour and mV per hour. `--include-usb` keeps
the time on USB.

## Columns

Each row has the time, the uptime, the battery percentage, the
battery voltage in millivolts, whether the device thinks it is
charging, the screen state (0 on, 1 dim, 2 screensaver, 3 off), the
CPU clock and whether a USB host is connected.
