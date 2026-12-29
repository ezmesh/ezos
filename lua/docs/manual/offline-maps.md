# Get maps onto the SD card

The Map app reads `.tdmap` files from the `maps` folder on the SD
card. ezOS does not download maps. You build a file on a computer from
OpenStreetMap data and copy it to the card.

## What you need

- A computer with Python 3 and Docker. Docker runs Planetiler, which
  downloads and prepares the OpenStreetMap data. It needs about 10 GB
  of free disk space.
- The ezOS source code from
  [github.com/ezmesh/ezos](https://github.com/ezmesh/ezos). The map
  tools are in `tools/maps`.
- An SD card the T-Deck can read. See [Files](files.md) for how to
  format a card on the device.

## Build a region that has a preset

The presets are `monaco`, `amsterdam`, `netherlands` and `europe`.

1. Install the Python packages the tools use:

```sh
cd tools/maps
pip install -r requirements.txt
```

2. Prepare the source data. This is needed once per area and takes
   about 10 minutes for the Netherlands. The number is the deepest
   zoom level:

```sh
./planetiler.sh netherlands 14
```

3. Convert the region. The result is `netherlands.tdmap` in the
   current folder:

```sh
python make_map.py netherlands
```

If the source data for a preset is missing, `make_map.py` prints the
`planetiler.sh` command to run.

## Build another area

Prepare the country or area that contains it with `planetiler.sh`
(any area name Geofabrik publishes works), then give `make_map.py`
the file, the corners of the area and the zoom levels:

```sh
python make_map.py custom data/netherlands-z14.pmtiles \
    --bounds 4.7,52.3,5.05,52.45 --zoom 11,14 -o city.tdmap
```

`--bounds` is west, south, east, north in decimal degrees. `--zoom`
is the lowest and highest zoom level to include. Each extra zoom level
makes the file about four times larger. Add `--dry-run` to count the
tiles without building.

To add a preset of your own, edit `tools/maps/regions.py`.

## Copy the file to the card

Copy the `.tdmap` file into a folder named `maps` at the top of the
card. Put the card in the T-Deck and open Map. With one file the map
opens on it. With several files Map lists them, and all of them
supply tiles; see [Maps](maps.md).

## Check a file on the computer

`python make_map.py inspect netherlands.tdmap` prints the zoom levels,
the number of tiles and the first place names. To look at the map
itself, run `python -m http.server` in `tools/maps` and open
`viewer.html` from the address it prints.

## If it does not work

- `error: source PMTiles not found`: run the `planetiler.sh` command
  the message shows.
- `requested zoom A..B is outside source's M..N`: the source data was
  prepared with a lower zoom level. Lower `--zoom`, or run
  `planetiler.sh` again with a higher number.
- `bounds produce zero tiles at the requested zoom range`: check the
  order of the four numbers in `--bounds`.
- A build that was interrupted continues where it stopped when you
  run the same command again.
- Map shows "No .tdmap archives found": the file is not in the `maps`
  folder, or the card cannot be read.
