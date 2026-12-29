# Set up a home hub

This page installs a home hub on a Raspberry Pi, connects a home node
to it, and sets up coverage uploads from the T-Deck. For what the hub
is, see [Home hub](home-hub.md).

The hub is one Python file that uses only the standard library. It
needs Python 3.9 or newer and about 30 MB of memory. The installer is
for Debian and Raspberry Pi OS with systemd. In the examples the Pi has
the address `192.168.1.20` and the home node `192.168.1.50`. Use your
own.

## Try it on a computer first

You can run the hub from the source tree without installing anything.
Create a folder with a file `homehub.ini`:

```ini
[server]
bind = 127.0.0.1
port = 8080
db = homehub.db
secrets_dir = secrets

[node:home-a]
identities = hubbot
channels = #hiking
```

Then create the password and tokens, and start the server:

```sh
python3 server/homehub/homehub.py -c /path/to/homehub.ini init
python3 server/homehub/homehub.py -c /path/to/homehub.ini serve
```

`init` prints how many secret files it wrote, never their contents.
Relative paths in the file are relative to `homehub.ini`. Open
`http://127.0.0.1:8080/` and log in with the contents of
`secrets/ui_password`.

## Install on a Raspberry Pi

1. Get the source and run the installer:

```sh
git clone https://github.com/ezmesh/ezos.git
cd ezos/server/homehub
sudo sh install.sh
```

The first run copies `homehub.example.ini` to
`/etc/homehub/homehub.ini` and asks you to edit it.

2. Edit `/etc/homehub/homehub.ini`. Add one `[node:<name>]` section per
   home node, for example `[node:home-a]`. The name is yours to choose;
   it names the token files and labels the node in the web page.

3. Run the installer again:

```sh
sudo sh install.sh
```

It creates the system user `homehub`, copies the program to
`/opt/homehub`, creates `/var/lib/homehub` for the database and the
secrets, writes a web password and two tokens per node, and starts
`homehub.service`, which also starts at boot.

4. Read the web password:

```sh
sudo cat /var/lib/homehub/secrets/ui_password
```

5. Open `http://192.168.1.20:8080/` from a device on your network and
   log in.

Give the Pi and the home nodes fixed addresses in your router. The
addresses are written into settings on both sides and stop working
when they change.

## Connect a home node

Do this for each node, in the node's serial terminal (115200 baud) or
as owner admin commands. The commands are described in the
[Home node command reference](home-node/commands.md).

1. On the Pi, read the node's log token:

```sh
sudo cat /var/lib/homehub/secrets/home-a.log_token
```

2. On the node, add the channels the node should read, then point the
   log at the hub:

```
chan add #hiking
log url http://192.168.1.20:8080/log
log token <the log token>
log channels #hiking
log dms on
log nodes on
log stats on
log on
```

`log nodes on` fills the Nodes tab and `log stats on` the Homes and
Stats tabs. Leave them out if you only want messages.

3. To send from the web page, and to let the hub catch up after it
   missed entries, read the API token on the Pi:

```sh
sudo cat /var/lib/homehub/secrets/home-a.api_token
```

4. On the node, create an identity to send as and switch on the send
   API:

```
ident add hubbot
api token <the API token>
api channels #hiking
api on
```

5. In the node's section of `/etc/homehub/homehub.ini`, set the node's
   address and the identity:

```ini
[node:home-a]
api_url = http://192.168.1.50:5003
identities = hubbot
channels = #hiking
```

6. Restart the hub:

```sh
sudo systemctl restart homehub
```

Within a minute the Homes tab shows the node as online. Messages on
`#hiking` appear under Chan as they are heard.

A token you type in the serial terminal is visible in that terminal.
The node never prints it back.

## Set up coverage uploads from the T-Deck

1. On the Pi, read the upload token:

```sh
sudo cat /var/lib/homehub/secrets/coverage.token
```

2. On the T-Deck, open the Map, press Alt+M and select **Upload
   coverage log...**. Type the hub's address, `http://192.168.1.20:8080`,
   and then the token. The T-Deck remembers both.

The Cov tab of the hub lists the uploaded logs and draws them on a map:
green for a reply without repeaters, amber for a reply through
repeaters, red for no reply. Uploading a log with the same name again
replaces it.

To keep the position of your home out of the hub, rows within
`coverage_home_radius_m` of a home node are stored without a position.
The hub takes a home node's position from `lat` and `lon` in its
section, or else from the node's own advert. Logs uploaded before the
hub knew the position are not changed: upload them again.

## Configuration

The file is `/etc/homehub/homehub.ini`. No secret goes in it. Restart
the service after a change.

`[server]`:

| Key | Default | Meaning |
|-----|---------|---------|
| `bind` | `0.0.0.0` | Address to listen on. Use the Pi's LAN address to listen on one network only |
| `port` | `8080` | Port to listen on |
| `db` | `homehub.db` | SQLite database file |
| `secrets_dir` | `secrets` | Folder with the password and token files |
| `allow` | private ranges | Client networks, comma-separated. Others get 403 |
| `base_url` | (none) | Address of the hub as a browser sees it, used as the link in Discord alerts |
| `retention_days` | `365` | Delete messages, and nodes not heard, older than this |
| `node_history_days` | `30` | Delete observations of heard nodes older than this |
| `pull_minutes` | `15` | How often to ask each node for entries the hub missed |
| `stats_days` | `365` | Keep hourly statistics this long |
| `stats_raw_days` | `30` | Keep 5-minute statistics this long |
| `traffic_days` | `14` | Keep per-packet counts (Stats > Chattiness) this long |
| `radio_mhz` | `869.618` | Frequency of your nodes, used to show the right EU duty-cycle limit |
| `batt_low_pct` | `20` | Show a low-battery warning at or below this level |
| `chatty_per_hour` | `2` | Flag mesh nodes with this many adverts an hour or more |
| `far_km` | `50` | Nodes further than this from the nearest home node count as far away |
| `far_hops` | `3` | Nodes heard at this many hops or more count as far away |
| `my_names` | (none) | Extra names, comma-separated, whose mentions count as mentions of you |
| `spam_names` | (none) | Sender-name rules, comma-separated. Matching channel messages are hidden |
| `spam_text` | (none) | Message-text rules, comma-separated |
| `map_tiles` | `osm` | Map background: `osm`, `none`, or a tile URL with `{z}`, `{x}`, `{y}` |
| `coverage_home_radius_m` | `200` | Coverage rows this close to a home node lose their position. 0 turns it off |

The installer's example file sets `db` and `secrets_dir` to paths under
`/var/lib/homehub`.

`[node:<name>]`, one per home node:

| Key | Meaning |
|-----|---------|
| `api_url` | The node's send API, `http://<node address>:5003`. Leave empty for a node that only logs |
| `identities` | Identities the web page may send as, comma-separated |
| `channels` | Channels to list before the first message arrives |
| `lat`, `lon` | Position of the node, for the far-node statistics and for hiding coverage rows near home |

`[alerts]`:

| Key | Default | Meaning |
|-----|---------|---------|
| `discord_include_text` | `no` | Add the message text to DM and mention alerts |
| `max_posts` | `20` | Post at most this many alerts per window |
| `window_minutes` | `10` | Length of that window |

## Discord alerts

1. In Discord, open the channel settings, then Integrations >
   Webhooks, and copy the webhook URL.
2. On the Pi, put the URL in a secret file:

```sh
sudo install -m 0600 -o homehub -g homehub /dev/null /var/lib/homehub/secrets/discord_webhook
sudo nano /var/lib/homehub/secrets/discord_webhook
```

3. In the web page, open Settings (the bell tab) > Discord alerts.
   Switch alert types on or off, set thresholds and quiet hours, and
   send a test alert.

The hub reads the file every time it posts, so you do not restart it.
Alerts carry names, short key prefixes and numbers. They carry message
text only with `discord_include_text = yes`.

## Upgrade

```sh
cd ezos && git pull
cd server/homehub && sudo sh install.sh
```

The configuration, database and secrets are kept. Before a newer
version changes the database layout, the hub copies the database next
to itself as `homehub.db.v<number>-<date>-<time>.bak`.

## Replace the web password

```sh
sudo runuser -u homehub -- python3 /opt/homehub/homehub.py -c /etc/homehub/homehub.ini init --rotate-ui
sudo systemctl restart homehub
```

## Security

- Clients outside `allow` get 403. By default that is everything
  except loopback and private addresses.
- There is no TLS. Anyone who can read traffic on your network can read
  the messages and the tokens. Do not forward the port to the internet.
- The web page needs the password. Ten wrong passwords from one address
  lock that address out for 10 minutes.
- Secrets are files readable only by the `homehub` user. They are never
  in the configuration file.

## If it does not work

- The service does not start: `sudo journalctl -u homehub -n 30` shows
  the reason.
- A node stays "offline" in the Homes tab: check `api_url` and that
  `api on` is set on the node. Run `api` on the node to see its state.
- No messages arrive: run `log` on the node. Check the URL, that the
  log is on, and that the channel is in both `chan` and `log channels`.
- The node answers "not a private LAN address" to `log url`: the node
  pushes only to addresses in 10.x, 172.16 to 172.31 and 192.168.x.
- The T-Deck shows "Upload failed": check the address, that the T-Deck
  is on the hub's network, and the token.

The full description of every tab, chart and alert type is in
`server/homehub/README.md` in the repository.
