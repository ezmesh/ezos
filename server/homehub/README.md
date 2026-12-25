# Home hub

A small LAN server for ezOS home nodes. It receives the channel messages
and DMs that home nodes push with `log url` / `log on`, stores them in
SQLite, and shows them in a web UI. From the UI you can send messages
back through a node's send API (`api on`, port 5003).

It is one Python file using only the standard library (`sqlite3`,
`http.server`), so it runs on a Raspberry Pi 3 with no extra packages.
Memory use is about 30 MB.

![Channel view](docs/channel.png)

## What it does

- `POST /log` takes the batches the node sends (`src/home/lan_log.cpp`,
  format in `src/home/lan_api_proto.h`): a JSON array of events with
  `Authorization: Bearer <token>`. Each node has its own token, which is
  how the hub knows which node sent a batch.
- Events are stored once per id. The id is the same on every home node
  that heard the packet, so a message heard by two nodes, or a batch the
  node retried, is not stored twice. The UI shows which nodes heard it,
  with RSSI, SNR and hops.
- The node drops a batch from its queue on any 2xx answer and retries on
  anything else. The hub answers 200 only after the batch is committed.
  Items that are not valid events are counted as rejected but still get
  200, so one bad item cannot block the node's queue. A body that is not
  a JSON array gets 400, a wrong token 401.
- The web UI lists channels, DMs per identity and peer, node status
  (each node's `GET /status`, polled every minute) and a search over all
  stored text. The compose box sends through a node's `POST /send` as
  one of the identities listed for that node. When the node refuses, the
  UI shows its answer, for example `403: channel not in api channels` or
  `429: rate limited`.
- Messages older than `retention_days` are deleted every hour.

## Install

On the Pi (Debian / Raspberry Pi OS with Python 3.9 or newer):

```sh
git clone https://github.com/ezmesh/ezos.git
cd ezos/server/homehub
sudo sh install.sh
```

The first run copies `homehub.example.ini` to
`/etc/homehub/homehub.ini`. Edit it: add one `[node:<name>]` section per
home node, then run `sudo sh install.sh` again. The script:

- creates the `homehub` system user,
- copies the app to `/opt/homehub`,
- creates `/var/lib/homehub` (database and secrets, mode 0700),
- runs `homehub.py init`, which writes a UI password and, for every
  node, a log token and an API token into `/var/lib/homehub/secrets/`
  (one file each, mode 0600). It prints file names, never the values,
- installs and starts `homehub.service`, enabled at boot.

Read the UI password on the Pi with:

```sh
sudo cat /var/lib/homehub/secrets/ui_password
```

Then open `http://<pi address>:8080/` from a device on the LAN.

To replace the UI password, run
`sudo runuser -u homehub -- python3 /opt/homehub/homehub.py -c /etc/homehub/homehub.ini init --rotate-ui`
and restart the service.

## Upgrade

```sh
cd ezos && git pull
cd server/homehub && sudo sh install.sh
```

The config, database and secrets are kept.

## Connect a home node

For a node named `home-a` in `homehub.ini`, on the node's USB console
(115200 baud) or as owner admin commands:

```
log url http://<pi address>:8080/log
log token <contents of /var/lib/homehub/secrets/home-a.log_token>
log channels #mychan
log dms on
log on
```

`log dms on` logs DMs to the node itself and to all its extra
identities. To send from the UI as well:

```
ident add hubbot
api token <contents of /var/lib/homehub/secrets/home-a.api_token>
api channels #mychan
api on
```

and set `api_url = http://<node address>:5003` and
`identities = hubbot` in the node's section, then restart the service
(`sudo systemctl restart homehub`). The node's address is on its OLED
and in its `status` output. Give the Pi and the nodes fixed DHCP leases,
or the URLs stop working when an address changes.

Typing the token on the console means it appears in that terminal. The
node never echoes it back in `log` or `api` output.

## Configuration

See `homehub.example.ini`. The `[server]` keys:

| Key | Default | Meaning |
|-----|---------|---------|
| `bind` | `0.0.0.0` | Listen address |
| `port` | `8080` | Listen port |
| `db` | `homehub.db` | SQLite file |
| `secrets_dir` | `secrets` | Token and password files |
| `retention_days` | `365` | Delete messages older than this |
| `allow` | private ranges | Client networks; others get 403 |

Relative paths are relative to the config file.

## Security

- LAN only: clients outside `allow` get 403, and the node only pushes to
  private addresses anyway. There is no TLS; anyone on the LAN who can
  read traffic can read messages and the tokens. Do not forward the port.
- The UI needs the password. Sessions are HttpOnly, SameSite=Strict
  cookies; POSTs also need a CSRF token. Ten wrong passwords from one
  address lock it out for 10 minutes.
- Secrets are files in `secrets_dir`, mode 0600, never in the config or
  the repository.
- Message text from the mesh is only ever inserted as text, never as
  HTML, and the page has a strict Content Security Policy.

## Design

The UI uses the ezOS design language: the dark palette and Mint accent
from `lua/ezui/theme.lua`, stepped corners from `lua/ezui/dl.lua` (drawn
by `/box.svg` as 9-slice images, no rounded corners or shadows), the 2 px
accent focus ring, the pixel icons from `tools/icons/pixel_icons.json`,
and the Ark Pixel 12 font (SIL OFL 1.1, license in `static/`; subset to
Latin). Keys: Alt+1 to Alt+4 switch views, `/` search, `j`/`k` move in
the list, `c` compose, Enter send.

## Tests

```sh
python3 tools/tests/homehub_server.py
```

`tools/tests/run_all.sh` runs it with the other host tests.
