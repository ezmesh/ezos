#!/usr/bin/env python3
"""Home hub: LAN server that stores the logs ezOS home nodes push and
sends messages back through their HTTP send API.

Python 3 standard library only (sqlite3 + http.server), so it runs on a
Raspberry Pi without extra packages.

Endpoints
  POST /log        receiver for the home node LAN log push
                   (src/home/lan_log.cpp). Body: JSON array of events,
                   header "Authorization: Bearer <node log token>".
  GET  /           web UI (session cookie, see /login)
  POST /api/coverage/upload?name=<x.csv>
                   coverage-test CSV from a T-Deck (lua/services/
                   coverage_walk.lua), header "Authorization: Bearer
                   <secrets_dir/coverage.token>", max 1 MiB. Rows within
                   coverage_home_radius_m of a home node lose their
                   position before storage. Same name replaces the log.
  GET  /api/coverage, /api/coverage/points?name=
  POST /api/coverage/delete
                   Coverage page (session cookie; POST also X-CSRF)
  /api/...         JSON for the web UI (session cookie)

Heard nodes: with `log nodes on` the node also pushes one event per
ADVERT it accepts ("type":"node"). Every pushed event carries "seq" and
"boot"; a jump in seq means events were lost or deferred on the node, so
the hub fetches what the node still has with GET /events?since=<seq> and
refreshes the node table with GET /nodes (both on the node's send API,
src/home/lan_api.h). It does the same every pull_minutes, and when a
node answers GET /status again after being unreachable.

Receiver semantics, matching the node: the node drops a batch from its
queue on any 2xx answer and retries the whole batch with backoff
(5 s doubling to 5 min) on anything else. So a 2xx is only sent after
the batch is committed, duplicates (same event id, from a retry or from
a second home node that heard the same packet) are ignored, and a batch
with a malformed item still gets 200 so one bad item cannot wedge the
node's queue. Only a body that is not a JSON array gets 400.

See README.md for configuration and deployment.
"""

import argparse
import bisect
import collections
import configparser
import copy
import gzip
import hashlib
import hmac
import ipaddress
import json
import math
import os
import re
import secrets
import shutil
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "3"
HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")

MAX_LOG_BODY = 64 * 1024   # the node sends at most 4 KiB per batch
MAX_UI_BODY = 8 * 1024
SESSION_TTL = 30 * 24 * 3600
STATUS_POLL_S = 60
PULL_PAGES = 32            # pages per catch-up / snapshot, 8 events or 16 nodes each
HEX = set("0123456789abcdef")
MAX_TEXT = 160             # lanapi::kMaxText

# ezOS dark palette (lua/ezui/theme.lua) and the Mint accent preset.
PALETTE = {
    "INK": "#0A0E10", "S1": "#11181B", "S2": "#1A2428", "LINE": "#2B383E",
    "TEXT": "#E6F0EC", "MUTED": "#97AAA4", "AMBER": "#FFB454", "RED": "#FF7A6B",
    "ACCENT": "#7FE3C4", "ACCENT_DEEP": "#1F8A7A", "ACCENT_INK": "#05231D",
}

# Corner cuts of lua/ezui/dl.lua (per-row insets from the top edge).
CUTS = {1: [1], 2: [2, 1], 5: [5, 3, 2, 1, 1]}

DEFAULT_ALLOW = "127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,fe80::/10,fd00::/8"


# ---------------------------------------------------------------------------
# Configuration

MENTION_MAX = 48


def parse_mentions(text):
    """Names mentioned in MeshCore `@[Name]` format, in order.

    Same rules as lua/util/mentions.lua on the T-Deck: the name ends at
    the first `]`, is trimmed and must be non-empty and at most 48 bytes;
    an unclosed or nested `@[` is plain text."""
    out = []
    if not isinstance(text, str):
        return out
    pos = 0
    while True:
        s = text.find("@[", pos)
        if s < 0:
            break
        close = text.find("]", s + 2)
        if close < 0:
            break
        raw = text[s + 2:close]
        nested = raw.find("@[")
        name = raw.strip()
        if nested >= 0:
            pos = s + 2 + nested
        elif name and len(raw.encode("utf-8")) <= MENTION_MAX:
            out.append(name)
            pos = close + 1
        else:
            pos = s + 2
    return out


def mentions_any(text, names):
    """True when `text` mentions one of `names` (case-insensitive)."""
    want = {n.strip().lower() for n in names if n and n.strip()}
    return any(m.lower() in want for m in parse_mentions(text))


# ---------------------------------------------------------------------------
# Re-send folding. Some MeshCore clients repeat a channel message by adding
# one more trailing space to the sender name (and a new timestamp), so
# repeaters do not drop the copy as a duplicate. The hub keeps every copy
# and shows them as one message; same rule as lua/services/channels.lua.

FOLD_WINDOW = 1800   # seconds after the first copy that a re-send may arrive


def fold_key(channel, sender, text):
    """Identity of a channel message for re-send folding: channel, sender
    and text with trailing whitespace removed."""
    return (channel, (sender or "").rstrip(), (text or "").rstrip())


def fold_messages(rows, keep=None):
    """Folds channel re-sends in `rows` (dicts with id, type, channel,
    sender, text, received; any order). A copy joins the oldest group with
    the same fold_key whose first copy was received at most FOLD_WINDOW
    seconds earlier. Returns the first copy of each group (and every
    non-chan row) newest first; each first copy gets `copies` (every
    transmission, oldest first: id, eid, ts, received, seen) and its
    sender stripped. With `keep` (a set of ids) only groups whose first
    copy is in `keep` are returned, so context rows can complete groups
    without being shown themselves."""
    out, open_groups = [], {}
    for r in sorted(rows, key=lambda r: r["id"]):
        if r["type"] != "chan":
            out.append(r)
            continue
        k = fold_key(r["channel"], r["sender"], r["text"])
        g = open_groups.get(k)
        if g is not None and r["received"] - g["received"] <= FOLD_WINDOW:
            g["copies"].append(r)
            continue
        r["copies"] = [r]
        open_groups[k] = r
        out.append(r)
    res = []
    for r in out:
        if keep is not None and r["id"] not in keep:
            continue
        if r["type"] == "chan":
            if r["sender"]:
                r["sender"] = r["sender"].rstrip()
            r["copies"] = [{"id": c["id"], "eid": c["eid"], "ts": c["ts"], "received": c["received"],
                            "seen": c.get("seen", [])} for c in r["copies"]]
        res.append(r)
    res.sort(key=lambda r: -r["id"])
    return res


# ---------------------------------------------------------------------------
# Sender-name hide rules (same semantics as the T-Deck firmware)

SPAM_RULE_MAX = 24
SPAM_RULES_MAX = 32
_WS = " \t\r\n"


def _fold(s):
    """ASCII-only lower-casing (non-ASCII bytes compare as-is)."""
    return "".join(chr(ord(c) + 32) if "A" <= c <= "Z" else c for c in s)


def validate_spam_rule(rule):
    """The rule, unchanged, when valid; raises ValueError otherwise.

    1..24 printable ASCII characters, no leading or trailing whitespace.
    A trailing `#` means "followed by one or more digits"; the part before
    it must be non-empty and contain no `#`."""
    if not isinstance(rule, str) or not rule:
        raise ValueError("rule empty")
    if len(rule) > SPAM_RULE_MAX:
        raise ValueError("rule longer than %d characters" % SPAM_RULE_MAX)
    if any(not (0x20 <= ord(c) <= 0x7E) for c in rule):
        raise ValueError("rule must be printable ASCII")
    if rule != rule.strip(_WS):
        raise ValueError("rule has leading or trailing spaces")
    if rule.endswith("#") and (len(rule) == 1 or "#" in rule[:-1]):
        raise ValueError("a # rule needs a name before the # and only one #")
    return rule


def parse_spam_rules(text, validate=None, key="spam_names"):
    """Valid rules from a comma-separated list, deduplicated
    case-insensitively; invalid entries are skipped with a warning."""
    validate = validate or validate_spam_rule
    out, seen = [], set()
    for x in (text or "").split(","):
        x = x.strip()
        if not x:
            continue
        try:
            validate(x)
        except ValueError as e:
            sys.stderr.write("homehub: %s: skipping %r: %s\n" % (key, x, e))
            continue
        if _fold(x) not in seen:
            seen.add(_fold(x)); out.append(x)
    return out[:SPAM_RULES_MAX]


def spam_rule_matches(rule, sender):
    """True when the whitespace-trimmed `sender` matches `rule`: exact
    (case-insensitive), or for `Prefix#` the prefix plus one or more
    ASCII digits."""
    if not isinstance(sender, str):
        return False
    name, r = _fold(sender.strip(_WS)), _fold(rule)
    if r.endswith("#"):
        p = r[:-1]
        rest = name[len(p):]
        return name.startswith(p) and rest != "" and all("0" <= c <= "9" for c in rest)
    return name == r


# Message-text hide rules. Matched in Python (SQLite cannot do the
# folding); see Store.spam_text_sync for how the results reach SQL.

TEXT_RULE_MAX = 32
TEXT_RULE_STARS = 2


def _latin1_base():
    """U+00C0..U+00FF letters -> base ASCII letter (lowercase). Other
    code points in that block (x, division sign, thorn) are dropped."""
    m = {}
    for base, chars in (("a", "\u00c0\u00c1\u00c2\u00c3\u00c4\u00c5\u00c6"), ("c", "\u00c7"),
                        ("e", "\u00c8\u00c9\u00ca\u00cb"), ("i", "\u00cc\u00cd\u00ce\u00cf"),
                        ("d", "\u00d0"), ("n", "\u00d1"),
                        ("o", "\u00d2\u00d3\u00d4\u00d5\u00d6\u00d8"),
                        ("u", "\u00d9\u00da\u00db\u00dc"), ("y", "\u00dd"), ("s", "\u00df")):
        for c in chars:
            m[c] = base
            if c != "\u00df":
                m[chr(ord(c) + 0x20)] = base       # lowercase twin
    m["\u00ff"] = "y"
    return m


_LATIN1 = _latin1_base()


def fold_text(text):
    """Message body as text rules see it: ASCII lowercased, Latin-1
    letters (U+00C0..U+00FF) reduced to their base letter, every other
    non-ASCII code point removed ("b\U0001F600uy" -> "buy")."""
    out = []
    for c in text or "":
        o = ord(c)
        if o < 0x80:
            out.append(chr(o + 32) if 0x41 <= o <= 0x5A else c)
        else:
            b = _LATIN1.get(c)
            if b:
                out.append(b)
    return "".join(out)


def validate_text_rule(rule):
    """The rule, unchanged, when valid; raises ValueError otherwise.

    1..32 printable ASCII characters, no leading or trailing space, at
    most two `*` wildcards, at least two characters that are neither `*`
    nor space. `"word"` (quotes around the whole rule) is a whole-word
    match; a `"` anywhere else is not allowed."""
    if not isinstance(rule, str) or not rule:
        raise ValueError("rule empty")
    if len(rule) > TEXT_RULE_MAX:
        raise ValueError("rule longer than %d characters" % TEXT_RULE_MAX)
    if any(not (0x20 <= ord(c) <= 0x7E) for c in rule):
        raise ValueError("rule must be printable ASCII")
    if rule != rule.strip(" "):
        raise ValueError("rule has leading or trailing spaces")
    inner = rule
    if len(rule) >= 2 and rule[0] == '"' and rule[-1] == '"':
        inner = rule[1:-1]
        if not inner:
            raise ValueError("empty quoted rule")
    if '"' in inner:
        raise ValueError('quotes only around the whole rule ("word")')
    if inner.count("*") > TEXT_RULE_STARS:
        raise ValueError("at most %d * wildcards" % TEXT_RULE_STARS)
    if sum(1 for c in inner if c not in "* ") < 2:
        raise ValueError("rule needs at least 2 characters besides * and spaces")
    return rule


def text_rule_regex(rule):
    """Compiled pattern for a valid text rule, applied to fold_text()."""
    word = len(rule) >= 2 and rule[0] == '"' and rule[-1] == '"'
    inner = _fold(rule[1:-1] if word else rule)
    pat = ".*?".join(re.escape(x) for x in inner.split("*"))
    if word:
        pat = r"(?<![a-z0-9_])" + pat + r"(?![a-z0-9_])"
    return re.compile(pat, re.S)


def text_rule_matches(rule, text):
    """True when the message body `text` matches text rule `rule`."""
    return isinstance(text, str) and text_rule_regex(rule).search(fold_text(text)) is not None


# SQL twin of spam_rule_matches over e.sender. SQLite's lower() folds
# ASCII only, like _fold().
_SQL_NAME = "lower(trim(e.sender, ' '||char(9)||char(13)||char(10)))"


def spam_sql(rules, text_rules=False):
    """(expression, args): true for chan events whose sender matches one
    of `rules`, or (text_rules) whose rowid Store.spam_text_sync put in
    temp.spam_hit; false otherwise (never NULL)."""
    if not rules and not text_rules:
        return "0", []
    parts, args = [], []
    if text_rules:
        parts.append("e.rowid IN (SELECT ev FROM temp.spam_hit)")
    for r in rules:
        r = _fold(r)
        if r.endswith("#"):
            p = r[:-1]
            parts.append("(length(%s) > %d AND substr(%s, 1, %d) = ? AND ltrim(substr(%s, %d), '0123456789') = '')"
                         % (_SQL_NAME, len(p), _SQL_NAME, len(p), _SQL_NAME, len(p) + 1))
            args.append(p)
        else:
            parts.append("%s = ?" % _SQL_NAME)
            args.append(r)
    return "(e.type = 'chan' AND e.sender IS NOT NULL AND (%s))" % " OR ".join(parts), args


class NodeCfg:
    def __init__(self, name, api_url, log_token, api_token, identities, channels):
        self.name = name
        self.api_url = api_url.rstrip("/") if api_url else ""
        self.log_token = log_token
        self.api_token = api_token
        self.identities = identities
        self.channels = channels
        # Position for the far-node scope statistics (lat / lon in the
        # node section); None = take it from the node's own ADVERT.
        self.lat = None
        self.lon = None


class Config:
    def __init__(self, path):
        cp = configparser.ConfigParser(interpolation=None)
        if not cp.read(path):
            raise SystemExit("config not found: %s" % path)
        base = os.path.dirname(os.path.abspath(path))
        s = cp["server"] if cp.has_section("server") else {}
        self.bind = s.get("bind", "0.0.0.0")
        self.port = int(s.get("port", "8080"))
        self.db = self._path(base, s.get("db", "homehub.db"))
        self.secrets = self._path(base, s.get("secrets_dir", "secrets"))
        self.retention_days = int(s.get("retention_days", "365"))
        self.node_history_days = int(s.get("node_history_days", "30"))
        self.pull_minutes = int(s.get("pull_minutes", "15"))
        self.stats_days = int(s.get("stats_days", "365"))
        self.stats_raw_days = int(s.get("stats_raw_days", "30"))
        # Per-packet attribution (traffic events) is kept this long.
        self.traffic_days = int(s.get("traffic_days", "14"))
        self.radio_mhz = float(s.get("radio_mhz", "869.618"))
        # Home-node battery at or below this percentage shows a warning.
        self.batt_low_pct = max(0, min(100, int(s.get("batt_low_pct", "20"))))
        self.chatty_per_hour = float(s.get("chatty_per_hour", "2"))
        # Region-scope statistics: a mesh node counts as far away beyond
        # far_km from the nearest home node, or at far_hops hops or more.
        self.far_km = float(s.get("far_km", "50"))
        self.far_hops = int(s.get("far_hops", "3"))
        # Coverage-log rows this close to a home node lose their position
        # at upload, so the Coverage page never reveals where homes are.
        self.coverage_home_radius_m = max(0.0, float(s.get("coverage_home_radius_m", "200")))
        self.coverage_token_file = os.path.join(self.secrets, "coverage.token")
        self.allow = [ipaddress.ip_network(n.strip(), strict=False)
                      for n in s.get("allow", DEFAULT_ALLOW).split(",") if n.strip()]
        self.ui_password_file = os.path.join(self.secrets, "ui_password")
        # Extra names that count as "me" for the Mentions of me filter,
        # on top of the home nodes' identities and section names.
        self.my_names = [x.strip() for x in s.get("my_names", "").split(",") if x.strip()]
        self.map_tiles = map_tiles_template(s.get("map_tiles", "osm"))
        # Channel messages from these sender names are hidden in the UI
        # (still stored). More rules can be added from the UI (DB table).
        self.spam_names = parse_spam_rules(s.get("spam_names", ""))
        # Same for message-text rules (commas cannot appear in these).
        self.spam_text = parse_spam_rules(s.get("spam_text", ""), validate_text_rule, "spam_text")
        # Hub address for links in alert messages, e.g. http://pi3.local:8080/
        bu = s.get("base_url", "").strip()
        self.base_url = bu if urllib.parse.urlsplit(bu).scheme in ("http", "https") else ""
        a = cp["alerts"] if cp.has_section("alerts") else {}
        self.alert_include_text = a.get("discord_include_text", "no").strip().lower() in ("yes", "true", "on", "1")
        self.alert_max_posts = max(1, int(a.get("max_posts", "20")))
        self.alert_window_min = max(1, int(a.get("window_minutes", "10")))
        self.nodes = {}
        for sec in cp.sections():
            if not sec.startswith("node:"):
                continue
            name = sec[5:].strip()
            n = cp[sec]
            lt = read_secret(os.path.join(self.secrets, "%s.log_token" % name))
            at = read_secret(os.path.join(self.secrets, "%s.api_token" % name))
            self.nodes[name] = NodeCfg(
                name, n.get("api_url", ""), lt, at,
                [x.strip() for x in n.get("identities", "").split(",") if x.strip()],
                [x.strip() for x in n.get("channels", "").split(",") if x.strip()])
            try:
                lat, lon = float(n.get("lat", "")), float(n.get("lon", ""))
                if -90 <= lat <= 90 and -180 <= lon <= 180:
                    self.nodes[name].lat, self.nodes[name].lon = lat, lon
            except ValueError:
                pass

    def me_names(self):
        """Names whose `@[Name]` mentions count as mentions of the user:
        my_names, every node's identities and the node section names."""
        seen, out = set(), []
        for n in self.my_names + [i for nd in self.nodes.values() for i in nd.identities] + list(self.nodes):
            if n.lower() not in seen:
                seen.add(n.lower()); out.append(n)
        return out

    @staticmethod
    def _path(base, p):
        return p if os.path.isabs(p) else os.path.join(base, p)

    def node_for_token(self, token):
        """Node whose log token equals `token` (constant-time compare)."""
        found = None
        for n in self.nodes.values():
            if n.log_token and hmac.compare_digest(n.log_token.encode(), token.encode()):
                found = n
        return found

    def client_allowed(self, ip):
        try:
            a = ipaddress.ip_address(ip.split("%")[0])
        except ValueError:
            return False
        if getattr(a, "ipv4_mapped", None):
            a = a.ipv4_mapped
        return any(a in net for net in self.allow)


OSM_TILES = "https://tile.openstreetmap.org/{z}/{x}/{y}.png"


def map_tiles_template(v):
    """Basemap tile URL template for the Map view from the `map_tiles`
    setting: "osm" (default), "none" (grid only) or an http(s) URL with
    {z}, {x} and {y}. Anything else falls back to "none" so a typo never
    loads tiles from an unexpected place."""
    v = (v or "").strip()
    if v.lower() in ("", "osm"):
        return OSM_TILES
    if v.lower() == "none":
        return ""
    u = urllib.parse.urlsplit(v)
    if u.scheme in ("http", "https") and u.netloc and all(k in v for k in ("{z}", "{x}", "{y}")) \
            and not any(c in v for c in " ;'\"\\"):
        return v
    sys.stderr.write("homehub: map_tiles: ignoring invalid template %r, using none\n" % v)
    return ""


def tile_origin(tpl):
    """CSP source for a tile template: scheme://host[:port], with {s}
    subdomains widened to a wildcard."""
    if not tpl:
        return ""
    u = urllib.parse.urlsplit(tpl)
    return "%s://%s" % (u.scheme, u.netloc.replace("{s}", "*"))


def read_secret(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except FileNotFoundError:
        return ""


def write_secret(path, value):
    """Writes a secret file with mode 0600 (created that way, never wider)."""
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(value + "\n")
    os.chmod(path, 0o600)


def hash_password(pw, salt=None):
    salt = salt or secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, 200000)
    return salt, dk


# ---------------------------------------------------------------------------
# Storage

SCHEMA = """
CREATE TABLE IF NOT EXISTS events (
    rowid INTEGER PRIMARY KEY,
    eid TEXT NOT NULL,            -- 8 hex digits, same on every home node
    type TEXT NOT NULL,           -- chan | dm | out
    channel TEXT,                 -- chan / out to a channel
    ident TEXT,                   -- receiving (dm) or sending (out) identity
    peer_key TEXT,                -- dm sender / out recipient key prefix
    sender TEXT,
    text TEXT NOT NULL,
    ts INTEGER,                   -- sender timestamp
    received INTEGER NOT NULL,    -- hub clock at first arrival
    UNIQUE (type, eid)
);
CREATE INDEX IF NOT EXISTS ev_chan ON events (channel, rowid);
CREATE INDEX IF NOT EXISTS ev_dm ON events (ident, peer_key, rowid);
CREATE INDEX IF NOT EXISTS ev_recv ON events (received);
-- Re-send folding in /api/messages reads a channel's rows by time.
CREATE INDEX IF NOT EXISTS ev_chan_recv ON events (channel, received);
CREATE TABLE IF NOT EXISTS sightings (
    ev INTEGER NOT NULL REFERENCES events(rowid) ON DELETE CASCADE,
    node TEXT NOT NULL,
    rssi INTEGER, snr REAL, hops INTEGER,
    received INTEGER NOT NULL,
    route TEXT, tcode INTEGER, scope TEXT,   -- schema 4, see SCOPE_COLUMNS
    PRIMARY KEY (ev, node)
);
CREATE INDEX IF NOT EXISTS sight_node_recv ON sightings (node, received);
CREATE TABLE IF NOT EXISTS node_stats (
    node TEXT PRIMARY KEY,
    reported_name TEXT,
    last_post INTEGER, posts INTEGER DEFAULT 0, events INTEGER DEFAULT 0,
    dups INTEGER DEFAULT 0, rejected INTEGER DEFAULT 0
);
CREATE TABLE IF NOT EXISTS sessions (
    sid_hash TEXT PRIMARY KEY, created INTEGER NOT NULL, csrf TEXT NOT NULL
);
-- Heard nodes (schema 2). mesh_nodes is one row per mesh node (latest
-- identity), node_seen one row per (node, observing home node), node_obs
-- the history, pruned after node_history_days.
CREATE TABLE IF NOT EXISTS mesh_nodes (
    key TEXT PRIMARY KEY,         -- 64 hex pubkey
    name TEXT, role INTEGER, lat REAL, lon REAL,
    adv_ts INTEGER, sig_valid INTEGER,
    first_seen INTEGER NOT NULL, last_seen INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS node_seen (
    key TEXT NOT NULL, observer TEXT NOT NULL,
    first_seen INTEGER NOT NULL, last_seen INTEGER NOT NULL, count INTEGER NOT NULL DEFAULT 0,
    last_rssi INTEGER, last_snr REAL, best_rssi INTEGER, best_snr REAL,
    hops INTEGER, path TEXT, path_hash_size INTEGER, via_lan INTEGER, adv_ts INTEGER,
    source TEXT,                  -- push | pull (snapshot)
    route TEXT, tcode INTEGER, scope TEXT,   -- of the last pushed ADVERT
    PRIMARY KEY (key, observer)
);
CREATE INDEX IF NOT EXISTS seen_obs ON node_seen (observer, last_seen);
CREATE TABLE IF NOT EXISTS node_obs (
    id INTEGER PRIMARY KEY,
    key TEXT NOT NULL, observer TEXT NOT NULL, eid TEXT, name TEXT,
    adv_ts INTEGER, rssi INTEGER, snr REAL, hops INTEGER, path TEXT, via_lan INTEGER,
    source TEXT NOT NULL, received INTEGER NOT NULL,
    route TEXT, tcode INTEGER, scope TEXT,
    UNIQUE (observer, key, adv_ts)
);
CREATE INDEX IF NOT EXISTS obs_key ON node_obs (key, id);
CREATE INDEX IF NOT EXISTS obs_recv ON node_obs (received);
-- Covering index of directly heard observations for homes_signal().
CREATE INDEX IF NOT EXISTS obs_direct ON node_obs (observer, received, rssi, snr, hops, via_lan)
    WHERE hops = 0 AND COALESCE(via_lan, 0) = 0;
-- Push sequence tracking per home node (gap detection and catch-up).
CREATE TABLE IF NOT EXISTS feed_state (
    node TEXT PRIMARY KEY,
    boot INTEGER, last_seq INTEGER NOT NULL DEFAULT 0,
    want_since INTEGER,           -- catch-up wanted from this seq (NULL = none)
    want_snapshot INTEGER NOT NULL DEFAULT 0,
    gaps INTEGER NOT NULL DEFAULT 0, lost INTEGER NOT NULL DEFAULT 0,
    recovered INTEGER NOT NULL DEFAULT 0, catchups INTEGER NOT NULL DEFAULT 0,
    last_gap INTEGER, last_catchup INTEGER, last_snapshot INTEGER, last_error TEXT
);
-- Statistics (schema 3). home_stats holds the 5-minute intervals the
-- home nodes push (`log stats on`), kept stats_raw_days; the *_hourly
-- tables and node_day are rollups written at ingest time, kept
-- stats_days, so the Stats views never scan raw rows.
CREATE TABLE IF NOT EXISTS home_stats (
    id INTEGER PRIMARY KEY,
    node TEXT NOT NULL, boot INTEGER NOT NULL, up INTEGER NOT NULL,
    t INTEGER NOT NULL,           -- interval end (node clock, else hub clock)
    dur INTEGER NOT NULL,
    rx INTEGER, tx INTEGER, relay INTEGER, lan_rx INTEGER, lan_tx INTEGER, dup INTEGER,
    lan_supp INTEGER, malformed INTEGER, crc INTEGER, rx_air_ms INTEGER, tx_air_ms INTEGER,
    types TEXT, heap INTEGER, heap_min INTEGER,
    noise_n INTEGER, noise_min REAL, noise_avg REAL, noise_max REAL,
    received INTEGER NOT NULL,
    fl_none INTEGER, fl_known INTEGER, fl_unknown INTEGER,
    UNIQUE (node, boot, up)
);
CREATE INDEX IF NOT EXISTS hs_node_t ON home_stats (node, t);
CREATE INDEX IF NOT EXISTS hs_t ON home_stats (t);
CREATE TABLE IF NOT EXISTS home_hourly (
    node TEXT NOT NULL, hour INTEGER NOT NULL,
    n INTEGER NOT NULL DEFAULT 0, dur INTEGER NOT NULL DEFAULT 0,
    rx INTEGER DEFAULT 0, tx INTEGER DEFAULT 0, relay INTEGER DEFAULT 0, lan_rx INTEGER DEFAULT 0,
    lan_tx INTEGER DEFAULT 0, dup INTEGER DEFAULT 0, lan_supp INTEGER DEFAULT 0,
    malformed INTEGER DEFAULT 0, crc INTEGER DEFAULT 0,
    rx_air_ms INTEGER DEFAULT 0, tx_air_ms INTEGER DEFAULT 0, types TEXT,
    noise_n INTEGER DEFAULT 0, noise_sum REAL DEFAULT 0, noise_min REAL, noise_max REAL,
    heap_min INTEGER,
    fl_none INTEGER DEFAULT 0, fl_known INTEGER DEFAULT 0, fl_unknown INTEGER DEFAULT 0,
    PRIMARY KEY (node, hour)
);
CREATE INDEX IF NOT EXISTS hh_hour ON home_hourly (hour);
CREATE TABLE IF NOT EXISTS mesh_hourly (
    key TEXT NOT NULL, observer TEXT NOT NULL, hour INTEGER NOT NULL,
    adverts INTEGER NOT NULL DEFAULT 0,
    rssi_n INTEGER DEFAULT 0, rssi_sum REAL DEFAULT 0, rssi_min INTEGER, rssi_max INTEGER,
    snr_n INTEGER DEFAULT 0, snr_sum REAL DEFAULT 0, snr_min REAL, snr_max REAL,
    PRIMARY KEY (key, observer, hour)
);
CREATE INDEX IF NOT EXISTS mh_hour ON mesh_hourly (hour);
CREATE TABLE IF NOT EXISTS msg_hourly (
    hour INTEGER NOT NULL, channel TEXT NOT NULL, type TEXT NOT NULL, n INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (hour, channel, type)
);
CREATE TABLE IF NOT EXISTS sender_hourly (
    hour INTEGER NOT NULL, sender TEXT NOT NULL, n INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (hour, sender)
);
CREATE TABLE IF NOT EXISTS node_day (
    day TEXT NOT NULL, key TEXT NOT NULL,   -- local date, YYYY-MM-DD
    PRIMARY KEY (day, key)
);
-- Message-text hide rules added from the UI (homehub.ini spam_text
-- not stored here).
CREATE TABLE IF NOT EXISTS spam_text (
    rule TEXT PRIMARY KEY COLLATE NOCASE,
    added INTEGER NOT NULL
);
-- Sender-name hide rules added from the UI (homehub.ini spam_names are
-- not stored here). Created in place, no schema version bump needed.
CREATE TABLE IF NOT EXISTS spam_names (
    rule TEXT PRIMARY KEY COLLATE NOCASE,
    added INTEGER NOT NULL
);
-- Discord alerts: per-type settings from the UI, open conditions and
-- small bookkeeping values (type '_kv'), and the send log.
CREATE TABLE IF NOT EXISTS alert_settings (
    type TEXT PRIMARY KEY, enabled INTEGER, params TEXT
);
CREATE TABLE IF NOT EXISTS alert_state (
    key TEXT PRIMARY KEY, type TEXT NOT NULL,
    active INTEGER NOT NULL DEFAULT 0, notified INTEGER NOT NULL DEFAULT 0,
    since INTEGER, cleared INTEGER, last_sent INTEGER, deferred TEXT, info TEXT
);
CREATE TABLE IF NOT EXISTS alert_log (
    id INTEGER PRIMARY KEY, t INTEGER NOT NULL, type TEXT NOT NULL, subject TEXT,
    kind TEXT NOT NULL, title TEXT NOT NULL, status TEXT NOT NULL, detail TEXT
);
CREATE INDEX IF NOT EXISTS mn_first ON mesh_nodes (first_seen);
-- Traffic attribution (schema 5): per-key packet counts the home nodes
-- push with `log stats on` (src/home/traffic_proto.h), one row per
-- (home node, hour, kind, payload type, hash byte), kept traffic_days.
-- traffic_parts drops a part that arrives twice (retry, catch-up).
CREATE TABLE IF NOT EXISTS traffic_parts (
    node TEXT NOT NULL, boot INTEGER NOT NULL, up INTEGER NOT NULL, part INTEGER NOT NULL,
    t INTEGER NOT NULL, overflow INTEGER NOT NULL DEFAULT 0,
    dur INTEGER,                  -- interval length, for the rate denominator
    PRIMARY KEY (node, boot, up, part)
);
CREATE INDEX IF NOT EXISTS tp_t ON traffic_parts (t);
CREATE TABLE IF NOT EXISTS traffic_hourly (
    node TEXT NOT NULL, hour INTEGER NOT NULL, kind INTEGER NOT NULL, ptype INTEGER NOT NULL,
    hash INTEGER NOT NULL, n INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (node, hour, kind, ptype, hash)
);
CREATE INDEX IF NOT EXISTS th_hour ON traffic_hourly (hour, kind);
-- ANON_REQ (logins) per sender key prefix (16 hex) and dest hash,
-- from "anon" events; their parts are deduplicated in traffic_parts as
-- part 100 + n.
CREATE TABLE IF NOT EXISTS anon_hourly (
    node TEXT NOT NULL, hour INTEGER NOT NULL, pub TEXT NOT NULL, dest INTEGER NOT NULL,
    n INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (node, hour, pub, dest)
);
CREATE INDEX IF NOT EXISTS ah_hour ON anon_hourly (hour);
-- Channel names a home node reported for a channel hash.
CREATE TABLE IF NOT EXISTS chan_hashes (
    hash INTEGER NOT NULL, name TEXT NOT NULL, last_seen INTEGER NOT NULL,
    PRIMARY KEY (hash, name)
);
-- Coverage-test logs a T-Deck uploads (POST /api/coverage/upload), one
-- row per CSV; points are its rows. lat / lon are NULL without a fix or
-- when the row was within coverage_home_radius_m of a home node.
CREATE TABLE IF NOT EXISTS coverage_logs (
    name TEXT PRIMARY KEY, uploaded_at INTEGER NOT NULL, rows INTEGER NOT NULL,
    stripped INTEGER NOT NULL DEFAULT 0, target_name TEXT
);
CREATE TABLE IF NOT EXISTS coverage_points (
    log TEXT NOT NULL REFERENCES coverage_logs(name) ON DELETE CASCADE,
    time INTEGER, mode TEXT, ok INTEGER NOT NULL, lat REAL, lon REAL,
    rssi REAL, snr REAL, hops INTEGER, path TEXT,
    up_rssi REAL, up_snr REAL, up_hops INTEGER, up_path TEXT, rtt_ms INTEGER
);
CREATE INDEX IF NOT EXISTS cp_log ON coverage_points (log);
-- Antenna / placement changes the user recorded for a home node (schema
-- 8); the Homes tab compares the data before and after each one.
CREATE TABLE IF NOT EXISTS changes (
    id INTEGER PRIMARY KEY,
    home TEXT NOT NULL, t INTEGER NOT NULL, text TEXT NOT NULL,
    created INTEGER NOT NULL, updated INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS changes_home_t ON changes (home, t);
"""
SCHEMA_VERSION = 8

# Traffic attribution kinds (src/home/traffic_proto.h).
TK_SRC, TK_CHAN, TK_ENTRY, TK_RELAY, TK_LAST, TK_ZERO, TK_ADV = 1, 2, 3, 4, 5, 6, 7

# Region scope (schema 4): columns added to tables of an older database.
# route / tcode / scope come from node, chan and dm events of home nodes
# that tag them (src/home/scope_tag.h); fl_* from stats events.
SCOPE_COLUMNS = {
    "sightings": ("route TEXT", "tcode INTEGER", "scope TEXT"),
    "node_seen": ("route TEXT", "tcode INTEGER", "scope TEXT"),
    "node_obs": ("route TEXT", "tcode INTEGER", "scope TEXT"),
    "home_stats": ("fl_none INTEGER", "fl_known INTEGER", "fl_unknown INTEGER"),
    "home_hourly": ("fl_none INTEGER DEFAULT 0", "fl_known INTEGER DEFAULT 0", "fl_unknown INTEGER DEFAULT 0"),
    "traffic_parts": ("dur INTEGER",),
}
# Battery (schema 6): the LiPo reading at the end of each stats interval
# (src/home/battery.h); hourly rollups keep the average and minimum.
BATT_COLUMNS = {
    "home_stats": ("batt_mv INTEGER", "batt_pct INTEGER", "batt_chg TEXT"),
    "home_hourly": ("batt_n INTEGER DEFAULT 0", "batt_sum INTEGER DEFAULT 0", "batt_min INTEGER",
                    "batt_pct_sum INTEGER DEFAULT 0"),
}
BATT_CHARGE = ("unknown", "charging", "discharging", "full")
ROUTES = ("transport_flood", "flood", "direct", "transport_direct")

# MeshCore payload types (src/mesh/packet.h), index = type number.
PAYLOAD_TYPES = ["REQ", "RESPONSE", "TXT_MSG", "ACK", "ADVERT", "GRP_TXT", "GRP_DATA", "ANON_REQ",
                 "PATH", "TRACE", "MULTIPART", "CONTROL", "T12", "T13", "T14", "RAW_CUSTOM"]
STAT_COUNTS = ("rx", "tx", "relay", "lan_rx", "lan_tx", "dup", "lan_supp", "malformed", "crc",
               "rx_air_ms", "tx_air_ms", "fl_none", "fl_known", "fl_unknown")
CLOCK_SET = 1577836800     # 2020-01-01; a node clock below this is unset

# EU 863-870 MHz sub-bands (ERC REC 70-03 annex 1, the EN 300 220 "g"
# bands) with their duty-cycle limit for non-specific SRDs.
EU_BANDS = [
    (863.0, 865.0, 0.1, "863-865 MHz"),
    (865.0, 868.0, 1.0, "865-868 MHz"),
    (868.0, 868.6, 1.0, "g1 868.0-868.6 MHz"),
    (868.7, 869.2, 0.1, "g2 868.7-869.2 MHz"),
    (869.4, 869.65, 10.0, "g3 869.40-869.65 MHz"),
    (869.7, 870.0, 1.0, "g4 869.7-870.0 MHz"),
]


def eu_band(mhz):
    """(label, duty limit %) of the EU sub-band holding `mhz`, or None."""
    for lo, hi, duty, label in EU_BANDS:
        if lo <= mhz <= hi:
            return {"band": label, "duty_pct": duty, "mhz": mhz}
    return None


def _str(v, cap):
    if not isinstance(v, str):
        return None
    return v[:cap]


def _int(v, lo, hi):
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    v = int(v)
    return v if lo <= v <= hi else None


def _num(v):
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v != v:
        return None
    return float(v)


def _hex(v, cap):
    if not isinstance(v, str) or len(v) > cap or len(v) % 2:
        return None
    v = v.lower()
    return v if set(v) <= HEX else None


def seq_of(e):
    """(boot, seq) of a pushed event, or None (firmware before schema 2)."""
    if not isinstance(e, dict):
        return None
    b, q = _int(e.get("boot"), 1, 0xFFFFFFFF), _int(e.get("seq"), 1, 0xFFFFFFFF)
    return (b, q) if b and q else None


def validate_scope(e):
    """route / tcode / scope of a tagged event; all None when the node
    did not tag it (firmware before region tagging) or sent nonsense."""
    route = e.get("route")
    tcode = _int(e.get("tcode"), 0, 0xFFFF)
    scope = _str(e.get("scope"), 30)
    if route not in ROUTES or tcode is None or not scope \
            or any(not (c.isascii() and (c.isalnum() or c in "-_")) for c in scope):
        return {"route": None, "tcode": None, "scope": None}
    return {"route": route, "tcode": tcode, "scope": scope}


def scope_class(scope):
    """none | known | unknown for a stored scope tag (None = untagged)."""
    if scope is None:
        return None
    return scope if scope in ("none", "unknown") else "known"


def validate_node_event(e):
    """Normalised heard-node event ("type":"node"), or None."""
    key = _hex(e.get("key"), 64)
    if not key or len(key) != 64:
        return None
    path = _hex(e.get("path", ""), 128)
    if path is None:
        return None
    lat, lon = _num(e.get("lat")), _num(e.get("lon"))
    # 0,0 (and the rounding noise around it) is what nodes without a GPS
    # fix advertise; storing it would put them in the Gulf of Guinea.
    if lat is None or lon is None or not (-90 <= lat <= 90 and -180 <= lon <= 180) \
            or (abs(lat) < 0.5 and abs(lon) < 0.5):
        lat = lon = None
    via_lan = e.get("via_lan") is True
    rssi = _int(e.get("rssi"), -200, 50)
    snr = _num(e.get("snr"))
    if via_lan or (rssi == 0 and not snr):
        rssi = snr = None     # a LAN copy carries no RF metrics of ours
    eid = _hex(e.get("id"), 8)
    return {
        "key": key, "name": _str(e.get("name"), 64) or "",
        "role": _int(e.get("role"), 0, 255), "adv_ts": _int(e.get("adv_ts"), 0, 0xFFFFFFFF) or 0,
        "sig_valid": 1 if e.get("sig_valid") is True else 0, "via_lan": 1 if via_lan else 0,
        "path": path, "path_hash_size": _int(e.get("path_hash_size"), 1, 4) or 1,
        "lat": lat, "lon": lon, "rssi": rssi, "snr": snr, "hops": _int(e.get("hops"), 0, 255),
        "eid": eid if eid and len(eid) == 8 else None,
        **validate_scope(e),
    }


def validate_stats_event(e):
    """Normalised interval statistics event ("type":"stats"), or None."""
    dur = _int(e.get("dur"), 1, 86400)
    up = _int(e.get("up"), 0, 0xFFFFFFFF)
    if dur is None or up is None:
        return None
    out = {"dur": dur, "up": up, "ts": _int(e.get("ts"), 0, 0xFFFFFFFF) or 0,
           "boot": _int(e.get("boot"), 0, 0xFFFFFFFF) or 0,
           "heap": _int(e.get("heap"), 0, 0xFFFFFFFF), "heap_min": _int(e.get("heap_min"), 0, 0xFFFFFFFF)}
    for k in STAT_COUNTS:
        v = e.get(k, 0)
        out[k] = _int(v, 0, 0xFFFFFFFF)
        if out[k] is None:
            return None
    if out["tx_air_ms"] > dur * 1000 + 1000 or out["rx_air_ms"] > dur * 1000 + 1000:
        return None               # more airtime than the interval had
    types = e.get("types")
    if isinstance(types, list) and len(types) == 16 and all(_int(x, 0, 0xFFFF) is not None for x in types):
        out["types"] = [int(x) for x in types]
    else:
        out["types"] = [0] * 16
    n = _int(e.get("noise_n"), 1, 0xFFFFFFFF)
    vals = [_num(e.get(k)) for k in ("noise_min", "noise_avg", "noise_max")]
    if n and all(v is not None and -200 <= v <= 0 for v in vals) and vals[0] <= vals[1] <= vals[2]:
        out["noise_n"], out["noise_min"], out["noise_avg"], out["noise_max"] = n, vals[0], vals[1], vals[2]
    else:
        out["noise_n"] = 0
        out["noise_min"] = out["noise_avg"] = out["noise_max"] = None
    mv, bp, chg = _int(e.get("batt_mv"), 2500, 5000), _int(e.get("batt_pct"), 0, 100), e.get("batt_chg")
    if mv is not None and bp is not None:
        out["batt_mv"], out["batt_pct"] = mv, bp
        out["batt_chg"] = chg if chg in BATT_CHARGE else "unknown"
    else:
        out["batt_mv"] = out["batt_pct"] = out["batt_chg"] = None
    return out


def validate_traffic_event(e):
    """Normalised traffic attribution event ("type":"traffic"), or None."""
    dur = _int(e.get("dur"), 1, 86400)
    up = _int(e.get("up"), 0, 0xFFFFFFFF)
    part = _int(e.get("part"), 0, 255)
    parts = _int(e.get("parts"), 1, 255)
    rows = e.get("rows")
    if dur is None or up is None or part is None or parts is None or part >= parts \
            or not isinstance(rows, list) or len(rows) > 64:
        return None
    out_rows = []
    for r in rows:
        if not isinstance(r, list) or len(r) != 3:
            return None
        k, h, n = _int(r[0], 0, 255), _int(r[1], 0, 255), _int(r[2], 0, 0xFFFF)
        if k is None or h is None or n is None or not TK_SRC <= k >> 4 <= TK_ADV:
            return None
        out_rows.append((k >> 4, k & 15, h, n))
    chans = {}
    if isinstance(e.get("chans"), dict):
        for hh, name in list(e["chans"].items())[:16]:
            hh = _hex(hh, 2)
            name = _str(name, 32)
            if hh and len(hh) == 2 and name:
                chans[int(hh, 16)] = name
    return {"dur": dur, "up": up, "part": part, "parts": parts, "rows": out_rows, "chans": chans,
            "overflow": _int(e.get("overflow"), 0, 0xFFFF) or 0,
            "ts": _int(e.get("ts"), 0, 0xFFFFFFFF) or 0, "boot": _int(e.get("boot"), 0, 0xFFFFFFFF) or 0}


ANON_PART = 100     # traffic_parts.part offset for anon events
RETRY_PER_HOUR = 10  # ANON_REQ from one sender to one target above this: likely retrying


# Planned WiFi-off (firmware `power wifi`): how long a node may stay silent
# after announcing it. A night window sends its remaining length (max_s);
# the battery and manual policies have no end, so they get PLANNED_OPEN_SECS.
# PLANNED_GRACE_SECS is added either way (rejoin, NTP, first push).
PLANNED_OPEN_SECS = 24 * 3600
PLANNED_GRACE_SECS = 30 * 60
WIFI_REASONS = ("manual", "auto", "night")


def validate_wifi_event(e):
    """Normalised planned WiFi-off event ("type":"wifi"), or None."""
    if e.get("state") not in ("off", "on"):
        return None
    reason = e.get("reason")
    max_s = _int(e.get("max_s"), 0, 7 * 86400)
    if max_s is None:
        return None
    return {"state": e["state"], "reason": reason if reason in WIFI_REASONS else "",
            "max_s": max_s}


def planned_silence(info, now, last=None):
    """The planned WiFi-off a node announced and is still inside, or None.

    `info` is the stored wifi event (with "at", when it arrived), `last`
    the last time the node was heard from: anything heard after the
    announcement means WiFi is back, whatever the node said before."""
    if not isinstance(info, dict) or info.get("state") != "off" or not isinstance(info.get("at"), int):
        return None
    at = info["at"]
    if last is not None and last > at + 60:
        return None
    until = at + (info.get("max_s") or PLANNED_OPEN_SECS) + PLANNED_GRACE_SECS
    if now > until:
        return None
    return {"reason": info.get("reason") or "", "since": at, "until": until}


def validate_anon_event(e):
    """Normalised anonymous-request event ("type":"anon"), or None."""
    dur = _int(e.get("dur"), 1, 86400)
    up = _int(e.get("up"), 0, 0xFFFFFFFF)
    part = _int(e.get("part"), 0, 100)
    parts = _int(e.get("parts"), 1, 100)
    rows = e.get("rows")
    if dur is None or up is None or part is None or parts is None or part >= parts \
            or not isinstance(rows, list) or len(rows) > 32:
        return None
    out = []
    for r in rows:
        if not isinstance(r, list) or len(r) != 3:
            return None
        pub, dest, n = _hex(r[0], 64), _hex(r[1], 2), _int(r[2], 0, 0xFFFF)
        if not pub or len(pub) < 16 or not dest or len(dest) != 2 or n is None:
            return None
        out.append((pub[:16], int(dest, 16), n))
    return {"dur": dur, "up": up, "part": part, "rows": out, "overflow": _int(e.get("overflow"), 0, 0xFFFF) or 0,
            "ts": _int(e.get("ts"), 0, 0xFFFFFFFF) or 0, "boot": _int(e.get("boot"), 0, 0xFFFFFFFF) or 0}


def validate_event(e):
    """Returns a normalised event dict, or None when `e` is not one the node
    could have sent (lanapi::encodeEvent). Node events are validated by
    validate_node_event."""
    if not isinstance(e, dict):
        return None
    t = e.get("type")
    eid = _str(e.get("id"), 8)
    text = _str(e.get("text"), 4 * MAX_TEXT)
    if t not in ("chan", "dm") or not eid or len(eid) != 8 or text is None:
        return None
    try:
        int(eid, 16)
    except ValueError:
        return None
    out = {
        "type": t, "eid": eid.lower(), "text": text,
        "sender": _str(e.get("from"), 64) or "",
        "ts": _int(e.get("ts"), 0, 0xFFFFFFFF),
        "rssi": _int(e.get("rssi"), -200, 50),
        "snr": float(e["snr"]) if isinstance(e.get("snr"), (int, float)) and not isinstance(e.get("snr"), bool) else None,
        "hops": _int(e.get("hops"), 0, 255),
        "node": _str(e.get("node"), 64) or "",
        "channel": None, "ident": None, "peer_key": None,
        **validate_scope(e),
    }
    if t == "chan":
        out["channel"] = _str(e.get("channel"), 64)
        if not out["channel"]:
            return None
    else:
        out["ident"] = _str(e.get("to"), 64)
        pk = _str(e.get("from_key"), 64) or ""
        if not out["ident"] or any(c not in "0123456789abcdefABCDEF" for c in pk):
            return None
        out["peer_key"] = pk.lower()
    return out


class Store:
    def __init__(self, path):
        d = os.path.dirname(path)
        if d:
            os.makedirs(d, exist_ok=True)
        self.db = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.lock = threading.Lock()
        self.backup_path = None
        # traffic_unique() results per closed hour, see there.
        self.uniq_memo, self.uniq_seq, self.memo_lock = {}, 0, threading.Lock()
        with self.lock:
            self.db.execute("PRAGMA journal_mode=WAL")
            self.db.execute("PRAGMA foreign_keys=ON")
            old = self.db.execute("PRAGMA user_version").fetchone()[0]
            has_data = self.db.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='events'").fetchone()
            if has_data and old < SCHEMA_VERSION:
                self.backup_path = self._backup(path, old)
            # Every table is CREATE IF NOT EXISTS, so an older database
            # gains the new tables in place and keeps its rows.
            self.db.executescript(SCHEMA)
            self._add_columns()
            if has_data and old < 3:
                self._backfill_stats()
            self.db.execute("PRAGMA user_version=%d" % SCHEMA_VERSION)
            # Rowids of chan events a text rule matches; rebuilt after a
            # restart or rule change (spam_text_sync). Connection-local.
            self.db.execute("CREATE TEMP TABLE IF NOT EXISTS spam_hit (ev INTEGER PRIMARY KEY)")
            self._hit_sig, self._hit_upto = None, 0
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass

    def _backup(self, path, old):
        """Copies the database next to itself before a schema upgrade
        (sqlite online backup, so the copy is consistent). Mode 0600."""
        dest = "%s.v%d-%s.bak" % (path, old, time.strftime("%Y%m%d-%H%M%S"))
        fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
        out = sqlite3.connect(dest)
        try:
            self.db.backup(out)
        finally:
            out.close()
        os.chmod(dest, 0o600)
        sys.stderr.write("homehub: backed up schema %d database to %s\n" % (old, dest))
        return dest

    def _add_columns(self):
        """Adds the SCOPE_COLUMNS a table created by an older schema lacks.
        Existing rows get NULL (untagged / no battery reading)."""
        for table, cols in list(SCOPE_COLUMNS.items()) + list(BATT_COLUMNS.items()):
            have = {r[1] for r in self.db.execute("PRAGMA table_info(%s)" % table)}
            for col in cols:
                if col.split()[0] not in have:
                    self.db.execute("ALTER TABLE %s ADD COLUMN %s" % (table, col))

    def _backfill_stats(self):
        """Fills the schema-3 rollups from rows an older database already
        has (messages and heard-node observations)."""
        c = self.db
        c.execute("BEGIN IMMEDIATE")
        try:
            c.execute("INSERT OR IGNORE INTO msg_hourly (hour,channel,type,n)"
                      " SELECT received/3600*3600, COALESCE(channel,''), type, COUNT(*) FROM events"
                      " WHERE type IN ('chan','dm') GROUP BY 1,2,3")
            c.execute("INSERT OR IGNORE INTO sender_hourly (hour,sender,n)"
                      " SELECT received/3600*3600, RTRIM(sender, ' ' || char(9,10,13)), COUNT(*) FROM events"
                      " WHERE type IN ('chan','dm') AND RTRIM(sender, ' ' || char(9,10,13)) != '' GROUP BY 1,2")
            c.execute("INSERT OR IGNORE INTO mesh_hourly (key,observer,hour,adverts,rssi_n,rssi_sum,rssi_min,"
                      " rssi_max,snr_n,snr_sum,snr_min,snr_max)"
                      " SELECT key, observer, received/3600*3600, COUNT(*), COUNT(rssi), COALESCE(SUM(rssi),0),"
                      " MIN(rssi), MAX(rssi), COUNT(snr), COALESCE(SUM(snr),0), MIN(snr), MAX(snr)"
                      " FROM node_obs GROUP BY 1,2,3")
            c.execute("INSERT OR IGNORE INTO node_day (day,key)"
                      " SELECT DISTINCT date(received,'unixepoch','localtime'), key FROM node_obs")
            c.execute("COMMIT")
        except Exception:
            c.execute("ROLLBACK")
            raise

    def version(self):
        """Changes on the connection so far (inserts, updates, deletes).
        Every write goes through self.db, so an unchanged value means
        nothing was written."""
        return self.db.total_changes

    def q(self, sql, args=()):
        with self.lock:
            return [dict(r) for r in self.db.execute(sql, args).fetchall()]

    def spam_rules(self, cfg, kind="name"):
        """Effective hide rules of `kind` (name | text):
        [{rule, kind, source: config|ui, added}], homehub.ini first, then
        UI rules not already covered."""
        conf, table = (cfg.spam_names, "spam_names") if kind == "name" else (cfg.spam_text, "spam_text")
        out = [{"rule": r, "kind": kind, "source": "config", "added": None} for r in conf]
        seen = {_fold(r) for r in conf}
        for row in self.q("SELECT rule, added FROM %s ORDER BY added, rule" % table):
            if _fold(row["rule"]) not in seen:
                seen.add(_fold(row["rule"]))
                out.append({"rule": row["rule"], "kind": kind, "source": "ui", "added": row["added"]})
        return out[:SPAM_RULES_MAX]

    def spam_text_sync(self, rules):
        """Brings temp.spam_hit up to date for text `rules`: a full rescan
        when the rules changed, otherwise only chan events newer than the
        last scan (events are append-only; prune only deletes)."""
        regs = [text_rule_regex(r) for r in rules]
        sig = tuple(sorted(_fold(r) for r in rules))
        with self.lock:
            if sig != self._hit_sig:
                self.db.execute("DELETE FROM temp.spam_hit")
                self._hit_sig, self._hit_upto = sig, 0
            if not regs:
                return
            cur = self.db.execute("SELECT rowid, text FROM events WHERE type='chan' AND rowid > ? ORDER BY rowid",
                                  (self._hit_upto,))
            hits, last = [], self._hit_upto
            for rid, text in cur:
                last = rid
                f = fold_text(text)
                if any(rg.search(f) for rg in regs):
                    hits.append((rid,))
            self.db.executemany("INSERT OR IGNORE INTO temp.spam_hit (ev) VALUES (?)", hits)
            self._hit_upto = last

    def spam_filter(self, cfg):
        """(expression, args) hiding chan events by every active rule."""
        texts = [r["rule"] for r in self.spam_rules(cfg, "text")]
        self.spam_text_sync(texts)
        return spam_sql([r["rule"] for r in self.spam_rules(cfg, "name")], bool(texts))

    def spam_preview(self, kind, rule):
        """Chan events one rule would hide: (count, up to 5 senders)."""
        if kind == "name":
            expr, args = spam_sql([rule])
            rows = self.q("SELECT e.sender FROM events e WHERE " + expr, args)
        else:
            rg = text_rule_regex(rule)
            rows = [r for r in self.q("SELECT sender, text FROM events WHERE type='chan'")
                    if rg.search(fold_text(r["text"]))]
        senders = []
        for r in rows:
            n = (r["sender"] or "").strip()
            if n and n not in senders and len(senders) < 5:
                senders.append(n)
        return len(rows), senders

    def ingest(self, node, items, reported_name="", track=True, source="push"):
        """Stores one batch atomically. Returns (stored, dup, rejected).
        track: follow the seq numbers (a pushed batch); catch-up pages are
        ingested with track=False."""
        now = int(time.time())
        stored = dup = rejected = 0
        with self.lock:
            c = self.db
            c.execute("BEGIN IMMEDIATE")
            try:
                if track:
                    self._track(c, node, [seq_of(x) for x in items], now)
                for raw in items:
                    if isinstance(raw, dict) and raw.get("type") == "mbox":
                        # "DM stored while you are away" (count only). The
                        # mailbox alert reads the count from GET /status, so
                        # the push is acknowledged and not stored.
                        if isinstance(raw.get("n"), int) and not isinstance(raw.get("n"), bool):
                            dup += 1
                        else:
                            rejected += 1
                        continue
                    if isinstance(raw, dict) and raw.get("type") == "wifi":
                        # Planned WiFi-off: the node says it is about to
                        # go silent on purpose, or that it is back.
                        we = validate_wifi_event(raw)
                        if not we:
                            rejected += 1
                        else:
                            we["at"] = now
                            c.execute("INSERT INTO alert_state (key, type, info) VALUES (?, '_kv', ?)"
                                      " ON CONFLICT(key) DO UPDATE SET info=excluded.info",
                                      ("kv:wifi:" + node, json.dumps(we)))
                            stored += 1
                        continue
                    if isinstance(raw, dict) and raw.get("type") == "anon":
                        ae = validate_anon_event(raw)
                        if not ae:
                            rejected += 1
                        elif self._anon(c, node, ae, now):
                            stored += 1
                        else:
                            dup += 1
                        continue
                    if isinstance(raw, dict) and raw.get("type") == "traffic":
                        te = validate_traffic_event(raw)
                        if not te:
                            rejected += 1
                        elif self._traffic_new(c, node, te, now):
                            stored += 1
                        else:
                            dup += 1
                        continue
                    if isinstance(raw, dict) and raw.get("type") == "stats":
                        se = validate_stats_event(raw)
                        if not se:
                            rejected += 1
                        elif self._home_stats(c, node, se, now):
                            stored += 1
                        else:
                            dup += 1
                        continue
                    if isinstance(raw, dict) and raw.get("type") == "node":
                        ne = validate_node_event(raw)
                        if not ne:
                            rejected += 1
                        elif self._node_obs(c, node, ne, now, source):
                            stored += 1
                        else:
                            dup += 1
                        continue
                    e = validate_event(raw)
                    if not e:
                        rejected += 1
                        continue
                    cur = c.execute(
                        "INSERT OR IGNORE INTO events (eid,type,channel,ident,peer_key,sender,text,ts,received)"
                        " VALUES (?,?,?,?,?,?,?,?,?)",
                        (e["eid"], e["type"], e["channel"], e["ident"], e["peer_key"], e["sender"],
                         e["text"], e["ts"], now))
                    if cur.rowcount:
                        stored += 1
                        ev = cur.lastrowid
                        self._agg_msg(c, e, now)
                    else:
                        dup += 1
                        ev = c.execute("SELECT rowid FROM events WHERE type=? AND eid=?",
                                       (e["type"], e["eid"])).fetchone()[0]
                    c.execute("INSERT OR IGNORE INTO sightings (ev,node,rssi,snr,hops,received,route,tcode,scope)"
                              " VALUES (?,?,?,?,?,?,?,?,?)", (ev, node, e["rssi"], e["snr"], e["hops"], now,
                                                             e["route"], e["tcode"], e["scope"]))
                c.execute(
                    "INSERT INTO node_stats (node,reported_name,last_post,posts,events,dups,rejected)"
                    " VALUES (?,?,?,1,?,?,?) ON CONFLICT(node) DO UPDATE SET"
                    " reported_name=excluded.reported_name, last_post=excluded.last_post,"
                    " posts=posts+1, events=events+excluded.events, dups=dups+excluded.dups,"
                    " rejected=rejected+excluded.rejected",
                    (node, reported_name, now, stored, dup, rejected))
                c.execute("COMMIT")
            except Exception:
                c.execute("ROLLBACK")
                raise
        return stored, dup, rejected

    # -- statistics rollups (written inside the ingest transaction)

    @staticmethod
    def _agg_msg(c, e, now):
        hour = now // 3600 * 3600
        c.execute("INSERT INTO msg_hourly (hour,channel,type,n) VALUES (?,?,?,1)"
                  " ON CONFLICT(hour,channel,type) DO UPDATE SET n=n+1",
                  (hour, e.get("channel") or "", e["type"]))
        if (e.get("sender") or "").strip():
            c.execute("INSERT INTO sender_hourly (hour,sender,n) VALUES (?,?,1)"
                      " ON CONFLICT(hour,sender) DO UPDATE SET n=n+1", (hour, e["sender"].rstrip()))

    @staticmethod
    def _agg_node(c, observer, e, seen_at):
        hour = seen_at // 3600 * 3600
        r, s = e.get("rssi"), e.get("snr")
        c.execute(
            "INSERT INTO mesh_hourly (key,observer,hour,adverts,rssi_n,rssi_sum,rssi_min,rssi_max,"
            " snr_n,snr_sum,snr_min,snr_max) VALUES (?,?,?,1,?,?,?,?,?,?,?,?)"
            " ON CONFLICT(key,observer,hour) DO UPDATE SET adverts=adverts+1,"
            " rssi_n=rssi_n+excluded.rssi_n, rssi_sum=rssi_sum+excluded.rssi_sum,"
            " rssi_min=MIN(COALESCE(rssi_min,excluded.rssi_min),COALESCE(excluded.rssi_min,rssi_min)),"
            " rssi_max=MAX(COALESCE(rssi_max,excluded.rssi_max),COALESCE(excluded.rssi_max,rssi_max)),"
            " snr_n=snr_n+excluded.snr_n, snr_sum=snr_sum+excluded.snr_sum,"
            " snr_min=MIN(COALESCE(snr_min,excluded.snr_min),COALESCE(excluded.snr_min,snr_min)),"
            " snr_max=MAX(COALESCE(snr_max,excluded.snr_max),COALESCE(excluded.snr_max,snr_max))",
            (e["key"], observer, hour, 1 if r is not None else 0, r or 0, r, r,
             1 if s is not None else 0, s or 0, s, s))
        c.execute("INSERT OR IGNORE INTO node_day (day,key) VALUES (?,?)",
                  (time.strftime("%Y-%m-%d", time.localtime(seen_at)), e["key"]))

    @staticmethod
    def _home_stats(c, node, e, now):
        """Stores one interval and adds it to home_hourly. False for a
        duplicate (same node, boot and uptime: a retry or a catch-up)."""
        t = e["ts"] if e["ts"] >= CLOCK_SET else now
        cur = c.execute(
            "INSERT OR IGNORE INTO home_stats (node,boot,up,t,dur," + ",".join(STAT_COUNTS) +
            ",types,heap,heap_min,noise_n,noise_min,noise_avg,noise_max,received,batt_mv,batt_pct,batt_chg)"
            " VALUES (" + ",".join("?" * (5 + len(STAT_COUNTS) + 11)) + ")",
            (node, e["boot"], e["up"], t, e["dur"]) + tuple(e[k] for k in STAT_COUNTS) +
            (json.dumps(e["types"]), e["heap"], e["heap_min"], e["noise_n"], e["noise_min"],
             e["noise_avg"], e["noise_max"], now, e.get("batt_mv"), e.get("batt_pct"), e.get("batt_chg")))
        if not cur.rowcount:
            return False
        hour = (t - e["dur"] // 2) // 3600 * 3600      # hour holding the interval's middle
        row = c.execute("SELECT types FROM home_hourly WHERE node=? AND hour=?", (node, hour)).fetchone()
        types = e["types"]
        if row and row[0]:
            try:
                types = [a + b for a, b in zip(json.loads(row[0]), types)]
            except (ValueError, TypeError):
                pass
        nsum = (e["noise_avg"] or 0) * e["noise_n"]
        sets = ", ".join("%s=%s+excluded.%s" % (k, k, k) for k in STAT_COUNTS)
        c.execute(
            "INSERT INTO home_hourly (node,hour,n,dur," + ",".join(STAT_COUNTS) +
            ",types,noise_n,noise_sum,noise_min,noise_max,heap_min,batt_n,batt_sum,batt_min,batt_pct_sum)"
            " VALUES (?,?,1,?," + ",".join("?" * len(STAT_COUNTS)) + ",?,?,?,?,?,?,?,?,?,?)"
            " ON CONFLICT(node,hour) DO UPDATE SET n=n+1, dur=dur+excluded.dur, " + sets +
            ", types=excluded.types, noise_n=noise_n+excluded.noise_n, noise_sum=noise_sum+excluded.noise_sum,"
            " noise_min=MIN(COALESCE(noise_min,excluded.noise_min),COALESCE(excluded.noise_min,noise_min)),"
            " noise_max=MAX(COALESCE(noise_max,excluded.noise_max),COALESCE(excluded.noise_max,noise_max)),"
            " heap_min=MIN(COALESCE(heap_min,excluded.heap_min),COALESCE(excluded.heap_min,heap_min)),"
            " batt_n=COALESCE(batt_n,0)+excluded.batt_n, batt_sum=COALESCE(batt_sum,0)+excluded.batt_sum,"
            " batt_pct_sum=COALESCE(batt_pct_sum,0)+excluded.batt_pct_sum,"
            " batt_min=MIN(COALESCE(batt_min,excluded.batt_min),COALESCE(excluded.batt_min,batt_min))",
            (node, hour, e["dur"]) + tuple(e[k] for k in STAT_COUNTS) +
            (json.dumps(types), e["noise_n"], nsum, e["noise_min"], e["noise_max"], e["heap_min"],
             1 if e.get("batt_mv") else 0, e.get("batt_mv") or 0, e.get("batt_mv"), e.get("batt_pct") or 0))
        return True

    def _traffic_new(self, c, node, e, now):
        """_traffic(), and forgets what traffic_unique() kept for the hour it wrote to."""
        hour = self._traffic(c, node, e, now)
        if hour:
            with self.memo_lock:
                self.uniq_seq += 1
                for m in self.uniq_memo.values():
                    m.pop(hour, None)
        return hour

    @staticmethod
    def _traffic(c, node, e, now):
        """Adds one traffic part to traffic_hourly. Returns the hour it
        was added to, or False for a duplicate."""
        t = e["ts"] if e["ts"] >= CLOCK_SET else now
        cur = c.execute("INSERT OR IGNORE INTO traffic_parts (node,boot,up,part,t,overflow,dur)"
                        " VALUES (?,?,?,?,?,?,?)", (node, e["boot"], e["up"], e["part"], t, e["overflow"], e["dur"]))
        if not cur.rowcount:
            return False
        hour = (t - e["dur"] // 2) // 3600 * 3600      # same hour as the stats interval
        for kind, ptype, h, n in e["rows"]:
            c.execute("INSERT INTO traffic_hourly (node,hour,kind,ptype,hash,n) VALUES (?,?,?,?,?,?)"
                      " ON CONFLICT(node,hour,kind,ptype,hash) DO UPDATE SET n=n+excluded.n",
                      (node, hour, kind, ptype, h, n))
        for h, name in e["chans"].items():
            c.execute("INSERT INTO chan_hashes (hash,name,last_seen) VALUES (?,?,?)"
                      " ON CONFLICT(hash,name) DO UPDATE SET last_seen=excluded.last_seen", (h, name, now))
        return hour

    @staticmethod
    def _anon(c, node, e, now):
        """Adds one anon part to anon_hourly. False for a duplicate."""
        t = e["ts"] if e["ts"] >= CLOCK_SET else now
        cur = c.execute("INSERT OR IGNORE INTO traffic_parts (node,boot,up,part,t,overflow,dur)"
                        " VALUES (?,?,?,?,?,?,?)",
                        (node, e["boot"], e["up"], ANON_PART + e["part"], t, e["overflow"], e["dur"]))
        if not cur.rowcount:
            return False
        hour = (t - e["dur"] // 2) // 3600 * 3600
        for pub, dest, n in e["rows"]:
            c.execute("INSERT INTO anon_hourly (node,hour,pub,dest,n) VALUES (?,?,?,?,?)"
                      " ON CONFLICT(node,hour,pub,dest) DO UPDATE SET n=n+excluded.n", (node, hour, pub, dest, n))
        return True

    # -- heard nodes

    @staticmethod
    def _track(c, node, seqs, now):
        """Advances the node's seq cursor over one pushed batch and marks a
        catch-up wanted when seq jumped (or the node restarted and its
        first event is not seq 1)."""
        seqs = [x for x in seqs if x]
        if not seqs:
            return
        row = c.execute("SELECT boot, last_seq, want_since FROM feed_state WHERE node=?", (node,)).fetchone()
        if not row:
            c.execute("INSERT INTO feed_state (node) VALUES (?)", (node,))
            boot, last, want = None, 0, None
        else:
            boot, last, want = row[0], row[1], row[2]
        gaps = 0
        for b, q in sorted(seqs, key=lambda x: (x[0] != boot, x[1])):
            if b != boot:
                boot, last = b, 0
                want = None
            if q > last + 1:
                gaps += 1
                want = last if want is None else min(want, last)
            last = max(last, q)
        c.execute("UPDATE feed_state SET boot=?, last_seq=?, want_since=?, gaps=gaps+?,"
                  " want_snapshot=CASE WHEN ? THEN 1 ELSE want_snapshot END,"
                  " last_gap=CASE WHEN ? THEN ? ELSE last_gap END WHERE node=?",
                  (boot, last, want, gaps, gaps, gaps, now, node))

    @staticmethod
    def _node_obs(c, observer, e, now, source, seen_at=None):
        """Records one observation. Returns False for a duplicate (same
        observer, node and ADVERT timestamp)."""
        seen_at = seen_at or now
        cur = c.execute(
            "INSERT OR IGNORE INTO node_obs (key,observer,eid,name,adv_ts,rssi,snr,hops,path,via_lan,source,received,"
            "route,tcode,scope) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (e["key"], observer, e.get("eid"), e["name"], e["adv_ts"], e["rssi"], e["snr"], e["hops"],
             e.get("path"), e.get("via_lan", 0), source, seen_at, e.get("route"), e.get("tcode"), e.get("scope")))
        if not cur.rowcount:
            return False
        Store._agg_node(c, observer, e, seen_at)
        # Identity: a newer ADVERT wins, but an unsigned one never replaces
        # a signed identity (the node's own rule, node_table.h).
        m = c.execute("SELECT adv_ts, sig_valid FROM mesh_nodes WHERE key=?", (e["key"],)).fetchone()
        if not m:
            c.execute("INSERT INTO mesh_nodes (key,name,role,lat,lon,adv_ts,sig_valid,first_seen,last_seen)"
                      " VALUES (?,?,?,?,?,?,?,?,?)",
                      (e["key"], e["name"], e["role"], e["lat"], e["lon"], e["adv_ts"], e["sig_valid"],
                       seen_at, seen_at))
        else:
            newer = (e["adv_ts"] or 0) >= (m[0] or 0) and (e["sig_valid"] or not m[1])
            if newer:
                c.execute("UPDATE mesh_nodes SET name=?, role=?, lat=?, lon=?, adv_ts=?, sig_valid=?,"
                          " last_seen=MAX(last_seen, ?) WHERE key=?",
                          (e["name"], e["role"], e["lat"], e["lon"], e["adv_ts"], e["sig_valid"], seen_at, e["key"]))
            else:
                c.execute("UPDATE mesh_nodes SET last_seen=MAX(last_seen, ?) WHERE key=?", (seen_at, e["key"]))
        c.execute(
            "INSERT INTO node_seen (key,observer,first_seen,last_seen,count,last_rssi,last_snr,best_rssi,best_snr,"
            " hops,path,path_hash_size,via_lan,adv_ts,source,route,tcode,scope)"
            " VALUES (?,?,?,?,1,?,?,?,?,?,?,?,?,?,?,?,?,?)"
            " ON CONFLICT(key, observer) DO UPDATE SET count=count+1,"
            " first_seen=MIN(first_seen, excluded.first_seen),"
            " last_rssi=CASE WHEN excluded.last_seen>=last_seen THEN excluded.last_rssi ELSE last_rssi END,"
            " last_snr=CASE WHEN excluded.last_seen>=last_seen THEN excluded.last_snr ELSE last_snr END,"
            " hops=CASE WHEN excluded.last_seen>=last_seen THEN excluded.hops ELSE hops END,"
            " path=CASE WHEN excluded.last_seen>=last_seen THEN excluded.path ELSE path END,"
            " path_hash_size=CASE WHEN excluded.last_seen>=last_seen THEN excluded.path_hash_size ELSE path_hash_size END,"
            " via_lan=CASE WHEN excluded.last_seen>=last_seen THEN excluded.via_lan ELSE via_lan END,"
            " adv_ts=MAX(COALESCE(adv_ts,0), COALESCE(excluded.adv_ts,0)),"
            " source=CASE WHEN excluded.last_seen>=last_seen THEN excluded.source ELSE source END,"
            # A pull (snapshot) carries no scope: keep the last pushed one.
            " route=CASE WHEN excluded.scope IS NOT NULL AND excluded.last_seen>=last_seen"
            "  THEN excluded.route ELSE route END,"
            " tcode=CASE WHEN excluded.scope IS NOT NULL AND excluded.last_seen>=last_seen"
            "  THEN excluded.tcode ELSE tcode END,"
            " scope=CASE WHEN excluded.scope IS NOT NULL AND excluded.last_seen>=last_seen"
            "  THEN excluded.scope ELSE scope END,"
            " best_snr=CASE WHEN excluded.best_rssi IS NOT NULL AND (best_rssi IS NULL OR excluded.best_rssi>best_rssi)"
            "  THEN excluded.best_snr ELSE best_snr END,"
            " best_rssi=CASE WHEN best_rssi IS NULL OR excluded.best_rssi>best_rssi THEN COALESCE(excluded.best_rssi, best_rssi)"
            "  ELSE best_rssi END,"
            " last_seen=MAX(last_seen, excluded.last_seen)",
            (e["key"], observer, seen_at, seen_at, e["rssi"], e["snr"], e["rssi"], e["snr"], e["hops"],
             e.get("path"), e.get("path_hash_size"), e.get("via_lan", 0), e["adv_ts"], source,
             e.get("route"), e.get("tcode"), e.get("scope")))
        return True

    def ingest_snapshot(self, observer, nodes):
        """Merges a GET /nodes snapshot. Only nodes the hub has not already
        recorded at that ADVERT timestamp become observations (source
        "pull"); returns how many did."""
        now = int(time.time())
        added = 0
        with self.lock:
            c = self.db
            c.execute("BEGIN IMMEDIATE")
            try:
                for n in nodes:
                    if not isinstance(n, dict) or n.get("has_key") is not True:
                        continue
                    e = validate_node_event(dict(n, path="", route=None))
                    age = _int(n.get("age_s"), 0, 0xFFFFFFFF)
                    if not e or age is None:
                        continue
                    if self._node_obs(c, observer, e, now, "pull", seen_at=now - age):
                        added += 1
                c.execute("INSERT INTO feed_state (node, last_snapshot, want_snapshot) VALUES (?,?,0)"
                          " ON CONFLICT(node) DO UPDATE SET last_snapshot=excluded.last_snapshot, want_snapshot=0",
                          (observer, now))
                c.execute("COMMIT")
            except Exception:
                c.execute("ROLLBACK")
                raise
        return added

    def feed(self, node):
        r = self.q("SELECT * FROM feed_state WHERE node=?", (node,))
        return r[0] if r else None

    def want_catchup(self, node, snapshot=True):
        """Asks for a catch-up from the current cursor (node reachable
        again, or the periodic pull)."""
        with self.lock:
            self.db.execute("INSERT INTO feed_state (node) VALUES (?) ON CONFLICT(node) DO NOTHING", (node,))
            self.db.execute("UPDATE feed_state SET want_since=COALESCE(want_since, last_seq),"
                            " want_snapshot=CASE WHEN ? THEN 1 ELSE want_snapshot END WHERE node=?",
                            (1 if snapshot else 0, node))

    def catchup_done(self, node, boot, upto, lost, recovered, error=None):
        with self.lock:
            if error:
                self.db.execute("UPDATE feed_state SET last_error=? WHERE node=?", (error, node))
                return
            self.db.execute(
                "UPDATE feed_state SET want_since=NULL, catchups=catchups+1, last_catchup=?, last_error=NULL,"
                " lost=lost+?, recovered=recovered+?,"
                " last_seq=CASE WHEN boot IS ? THEN MAX(last_seq, ?) ELSE ? END, boot=? WHERE node=?",
                (int(time.time()), lost, recovered, boot, upto, upto, boot, node))

    def mesh_nodes(self, days, homes=None):
        """Merged list: every node heard in the last `days`, with one entry
        per observing home node. With `homes` (a list of home node names,
        see parse_homes) only those observers count: nodes none of them
        heard are left out, and last_seen / best_rssi come from their
        entries only."""
        cutoff = int(time.time()) - days * 86400
        nodes = self.q("SELECT * FROM mesh_nodes WHERE last_seen >= ? ORDER BY last_seen DESC", (cutoff,))
        w, wa = homes_sql("observer", homes)
        seen = self.q("SELECT key, observer, first_seen, last_seen, count, last_rssi, last_snr, best_rssi,"
                      " best_snr, hops, path, path_hash_size, via_lan, source, route, tcode, scope"
                      " FROM node_seen WHERE last_seen >= ?" + w,
                      (cutoff,) + wa)
        by = {}
        for s in seen:
            by.setdefault(s["key"], []).append(s)
        out = []
        for n in nodes:
            n["seen"] = sorted(by.get(n["key"], []), key=lambda s: s["observer"])
            if homes is not None:
                if not n["seen"]:
                    continue
                n["last_seen"] = max(s["last_seen"] for s in n["seen"])
            rs = [s["best_rssi"] for s in n["seen"] if s["best_rssi"] is not None]
            n["best_rssi"] = max(rs) if rs else None
            out.append(n)
        if homes is not None:
            out.sort(key=lambda n: -n["last_seen"])
        return out

    def add_outgoing(self, node, eid, ident, channel, peer_key, text):
        now = int(time.time())
        with self.lock:
            cur = self.db.execute(
                "INSERT OR IGNORE INTO events (eid,type,channel,ident,peer_key,sender,text,ts,received)"
                " VALUES (?,?,?,?,?,?,?,?,?)",
                (eid, "out", channel, ident, peer_key, ident, text, now, now))
            if cur.rowcount:
                self.db.execute("INSERT OR IGNORE INTO sightings (ev,node,received) VALUES (?,?,?)",
                                (cur.lastrowid, node, now))

    def prune(self, days, node_days=None, stats_days=365, stats_raw_days=30, traffic_days=14):
        now = int(time.time())
        with self.lock:
            tcut = now - traffic_days * 86400
            self.db.execute("DELETE FROM traffic_hourly WHERE hour < ?", (tcut,))
            with self.memo_lock:
                self.uniq_seq += 1
                self.uniq_memo.clear()
            self.db.execute("DELETE FROM traffic_parts WHERE t < ?", (tcut,))
            self.db.execute("DELETE FROM anon_hourly WHERE hour < ?", (tcut,))
            self.db.execute("DELETE FROM chan_hashes WHERE last_seen < ?", (tcut,))
            # Raw 5-minute intervals are downsampled: home_hourly keeps
            # their sums for stats_days.
            self.db.execute("DELETE FROM home_stats WHERE t < ?", (now - stats_raw_days * 86400,))
            cut = now - stats_days * 86400
            for t in ("home_hourly", "mesh_hourly", "msg_hourly", "sender_hourly"):
                self.db.execute("DELETE FROM %s WHERE hour < ?" % t, (cut,))
            self.db.execute("DELETE FROM node_day WHERE day < ?",
                            (time.strftime("%Y-%m-%d", time.localtime(cut)),))
        if node_days is not None:
            with self.lock:
                self.db.execute("DELETE FROM node_obs WHERE received < ?",
                                (int(time.time()) - node_days * 86400,))
        cutoff = int(time.time()) - days * 86400
        with self.lock:
            self.db.execute("DELETE FROM events WHERE received < ?", (cutoff,))
            self.db.execute("DELETE FROM node_seen WHERE last_seen < ?", (cutoff,))
            self.db.execute("DELETE FROM mesh_nodes WHERE last_seen < ?", (cutoff,))
            self.db.execute("DELETE FROM sessions WHERE created < ?", (int(time.time()) - SESSION_TTL,))

    # Sessions: only a hash of the cookie value is stored.
    def new_session(self):
        sid = secrets.token_urlsafe(32)
        csrf = secrets.token_urlsafe(16)
        with self.lock:
            self.db.execute("INSERT INTO sessions VALUES (?,?,?)",
                            (hashlib.sha256(sid.encode()).hexdigest(), int(time.time()), csrf))
        return sid, csrf

    def session(self, sid):
        if not sid:
            return None
        rows = self.q("SELECT created, csrf FROM sessions WHERE sid_hash=?",
                      (hashlib.sha256(sid.encode()).hexdigest(),))
        if not rows or rows[0]["created"] < time.time() - SESSION_TTL:
            return None
        return rows[0]

    def end_session(self, sid):
        with self.lock:
            self.db.execute("DELETE FROM sessions WHERE sid_hash=?",
                            (hashlib.sha256(sid.encode()).hexdigest(),))


def parse_homes(raw, names):
    """The `homes=` query value (comma-separated home node names) as the
    sorted list of configured home nodes a view is restricted to, or None
    for all of them: absent, empty, naming every node, or naming no
    configured node (so a stale filter never blanks every page)."""
    if not raw:
        return None
    want = {x.strip() for x in str(raw).split(",") if x.strip()}
    names = list(names)
    sel = sorted(n for n in names if n in want)
    if not sel or len(sel) == len(names):
        return None
    return sel


def homes_sql(col, homes):
    """(" AND col IN (?,..)", args) restricting `col` to `homes`, or an
    empty clause when homes is None (all home nodes)."""
    if homes is None:
        return "", ()
    return " AND %s IN (%s)" % (col, ",".join("?" * len(homes))), tuple(homes)


def homes_event_sql(homes, alias="e"):
    """Clause keeping events at least one of `homes` heard (or sent)."""
    if homes is None:
        return "", ()
    return (" AND EXISTS (SELECT 1 FROM sightings s_h WHERE s_h.ev = %s.rowid AND s_h.node IN (%s))"
            % (alias, ",".join("?" * len(homes))), tuple(homes))


# ---------------------------------------------------------------------------
# Talking to nodes

def node_request(node, method, path, body=None, timeout=8, cap=4096):
    """Calls the node's send API. Returns (http status or 0, parsed json)."""
    if not node.api_url:
        return 0, {"error": "no api_url configured for this node"}
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(node.api_url + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + node.api_token)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read(cap) or b"{}")
    except urllib.error.HTTPError as e:
        try:
            j = json.loads(e.read(4096) or b"{}")
        except ValueError:
            j = {}
        if "error" not in j:
            j["error"] = "http %d" % e.code
        return e.code, j
    except (urllib.error.URLError, OSError, ValueError) as e:
        return 0, {"error": "unreachable: %s" % getattr(e, "reason", e)}


def catch_up(store, node, since=None):
    """GET /events?since=<seq> until the node has nothing newer; stores
    what the hub missed. Returns (recovered, lost) or raises OSError."""
    st = store.feed(node.name) or {}
    since = st.get("want_since") if since is None else since
    since = since if since is not None else st.get("last_seq", 0)
    boot = st.get("boot")
    recovered = lost = 0
    upto = since
    first_page = True
    for _ in range(PULL_PAGES):
        code, j = node_request(node, "GET", "/events?since=%d" % since, timeout=8, cap=16384)
        if code != 200 or not isinstance(j, dict) or not isinstance(j.get("events"), list):
            raise OSError((j or {}).get("error", "http %d" % code) if isinstance(j, dict) else "bad reply")
        jb = _int(j.get("boot"), 0, 0xFFFFFFFF)
        if first_page and jb and jb != boot:
            # The node restarted since the hub last heard from it: its
            # seq numbers start again at 1, take everything it has.
            if since != 0:
                boot, since = jb, 0
                continue
            boot = jb
        first = _int(j.get("first_seq"), 0, 0xFFFFFFFF) or 1
        if first_page and since + 1 < first:
            lost += first - since - 1
        first_page = False
        evs = j["events"]
        stored, _, _ = store.ingest(node.name, evs, track=False, source="pull")
        recovered += stored
        seqs = [q for b, q in filter(None, (seq_of(e) for e in evs))]
        if seqs:
            since = max(seqs)
        upto = max(upto, since)
        if not j.get("more") or not seqs:
            # Nothing left: the cursor may move to the node's newest seq,
            # past seqs that were used up without an event being kept.
            upto = max(upto, _int(j.get("last_seq"), 0, 0xFFFFFFFF) or 0)
            break
    # Seqs the node produced but never kept (deferred node events) are not
    # counted as lost here; the snapshot covers them.
    store.catchup_done(node.name, boot, upto, lost, recovered)
    return recovered, lost


def snapshot(store, node):
    """Pages through GET /nodes and merges it. Returns observations added."""
    nodes, offset = [], 0
    for _ in range(PULL_PAGES):
        code, j = node_request(node, "GET", "/nodes?offset=%d&limit=16" % offset, timeout=8, cap=16384)
        if code != 200 or not isinstance(j, dict) or not isinstance(j.get("nodes"), list):
            raise OSError((j or {}).get("error", "http %d" % code) if isinstance(j, dict) else "bad reply")
        nodes += j["nodes"]
        offset += len(j["nodes"])
        if not j["nodes"] or offset >= (_int(j.get("total"), 0, 100000) or 0):
            break
    return store.ingest_snapshot(node.name, nodes)


class StatusPoller(threading.Thread):
    """Polls GET /status on every node with an api_url, and pulls missed
    events and the node table when a gap was seen, when a node became
    reachable again, and every pull_minutes."""
    daemon = True

    def __init__(self, cfg, store=None):
        super().__init__(name="status-poll")
        self.cfg = cfg
        self.store = store
        self.results = {}
        self.last_pull = {}
        self.wake = threading.Event()

    def poll_once(self):
        now = time.time()
        for n in self.cfg.nodes.values():
            if not n.api_url:
                continue
            code, j = node_request(n, "GET", "/status", timeout=5)
            was = self.results.get(n.name)
            self.results[n.name] = {"code": code, "body": j, "at": int(now)}
            if not self.store or code != 200:
                continue
            if was is not None and was["code"] != 200:
                self.store.want_catchup(n.name)          # back after an outage
            if now - self.last_pull.get(n.name, 0) >= self.cfg.pull_minutes * 60:
                self.store.want_catchup(n.name)
            self.pull(n)

    def pull(self, n):
        st = self.store.feed(n.name)
        if not st or (st["want_since"] is None and not st["want_snapshot"]):
            return
        # Independent steps: firmware without GET /events (404) can still
        # serve GET /nodes, and the other way round.
        self.last_pull[n.name] = time.time()
        if st["want_since"] is not None:
            try:
                catch_up(self.store, n)
            except OSError as e:
                self.store.catchup_done(n.name, None, 0, 0, 0, error="events: " + str(e)[:200])
        if self.store.feed(n.name)["want_snapshot"]:
            try:
                snapshot(self.store, n)
            except OSError as e:
                self.store.catchup_done(n.name, None, 0, 0, 0, error="nodes: " + str(e)[:200])

    def run(self):
        while True:
            try:
                self.poll_once()
            except Exception as e:  # keep polling whatever one node sent
                sys.stderr.write("poll: %s\n" % e)
            self.wake.wait(STATUS_POLL_S)
            self.wake.clear()



# ---------------------------------------------------------------------------
# Statistics queries (rollup tables only, plus home_stats for short spans)

def _local_day(t):
    return time.strftime("%Y-%m-%d", time.localtime(t))


def _days_list(days, now):
    """Local dates of the last `days` days, oldest first."""
    return [_local_day(now - i * 86400) for i in range(days - 1, -1, -1)]


def _duty(tx_ms, dur_s):
    return round(100.0 * tx_ms / (dur_s * 1000), 3) if dur_s else None


def stats_overview(store, cfg, days, now=None, homes=None):
    """Hub-wide statistics for the Stats tab. With `homes` everything is
    limited to what those home nodes heard; message and active-node counts
    then come from the stored messages and per-observer rollups instead of
    the hub-wide ones, so they only reach back as far as those are kept."""
    now = int(now or time.time())
    hf = homes
    since = (now - days * 86400) // 3600 * 3600
    day_keys = _days_list(days, now)
    idx = {d: i for i, d in enumerate(day_keys)}

    # Home nodes: per-day sums, last 24 h duty and the busiest hour.
    homes = {}
    types = [0] * 16
    rx_heat = [[0] * 24 for _ in range(7)]
    w, wa = homes_sql("node", hf)
    for r in store.q("SELECT * FROM home_hourly WHERE hour >= ?" + w + " ORDER BY hour", (since,) + wa):
        h = homes.setdefault(r["node"], {
            "node": r["node"], "days": [dict(day=d, rx=0, tx=0, relay=0, lan_rx=0, lan_tx=0, dup=0, crc=0,
                                             malformed=0, rx_air_ms=0, tx_air_ms=0, dur=0, noise_n=0,
                                             fl_none=0, fl_known=0, fl_unknown=0,
                                             noise_sum=0.0, noise_min=None, noise_max=None)
                                        for d in day_keys],
            "duty_24h": None, "tx_ms_24h": 0, "dur_24h": 0, "worst_hour": None})
        d = idx.get(_local_day(r["hour"]))
        if d is not None:
            row = h["days"][d]
            for k in STAT_COUNTS + ("dur", "noise_n"):
                if k in row:
                    row[k] += r[k] or 0
            row["noise_sum"] += r["noise_sum"] or 0
            for k, f in (("noise_min", min), ("noise_max", max)):
                if r[k] is not None:
                    row[k] = r[k] if row[k] is None else f(row[k], r[k])
        if r["hour"] >= now - 86400:
            h["tx_ms_24h"] += r["tx_air_ms"] or 0
            h["dur_24h"] += r["dur"] or 0
        duty = _duty(r["tx_air_ms"] or 0, r["dur"])
        if duty is not None and (h["worst_hour"] is None or duty > h["worst_hour"]["duty"]):
            h["worst_hour"] = {"hour": r["hour"], "duty": duty}
        try:
            for i, v in enumerate(json.loads(r["types"] or "[]")[:16]):
                types[i] += int(v)
        except (ValueError, TypeError):
            pass
        lt = time.localtime(r["hour"])
        rx_heat[lt.tm_wday][lt.tm_hour] += r["rx"] or 0
    for h in homes.values():
        h["duty_24h"] = _duty(h.pop("tx_ms_24h"), h.pop("dur_24h"))
        for row in h["days"]:
            row["duty"] = _duty(row["tx_air_ms"], row["dur"])
            row["noise_avg"] = round(row["noise_sum"] / row["noise_n"], 1) if row["noise_n"] else None
            del row["noise_sum"]

    # Messages: per day per channel (DMs as one series) and the heatmap.
    chans = {}
    msg_heat = [[0] * 24 for _ in range(7)]
    if hf is None:
        msg_rows = store.q("SELECT hour, channel, type, n FROM msg_hourly WHERE hour >= ?", (since,))
    else:
        ew, ea = homes_event_sql(hf)
        msg_rows = store.q("SELECT e.received/3600*3600 hour, COALESCE(e.channel,'') channel, e.type, COUNT(*) n"
                           " FROM events e WHERE e.type IN ('chan','dm') AND e.received >= ?" + ew +
                           " GROUP BY 1,2,3", (since,) + ea)
    for r in msg_rows:
        name = r["channel"] or "DMs"
        series = chans.setdefault(name, [0] * days)
        d = idx.get(_local_day(r["hour"]))
        if d is not None:
            series[d] += r["n"]
        lt = time.localtime(r["hour"])
        msg_heat[lt.tm_wday][lt.tm_hour] += r["n"]

    # Mesh nodes: active and new per day.
    if hf is None:
        active = {r["day"]: r["n"] for r in store.q(
            "SELECT day, COUNT(*) n FROM node_day WHERE day >= ? GROUP BY day", (day_keys[0],))}
        firsts = store.q("SELECT first_seen FROM mesh_nodes WHERE first_seen >= ?", (since,))
        # RTRIM merges rows stored before senders were stripped on insert.
        talkers = store.q("SELECT RTRIM(sender, ' ' || char(9,10,13)) sender, SUM(n) n FROM sender_hourly"
                          " WHERE hour >= ? GROUP BY 1"
                          " ORDER BY n DESC LIMIT 10", (since,))
    else:
        mw, ma = homes_sql("observer", hf)
        per_day = {}
        for r in store.q("SELECT DISTINCT key, hour FROM mesh_hourly WHERE hour >= ?" + mw, (since,) + ma):
            per_day.setdefault(_local_day(r["hour"]), set()).add(r["key"])
        active = {d: len(v) for d, v in per_day.items()}
        firsts = store.q("SELECT MIN(first_seen) first_seen FROM node_seen WHERE 1=1" + mw +
                         " GROUP BY key HAVING MIN(first_seen) >= ?", ma + (since,))
        ew, ea = homes_event_sql(hf)
        talkers = store.q("SELECT RTRIM(e.sender, ' ' || char(9,10,13)) sender, COUNT(*) n FROM events e"
                          " WHERE e.type IN ('chan','dm') AND RTRIM(e.sender, ' ' || char(9,10,13)) != ''"
                          " AND e.received >= ?" + ew + " GROUP BY 1 ORDER BY n DESC LIMIT 10", (since,) + ea)
    new = {}
    for r in firsts:
        k = _local_day(r["first_seen"])
        new[k] = new.get(k, 0) + 1

    return {
        "days": day_keys,
        "limit": eu_band(cfg.radio_mhz) or {"band": "outside EU 863-870 MHz", "duty_pct": None,
                                            "mhz": cfg.radio_mhz},
        "homes": [homes[k] for k in sorted(homes)],
        "types": [{"type": PAYLOAD_TYPES[i], "n": n} for i, n in enumerate(types) if n],
        "rx_heat": rx_heat, "msg_heat": msg_heat,
        "channels": [{"channel": k, "days": v} for k, v in sorted(chans.items(), key=lambda x: -sum(x[1]))],
        "nodes": [{"day": d, "active": active.get(d, 0), "new": new.get(d, 0)} for d in day_keys],
        "talkers": talkers,
        "adverts": chattiness(store, cfg, min(days, 7), now, hf),
        "scope": scope_stats(store, cfg, days, now, hf),
        "homes_filter": hf,
    }


def _km(lat1, lon1, lat2, lon2):
    """Great-circle distance in km (haversine)."""
    p1, p2 = math.radians(lat1), math.radians(lat2)
    a = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(math.radians(lon2 - lon1) / 2) ** 2
    return 6371.0 * 2 * math.asin(min(1.0, math.sqrt(a)))


def home_positions(store, cfg):
    """{home node: (lat, lon)}: lat / lon from its homehub.ini section,
    else the position in its own ADVERT (a mesh node with the same name
    as the section or as the name the node reports)."""
    out = {}
    reported = {r["node"]: r["reported_name"] for r in store.q("SELECT node, reported_name FROM node_stats")}
    for name, n in cfg.nodes.items():
        if n.lat is not None:
            out[name] = (n.lat, n.lon)
            continue
        names = {name, reported.get(name) or name}
        marks = ",".join("?" * len(names))
        rows = store.q("SELECT lat, lon FROM mesh_nodes WHERE name IN (%s) AND lat IS NOT NULL"
                       " ORDER BY last_seen DESC LIMIT 1" % marks, tuple(names))
        if rows:
            out[name] = (rows[0]["lat"], rows[0]["lon"])
    return out


# ---------------------------------------------------------------------------
# Coverage logs: CSVs of lua/services/coverage_walk.lua uploaded by a T-Deck.

MAX_COVERAGE_BODY = 1024 * 1024
COVERAGE_NAME = re.compile(r"^[A-Za-z0-9_-]{1,64}\.csv$")
COVERAGE_REQUIRED = ("time", "mode", "ok", "lat", "lon")
COVERAGE_MODES = ("direct", "dm", "flood")
COVERAGE_PATH = re.compile(r"^[0-9A-F]{2,6}(\.[0-9A-F]{2,6}){0,63}$")


def parse_coverage_csv(text):
    """Rows of a coverage CSV as dicts (columns mapped by header name, so
    the older header without target / path columns works too). Returns
    (target_name, rows). Raises ValueError when it is not a coverage CSV.
    Malformed values become None; rows with an unknown mode are skipped."""
    lines = [ln for ln in text.splitlines() if ln.strip()]
    if not lines:
        raise ValueError("empty file")
    head = [h.strip().lower() for h in lines[0].split(",")]
    if any(c not in head for c in COVERAGE_REQUIRED):
        raise ValueError("not a coverage CSV (header needs %s)" % ",".join(COVERAGE_REQUIRED))
    col = {h: i for i, h in enumerate(head)}

    def num(v, lo, hi, integer=False):
        try:
            x = int(v) if integer else float(v)
        except ValueError:
            return None
        return x if math.isfinite(x) and lo <= x <= hi else None

    def path(v):
        v = v.strip().upper()
        return v if v and COVERAGE_PATH.match(v) else None

    target, rows = None, []
    for ln in lines[1:]:
        f = ln.split(",")
        g = lambda k: f[col[k]].strip() if k in col and col[k] < len(f) else ""  # noqa: E731
        mode = g("mode").lower()
        if mode not in COVERAGE_MODES:
            continue
        lat, lon = num(g("lat"), -90, 90), num(g("lon"), -180, 180)
        if lat is None or lon is None or (abs(lat) < 1e-6 and abs(lon) < 1e-6):
            lat = lon = None
        tn = "".join(c for c in g("target_name") if 32 <= ord(c) < 127)[:64]
        if tn:
            target = tn
        rows.append({
            "time": num(g("time"), 0, 2 ** 32, True), "mode": mode, "ok": 1 if g("ok") == "1" else 0,
            "lat": lat, "lon": lon,
            "rssi": num(g("rssi"), -200, 50), "snr": num(g("snr"), -50, 50), "hops": num(g("hops"), 0, 64, True),
            "path": path(g("path")),
            "up_rssi": num(g("up_rssi"), -200, 50), "up_snr": num(g("up_snr"), -50, 50),
            "up_hops": num(g("up_hops"), 0, 64, True), "up_path": path(g("up_path")),
            "rtt_ms": num(g("rtt_ms"), 0, 10 ** 7, True),
        })
    return target, rows


def strip_near_homes(rows, homes, radius_m):
    """Drops lat / lon of rows within radius_m of any home position (in
    place). Returns how many rows lost their position."""
    if radius_m <= 0 or not homes:
        return 0
    n = 0
    for r in rows:
        if r["lat"] is not None and any(_km(r["lat"], r["lon"], la, lo) * 1000 <= radius_m
                                        for la, lo in homes):
            r["lat"] = r["lon"] = None
            n += 1
    return n


COVERAGE_COLS = ("time", "mode", "ok", "lat", "lon", "rssi", "snr", "hops", "path",
                 "up_rssi", "up_snr", "up_hops", "up_path", "rtt_ms")


def store_coverage(store, cfg, name, text):
    """Parses, strips and stores one uploaded log, replacing a log of the
    same name. Returns (rows, stripped)."""
    target, rows = parse_coverage_csv(text)
    stripped = strip_near_homes(rows, list(home_positions(store, cfg).values()), cfg.coverage_home_radius_m)
    with store.lock:
        c = store.db
        c.execute("BEGIN IMMEDIATE")
        try:
            c.execute("DELETE FROM coverage_points WHERE log = ?", (name,))
            c.execute("INSERT OR REPLACE INTO coverage_logs (name, uploaded_at, rows, stripped, target_name)"
                      " VALUES (?,?,?,?,?)", (name, int(time.time()), len(rows), stripped, target))
            c.executemany("INSERT INTO coverage_points (log,%s) VALUES (?%s)"
                          % (",".join(COVERAGE_COLS), ",?" * len(COVERAGE_COLS)),
                          [(name,) + tuple(r[k] for k in COVERAGE_COLS) for r in rows])
            c.execute("COMMIT")
        except Exception:
            c.execute("ROLLBACK")
            raise
    return len(rows), stripped


def coverage_logs(store):
    return store.q("SELECT l.name, l.uploaded_at, l.rows, l.stripped, l.target_name,"
                   " COALESCE(SUM(p.ok),0) ok, COUNT(p.log) - COALESCE(SUM(p.ok),0) lost,"
                   " COUNT(p.lat) located, MIN(p.time) first, MAX(p.time) last"
                   " FROM coverage_logs l LEFT JOIN coverage_points p ON p.log = l.name"
                   " GROUP BY l.name ORDER BY l.uploaded_at DESC")


def coverage_points(store, name=None):
    """Points with a position of one log (or all logs when name is None)."""
    cols = ",".join(("log",) + tuple(c for c in COVERAGE_COLS))
    if name:
        return store.q("SELECT %s FROM coverage_points WHERE log = ? AND lat IS NOT NULL" % cols, (name,))
    return store.q("SELECT %s FROM coverage_points WHERE lat IS NOT NULL" % cols)


def scope_stats(store, cfg, days, now=None, homes=None):
    """Region scope of what the home nodes hear (scope_tag.h tags).

    floods: per home node, the RF floods first heard in the window by
    scope (stats events: unscoped / known region / unknown code).
    far: ADVERT observations of mesh nodes farther than cfg.far_km from
    the nearest home node with a position, or heard at cfg.far_hops hops
    or more, by scope tag; nodes lists those mesh nodes with their own
    breakdown. Untagged observations (older firmware, node-table pulls)
    are counted apart."""
    now = int(now or time.time())
    since = (now - days * 86400) // 3600 * 3600
    w, wa = homes_sql("node", homes)
    floods = store.q("SELECT node, SUM(fl_none) none, SUM(fl_known) known, SUM(fl_unknown) unknown"
                     " FROM home_hourly WHERE hour >= ?" + w + " GROUP BY node ORDER BY node", (since,) + wa)
    ow, oa = homes_sql("o.observer", homes)
    rows = store.q(
        "SELECT o.key, o.observer, o.hops, o.scope, o.route, o.via_lan, m.name, m.role, m.lat, m.lon"
        " FROM node_obs o LEFT JOIN mesh_nodes m ON m.key = o.key"
        " WHERE o.received >= ? AND o.source = 'push'" + ow, (now - days * 86400,) + oa)
    # Distances are always to the nearest home node, filtered or not: a
    # filter changes which observations count, not where "home" is.
    homes = home_positions(store, cfg)
    dist_cache = {}

    def dist(r):
        if r["key"] not in dist_cache:
            d = None
            if r["lat"] is not None and homes:
                d = min(_km(r["lat"], r["lon"], la, lo) for la, lo in homes.values())
            dist_cache[r["key"]] = d
        return dist_cache[r["key"]]

    def empty():
        return {"none": 0, "known": 0, "unknown": 0, "untagged": 0, "regions": {}}

    def add(b, r):
        c = scope_class(r["scope"])
        if c is None:
            b["untagged"] += 1
            return
        b[c] += 1
        if c == "known":
            b["regions"][r["scope"]] = b["regions"].get(r["scope"], 0) + 1

    groups = {"far_km": empty(), "far_hops": empty(), "near": empty(), "all": empty()}
    nodes = {}
    for r in rows:
        if r["via_lan"]:
            continue              # a LAN copy says nothing about our RF
        d = dist(r)
        far_d = d is not None and d > cfg.far_km
        far_h = r["hops"] is not None and r["hops"] >= cfg.far_hops
        add(groups["all"], r)
        if far_d:
            add(groups["far_km"], r)
        if far_h:
            add(groups["far_hops"], r)
        if not far_d and not far_h:
            add(groups["near"], r)
        if far_d or far_h:
            n = nodes.setdefault(r["key"], dict(empty(), key=r["key"], name=r["name"], role=r["role"],
                                                km=round(d, 1) if d is not None else None,
                                                max_hops=0, last_scope=None))
            add(n, r)
            n["max_hops"] = max(n["max_hops"], r["hops"] or 0)
            if r["scope"] is not None:
                n["last_scope"] = r["scope"]
    far = sorted(nodes.values(), key=lambda n: (-(n["km"] or 0), -n["max_hops"]))
    return {"far_km_limit": cfg.far_km, "far_hops_limit": cfg.far_hops,
            "homes": {k: {"lat": v[0], "lon": v[1]} for k, v in homes.items()},
            "floods": floods, "groups": groups, "nodes": far[:50], "far_nodes": len(far)}


MIN_RATE_SPAN = 3600   # below this much observed time a rate is "not enough data"


def advert_rates(store, keys, since, now, homes=None):
    """Per mesh node: ADVERTs and the observed seconds they were counted
    over, inside [since, now).

    The denominator is the time the observing home nodes were actually
    reporting, not the window length or the time since the node was first
    seen: per observer, the summed interval durations in home_hourly
    (`log stats on`), or, for an observer that never sent stats, the span
    from its first node report in the window to now. Only hours an
    observer covered count. An ADVERT heard by two home nodes counts once:
    per hour the higher of the observers' counts, and the hour's covered
    time is the longest of theirs. With `homes` only those observers count.
    Returns {key: (adverts, seconds)}."""
    cover = {}
    w, wa = homes_sql("node", homes)
    ow, oa = homes_sql("observer", homes)
    for r in store.q("SELECT node, hour, dur FROM home_hourly WHERE hour >= ?" + w, (since,) + wa):
        cover.setdefault(r["node"], {})[r["hour"]] = min(3600, r["dur"] or 0)
    first = {r["observer"]: r["h"] for r in store.q(
        "SELECT observer, MIN(hour) h FROM mesh_hourly WHERE hour >= ?" + ow + " GROUP BY observer", (since,) + oa)}
    for obs, h0 in first.items():
        if obs not in cover:
            cover[obs] = {h: min(3600, now - h) for h in range(h0, now, 3600)}
    marks = ",".join("?" * len(keys))
    per = {}
    for r in store.q("SELECT key, observer, hour, adverts FROM mesh_hourly WHERE hour >= ? AND key IN (%s)"
                     % marks + ow, (since,) + tuple(keys) + oa):
        per.setdefault(r["key"], {}).setdefault(r["observer"], {})[r["hour"]] = r["adverts"]
    # The covered seconds depend only on which observers heard the key,
    # so they are summed once per set of observers; the ADVERTs are
    # looked up from the hours the key was heard in, not from every
    # covered hour (this loop was half the time of /api/stats).
    out, covered = {}, {}
    for key in keys:
        counts = {o: c for o, c in per.get(key, {}).items() if o in cover}
        obs = frozenset(counts)
        if obs not in covered:
            secs = {}
            for o in obs:
                for h, dur in cover[o].items():
                    if dur > secs.get(h, 0):
                        secs[h] = dur
            covered[obs] = sum(secs.values())
        adv = {}
        for o, c in counts.items():
            cov = cover[o]
            for h, a in c.items():
                if h in cov and a > adv.get(h, 0):
                    adv[h] = a
        out[key] = (sum(adv.values()), covered[obs])
    return out


def _rate(adverts, secs):
    """ADVERTs per hour, or None when under MIN_RATE_SPAN was observed."""
    return round(adverts * 3600.0 / secs, 2) if secs >= MIN_RATE_SPAN else None


def chattiness(store, cfg, days, now=None, homes=None):
    """ADVERTs per hour per mesh node over the observed part of `days` (see
    advert_rates). Nodes at or above cfg.chatty_per_hour are flagged;
    per_hour is None when under an hour was observed. The node pushes at
    most one event per node per 5 minutes, so 12 an hour is the ceiling."""
    now = int(now or time.time())
    since = (now - days * 86400) // 3600 * 3600
    ow, oa = homes_sql("observer", homes)
    rows = store.q(
        "SELECT h.key, m.name, m.role FROM"
        " (SELECT key, SUM(adverts) a FROM mesh_hourly WHERE hour >= ?" + ow +
        " GROUP BY key ORDER BY a DESC LIMIT 200) h"
        " LEFT JOIN mesh_nodes m ON m.key = h.key", (since,) + oa)
    rates = advert_rates(store, [r["key"] for r in rows], since, now, homes) if rows else {}
    for r in rows:
        r["adverts"], secs = rates[r["key"]]
        r["span_s"] = secs
        r["per_hour"] = _rate(r["adverts"], secs)
        r["chatty"] = r["per_hour"] is not None and r["per_hour"] >= cfg.chatty_per_hour
    rows.sort(key=lambda r: (r["per_hour"] is None, -(r["per_hour"] or 0), -r["adverts"]))
    return {"days": days, "threshold": cfg.chatty_per_hour, "min_span_s": MIN_RATE_SPAN, "nodes": rows[:25]}


def hash_index(store):
    """{first pubkey byte: [{key, name, role}]} of every known mesh node."""
    idx = {}
    for r in store.q("SELECT key, name, role FROM mesh_nodes"):
        try:
            idx.setdefault(int(r["key"][:2], 16), []).append(r)
        except (ValueError, TypeError):
            pass
    return idx


def resolve_hash(idx, h, repeater=False):
    """Likely node for a 1-byte hash: {name, key} when exactly one known
    node has it (for repeater=True, exactly one repeater wins over other
    roles), else name None; cands lists every node with the hash."""
    cands = sorted(idx.get(h, []), key=lambda r: (r["role"] != 2, r["name"] or ""))
    pick = None
    if repeater:
        reps = [r for r in cands if r["role"] == 2]
        if len(reps) == 1:
            pick = reps[0]
    if pick is None and len(cands) == 1:
        pick = cands[0]
    return {"name": pick["name"] if pick else None, "key": pick["key"] if pick else None,
            "cands": [{"key": r["key"], "name": r["name"], "role": r["role"]} for r in cands[:20]],
            "n_cands": len(cands)}


TRAFFIC_WINDOWS = (24, 72, 168, 336)


def traffic_stats(store, cfg, hours, now=None, homes=None):
    """Stats > Chattiness attribution sections over the last `hours`.

    A packet heard by two home nodes is in both nodes' counts; per hour
    the higher of the observers' counts is used (like advert_rates), and
    rates divide by the hours the home nodes were reporting stats (the
    longest observer per hour, counting only intervals that carried
    traffic counts, so the time before a node sent them does not dilute
    the rate). spark is one value per hour, oldest first. With `homes`
    only those home nodes' counts and reporting time are used."""
    now = int(now or time.time())
    h0 = (now - hours * 3600) // 3600 * 3600 + 3600
    hours_l = list(range(h0, now // 3600 * 3600 + 3600, 3600))
    hidx = {h: i for i, h in enumerate(hours_l)}
    cover = {}
    w, wa = homes_sql("node", homes)
    for r in store.q("SELECT node, (t - COALESCE(dur, 300) / 2) / 3600 * 3600 hour, SUM(COALESCE(dur, 300)) d"
                     " FROM traffic_parts WHERE part = 0 AND t >= ?" + w + " GROUP BY 1, 2", (h0,) + wa):
        if r["hour"] >= h0:
            cover[r["hour"]] = max(cover.get(r["hour"], 0), min(3600, r["d"]))
    span = sum(cover.values())
    # (kind, ptype, hash) -> {hour: max over observers}, plus per observer totals.
    agg, by_node = {}, {}
    for r in store.q("SELECT node, hour, kind, ptype, hash, n FROM traffic_hourly WHERE hour >= ?" + w, (h0,) + wa):
        k = (r["kind"], r["ptype"], r["hash"])
        hs = agg.setdefault(k, {})
        hs[r["hour"]] = max(hs.get(r["hour"], 0), r["n"])
        bn = by_node.setdefault(k, {})
        bn[r["node"]] = bn.get(r["node"], 0) + r["n"]
    idx = hash_index(store)

    def spark(hs):
        out = [0] * len(hours_l)
        for h, v in hs.items():
            i = hidx.get(h)
            if i is not None:
                out[i] += v
        return out

    def row(h, hs_list, nodes, repeater=False, extra=None):
        sp = [0] * len(hours_l)
        for hs in hs_list:
            for i, v in enumerate(spark(hs)):
                sp[i] += v
        n = sum(sp)
        r = {"hash": "%02x" % h, "n": n, "per_hour": _rate(n, span), "spark": sp, "by_node": nodes}
        r.update(resolve_hash(idx, h, repeater))
        if extra:
            r.update(extra)
        return r

    def merge_nodes(keys):
        out = {}
        for k in keys:
            for o, v in by_node.get(k, {}).items():
                out[o] = out.get(o, 0) + v
        return out

    def by_src(ptype):
        rows = [row(k[2], [hs], by_node.get(k, {})) for k, hs in agg.items() if k[0] == TK_SRC and k[1] == ptype]
        return sorted(rows, key=lambda r: -r["n"])[:100]

    names = {}
    for r in store.q("SELECT hash, name FROM chan_hashes ORDER BY last_seen DESC"):
        names.setdefault(r["hash"], []).append(r["name"])
    chans = []
    for k, hs in agg.items():
        if k[0] != TK_CHAN:
            continue
        sp = spark(hs)
        n = sum(sp)
        chans.append({"hash": "%02x" % k[2], "type": PAYLOAD_TYPES[k[1]], "names": names.get(k[2], []),
                      "n": n, "per_hour": _rate(n, span), "spark": sp, "by_node": by_node.get(k, {})})
    chans.sort(key=lambda r: -r["n"])

    def grouped(kinds, repeater=True, ptype_split=False, limit=100):
        keys = {}
        for k in agg:
            if k[0] in kinds:
                keys.setdefault(k[2], []).append(k)
        rows = []
        for h, ks in keys.items():
            extra = {}
            if ptype_split:
                extra["types"] = {PAYLOAD_TYPES[k[1]]: sum(agg[k].values()) for k in ks}
            else:
                extra["parts"] = {name: sum(sum(agg[k].values()) for k in ks if k[0] == kind)
                                  for kind, name in ((TK_ADV, "adverts"), (TK_LAST, "last_hop"),
                                                     (TK_ZERO, "zero_hop"), (TK_RELAY, "relayed"))
                                  if kind in kinds}
            rows.append(row(h, [agg[k] for k in ks], merge_nodes(ks), repeater, extra))
        return sorted(rows, key=lambda r: -r["n"])[:limit]

    entry = grouped({TK_ENTRY}, ptype_split=True)
    relays = grouped({TK_RELAY})
    # Own transmissions: ADVERTs they originate, packets we heard them
    # relay last (they were the hop that reached us) and 0-hop packets
    # they sent (ADVERTs already counted under kAdv).
    txk = {}
    for k in agg:
        if k[0] in (TK_ADV, TK_LAST) or (k[0] == TK_ZERO and k[1] != 4):
            txk.setdefault(k[2], []).append(k)
    tx = []
    for h, ks in txk.items():
        parts = {"adverts": 0, "last_hop": 0, "zero_hop": 0}
        for k in ks:
            parts[{TK_ADV: "adverts", TK_LAST: "last_hop", TK_ZERO: "zero_hop"}[k[0]]] += sum(agg[k].values())
        tx.append(row(h, [agg[k] for k in ks], merge_nodes(ks), True, {"parts": parts}))
    tx.sort(key=lambda r: -r["n"])

    # Other packet types: per home node, from the stats histogram.
    other, stats_cover = {}, {}
    for r in store.q("SELECT node, hour, types, dur FROM home_hourly WHERE hour >= ?" + w, (h0,) + wa):
        stats_cover[(r["node"], r["hour"])] = min(3600, r["dur"] or 0)
        try:
            ts = json.loads(r["types"] or "[]")[:16]
        except (ValueError, TypeError):
            continue
        for i, v in enumerate(ts):
            if i in (0, 1, 2, 4, 5) or not v:
                continue
            o = other.setdefault((r["node"], i), [0] * len(hours_l))
            j = hidx.get(r["hour"])
            if j is not None:
                o[j] += int(v)
    other_rows = sorted(({"node": nd, "type": PAYLOAD_TYPES[i], "n": sum(sp), "spark": sp,
                          "per_hour": _rate(sum(sp), sum(v for (n2, _), v in stats_cover.items() if n2 == nd))}
                         for (nd, i), sp in other.items()), key=lambda r: (r["node"], -r["n"]))
    anon = anon_stats(store, idx, h0, hours_l, hidx, span, spark, homes)
    overflow = store.q("SELECT COALESCE(SUM(overflow),0) n FROM traffic_parts WHERE t >= ? AND part = 0" + w,
                       (h0,) + wa)[0]["n"]
    return {"hours": hours, "hour0": h0, "span_s": span, "min_span_s": MIN_RATE_SPAN, "overflow": overflow,
            "dms": by_src(2), "reqs": by_src(0), "anon": anon, "resps": by_src(1), "channels": chans,
            "other": other_rows, "entry": entry, "relays": relays, "tx": tx[:100]}


def anon_stats(store, idx, h0, hours_l, hidx, span, spark, homes=None):
    """ANON_REQ (logins) per sender key and per target dest hash. The
    sender key is exact (8-byte prefix sent in clear); the target is a
    1-byte hash resolved like the others, preferring repeaters and room
    servers. Per (hour, sender, target) the higher observer count is used.
    A sender at RETRY_PER_HOUR or more to one target is flagged."""
    per = {}      # (pub, dest) -> {hour: max n}
    heard = {}    # pub -> {node: n}
    w, wa = homes_sql("node", homes)
    for r in store.q("SELECT node, hour, pub, dest, n FROM anon_hourly WHERE hour >= ?" + w, (h0,) + wa):
        hs = per.setdefault((r["pub"], r["dest"]), {})
        hs[r["hour"]] = max(hs.get(r["hour"], 0), r["n"])
        hb = heard.setdefault(r["pub"], {})
        hb[r["node"]] = hb.get(r["node"], 0) + r["n"]
    names = {}
    for r in store.q("SELECT key, name, role FROM mesh_nodes"):
        names.setdefault((r["key"] or "")[:16], r)
    senders, targets = {}, {}
    for (pub, dest), hs in per.items():
        sp = spark(hs)
        n = sum(sp)
        rate = _rate(n, span)
        s = senders.setdefault(pub, {"pub": pub, "spark": [0] * len(hours_l), "n": 0, "targets": {},
                                     "retrying": []})
        s["n"] += n
        s["spark"] = [a + b for a, b in zip(s["spark"], sp)]
        s["targets"]["%02x" % dest] = n
        if rate is not None and rate >= RETRY_PER_HOUR:
            s["retrying"].append("%02x" % dest)
        t = targets.setdefault(dest, {"spark": [0] * len(hours_l), "n": 0, "senders": set()})
        t["n"] += n
        t["spark"] = [a + b for a, b in zip(t["spark"], sp)]
        t["senders"].add(pub)
    out_s = []
    for pub, s in senders.items():
        m = names.get(pub)
        s.update({"name": m["name"] if m else None, "key": m["key"] if m else None, "per_hour": _rate(s["n"], span),
                  "by_node": heard.get(pub, {}), "n_targets": len(s["targets"])})
        out_s.append(s)
    out_t = []
    for dest, t in targets.items():
        cands = [r for r in idx.get(dest, []) if r["role"] in (2, 3)]
        r = resolve_hash({dest: cands} if cands else idx, dest, repeater=True)
        r.update({"hash": "%02x" % dest, "n": t["n"], "per_hour": _rate(t["n"], span), "spark": t["spark"],
                  "n_senders": len(t["senders"])})
        out_t.append(r)
    return {"senders": sorted(out_s, key=lambda x: -x["n"])[:100], "targets": sorted(out_t, key=lambda x: -x["n"])[:100],
            "retry_per_hour": RETRY_PER_HOUR}


def stats_home(store, node, hours, now=None):
    """Noise floor and traffic of one home node: the raw 5-minute rows for
    spans up to 3 days, hourly rollups beyond."""
    now = int(now or time.time())
    since = now - hours * 3600
    if hours <= 72:
        rows = store.q("SELECT t, dur, rx, tx, relay, lan_rx, lan_tx, dup, crc, malformed, rx_air_ms, tx_air_ms,"
                       " noise_n, noise_min, noise_avg, noise_max, heap, heap_min, batt_mv, batt_pct FROM home_stats"
                       " WHERE node=? AND t >= ? ORDER BY t", (node, since))
        step = 300
    else:
        rows = store.q("SELECT hour + 3600 t, dur, rx, tx, relay, lan_rx, lan_tx, dup, crc, malformed, rx_air_ms,"
                       " tx_air_ms, noise_n, noise_min, CASE WHEN noise_n > 0 THEN noise_sum / noise_n END noise_avg,"
                       " noise_max, heap_min, CASE WHEN batt_n > 0 THEN batt_sum / batt_n END batt_mv,"
                       " CASE WHEN batt_n > 0 THEN batt_pct_sum / batt_n END batt_pct, batt_min"
                       " FROM home_hourly WHERE node=? AND hour >= ? ORDER BY hour",
                       (node, since))
        step = 3600
    for r in rows:
        r["duty"] = _duty(r["tx_air_ms"] or 0, r["dur"])
    return {"node": node, "hours": hours, "step": step, "rows": rows}


def _slope_per_h(pts):
    """Least-squares slope (units per hour) of [(t, v), ...], or None."""
    n = len(pts)
    if n < 2:
        return None
    t0 = pts[0][0]
    xs = [(t - t0) / 3600.0 for t, _ in pts]
    ys = [v for _, v in pts]
    sx, sy = sum(xs), sum(ys)
    sxx = sum(x * x for x in xs)
    sxy = sum(x * y for x, y in zip(xs, ys))
    d = n * sxx - sx * sx
    if d <= 0:
        return None
    return (n * sxy - sx * sy) / d


# Time to empty uses the readings of this many recent hours, and needs
# at least BATT_MIN_SPAN seconds and BATT_MIN_POINTS of them.
BATT_SLOPE_HOURS = 12
BATT_MIN_SPAN = 3600
BATT_MIN_POINTS = 6
# A reading taken while the radio transmits sags 40-70 mV below the
# resting voltage (home-b on 2026-12-27: 3768 mV between 3709 and 3689
# mV readings five minutes apart). Readings more than this far below the
# first fit are treated as load sags and dropped before the second fit.
BATT_SAG_MV = 20
# Below this voltage drop rate the battery is treated as steady (a
# charger, a solar panel, or a reading too coarse to tell), and no
# estimate is given; an estimate further out than BATT_MAX_TTE_H is
# dropped for the same reason.
BATT_MIN_DROP_MV_H = 1.0
BATT_MAX_TTE_H = 30 * 24

# Resting LiPo voltage -> percent, the table the home node firmware uses
# (src/home/battery_proto.h percentFromMv). 0 % is 3300 mV.
BATT_CURVE = ((3300, 0), (3500, 3), (3600, 5), (3690, 10), (3710, 15), (3730, 20), (3750, 25),
              (3770, 30), (3790, 35), (3800, 40), (3820, 45), (3840, 50), (3850, 55), (3870, 60),
              (3910, 65), (3950, 70), (3980, 75), (4020, 80), (4080, 85), (4110, 90), (4150, 95),
              (4200, 100))


def batt_pct_from_mv(mv):
    """Percent (float) for a resting voltage, interpolated in BATT_CURVE."""
    if mv <= BATT_CURVE[0][0]:
        return 0.0
    for (v0, p0), (v1, p1) in zip(BATT_CURVE, BATT_CURVE[1:]):
        if mv <= v1:
            return p0 + (mv - v0) * (p1 - p0) / (v1 - v0)
    return 100.0


def _fit(pts):
    """Least-squares line through [(t, v), ...] as (slope per hour,
    value at the last t), or None."""
    sl = _slope_per_h(pts)
    if sl is None:
        return None
    n = len(pts)
    mt = sum(t for t, _ in pts) / n
    mv = sum(v for _, v in pts) / n
    return sl, mv + sl * (pts[-1][0] - mt) / 3600.0


def battery_status(store, node, low_pct, now=None):
    """Latest battery reading of a home node from its stats events, with a
    low flag and a time-to-empty estimate.

    The estimate fits a line to the voltage readings of the last
    BATT_SLOPE_HOURS since the last charging / full sample, drops the
    readings that sag more than BATT_SAG_MV below it (taken during a
    transmit) and fits again. The fitted voltage at the last reading is
    the resting level (est_mv, est_pct). Both ends of the fitted line are
    turned into percent with BATT_CURVE; the difference over the fitted
    span is the drain rate (slope_pct_h), and tte_h = est_pct / drain,
    empty_at the unix time that gives. Percent stands for charge, so a
    constant load drains it at a constant rate, while the voltage falls
    faster near empty: following the voltage line down to 3300 mV would
    overestimate the time several-fold at low charge. Fitting in mV
    first keeps one sagged reading (or the firmware's integer percent)
    from moving the estimate. None when the node never sent a battery reading."""
    now = int(now or time.time())
    rows = store.q("SELECT t, batt_mv, batt_pct, batt_chg FROM home_stats WHERE node=? AND batt_mv IS NOT NULL"
                   " AND t >= ? ORDER BY t", (node, now - BATT_SLOPE_HOURS * 3600))
    if not rows:
        last = store.q("SELECT t, batt_mv, batt_pct, batt_chg FROM home_stats WHERE node=? AND batt_mv IS NOT NULL"
                       " ORDER BY t DESC LIMIT 1", (node,))
        if not last:
            return None
        rows = last
    cur = rows[-1]
    out = {"mv": cur["batt_mv"], "pct": cur["batt_pct"], "charge": cur["batt_chg"] or "unknown",
           "t": cur["t"], "low": cur["batt_pct"] is not None and cur["batt_pct"] <= low_pct,
           "low_pct": low_pct, "slope_pct_h": None, "slope_mv_h": None,
           "est_mv": None, "est_pct": None, "tte_h": None, "empty_at": None}
    # Readings since the last charging / full sample only: the slope of a
    # window that spans a charge would be meaningless.
    seg = []
    for r in rows:
        if r["batt_chg"] in ("charging", "full"):
            seg = []
        else:
            seg.append((r["t"], r["batt_mv"]))
    if len(seg) < BATT_MIN_POINTS or seg[-1][0] - seg[0][0] < BATT_MIN_SPAN:
        return out
    f = _fit(seg)
    if f is None:
        return out
    sl, end = f
    t_end = seg[-1][0]
    kept = [(t, v) for t, v in seg if v >= end - sl * (t_end - t) / 3600.0 - BATT_SAG_MV]
    if len(kept) >= BATT_MIN_POINTS and kept != seg:
        f = _fit(kept)
        if f is not None:
            sl, end = f
            end += sl * (t_end - kept[-1][0]) / 3600.0
    est_pct = batt_pct_from_mv(end)
    span_h = (t_end - seg[0][0]) / 3600.0
    drain = (batt_pct_from_mv(end - sl * span_h) - est_pct) / span_h
    out["slope_mv_h"] = round(sl, 1)
    out["est_mv"] = int(round(end))
    out["est_pct"] = int(round(est_pct))
    out["slope_pct_h"] = round(-drain, 2)
    # The fitted level, not a single sagged reading, decides "low".
    out["low"] = out["est_pct"] <= low_pct
    if sl <= -BATT_MIN_DROP_MV_H and drain > 0 and out["charge"] not in ("charging", "full"):
        tte = est_pct / drain
        if tte <= BATT_MAX_TTE_H:
            out["tte_h"] = round(tte, 1)
            out["empty_at"] = int(t_end + tte * 3600)
    return out


def noise_lookup(store, observer, t0, t1):
    """Returns f(t) -> the observer's average noise floor (dBm) in the
    5-minute interval holding t, or the hourly average when the raw rows
    are gone; None when the node sent no stats then."""
    raw = store.q("SELECT t, dur, noise_avg FROM home_stats WHERE node=? AND t >= ? AND t <= ?"
                  " AND noise_n > 0 ORDER BY t", (observer, t0, t1 + 600))
    hourly = {r["hour"]: r["v"] for r in store.q(
        "SELECT hour, noise_sum / noise_n v FROM home_hourly WHERE node=? AND hour >= ? AND hour <= ?"
        " AND noise_n > 0", (observer, t0 // 3600 * 3600, t1))}
    ends = [r["t"] for r in raw]

    def f(t):
        i = bisect.bisect_left(ends, t)
        if i < len(raw) and raw[i]["t"] - raw[i]["dur"] - 5 <= t:
            return raw[i]["noise_avg"]
        return hourly.get(t // 3600 * 3600)
    return f


def stats_node(store, key, days, now=None, homes=None):
    """Signal history of one mesh node per observing home node: hourly
    ADVERT counts, RSSI / SNR, the observer's noise floor in that hour and
    the margin of the RSSI over it. With `homes` only those observers."""
    now = int(now or time.time())
    w, wa = homes_sql("m.observer", homes)
    since = (now - days * 86400) // 3600 * 3600
    rows = store.q(
        "SELECT m.observer, m.hour, m.adverts, m.rssi_n, m.rssi_sum, m.rssi_min, m.rssi_max,"
        " m.snr_n, m.snr_sum, m.snr_min, m.snr_max,"
        " CASE WHEN h.noise_n > 0 THEN h.noise_sum / h.noise_n END noise"
        " FROM mesh_hourly m LEFT JOIN home_hourly h ON h.node = m.observer AND h.hour = m.hour"
        " WHERE m.key = ? AND m.hour >= ?" + w + " ORDER BY m.hour", (key, since) + wa)
    by = {}
    for r in rows:
        rssi = round(r["rssi_sum"] / r["rssi_n"], 1) if r["rssi_n"] else None
        snr = round(r["snr_sum"] / r["snr_n"], 2) if r["snr_n"] else None
        noise = round(r["noise"], 1) if r["noise"] is not None else None
        by.setdefault(r["observer"], []).append({
            "hour": r["hour"], "adverts": r["adverts"], "rssi": rssi, "rssi_min": r["rssi_min"],
            "rssi_max": r["rssi_max"], "snr": snr, "noise": noise,
            "margin": round(rssi - noise, 1) if rssi is not None and noise is not None else None})
    # An ADVERT heard by two home nodes counts once: per hour, the higher
    # of the observers' counts, over the time they were reporting.
    total, secs = advert_rates(store, [key], since, now, homes)[key]
    return {"key": key, "days": days, "observers": by, "adverts": total, "span_s": secs,
            "per_hour": _rate(total, secs)}


# ---------------------------------------------------------------------------
# HTTP

def box_svg(fill, r, ring=None, t=2, size=16):
    """Stepped-corner box as an SVG 9-slice source, the same shapes as
    dl.box / dl.ring: outer shape in `ring` (or `fill`), interior eroded by
    `t` px (4-connected) in `fill`."""
    cut = CUTS.get(r, [])
    n = len(cut)

    def inside(x, y):
        if x < 0 or y < 0 or x >= size or y >= size:
            return False
        i = y if y < n else (size - 1 - y if y >= size - n else -1)
        inset = cut[i] if 0 <= i < n else 0
        return inset <= x < size - inset

    def inner(x, y):
        return all(inside(x + dx, y + dy) for dx in range(-t, t + 1)
                   for dy in range(-t, t + 1) if abs(dx) + abs(dy) <= t)

    rects = []

    def runs(pred, color):
        for y in range(size):
            x = 0
            while x < size:
                if pred(x, y):
                    x0 = x
                    while x < size and pred(x, y):
                        x += 1
                    rects.append('<rect x="%d" y="%d" width="%d" height="1" fill="%s"/>' % (x0, y, x - x0, color))
                else:
                    x += 1

    if ring:
        runs(inside, ring)
        runs(inner, fill)
    else:
        runs(inside, fill)
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" shape-rendering="crispEdges">%s</svg>'
            % (size, size, "".join(rects)))


MIME = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
        ".css": "text/css; charset=utf-8", ".json": "application/json", ".woff2": "font/woff2",
        ".txt": "text/plain; charset=utf-8", ".svg": "image/svg+xml", ".png": "image/png"}

# Responses at least this long go out gzip-compressed to clients that
# accept it. JSON from the stats endpoints shrinks about tenfold, which
# is most of the load time on a phone.
GZIP_MIN = 1024
GZIP_TYPES = ("application/json", "text/", "image/svg+xml")


def gzip_body(body):
    """gzip at level 5: close to level 9 on JSON at a fraction of the
    CPU time on a Raspberry Pi. mtime=0 keeps the bytes (and so the ETag
    of a cached copy) stable."""
    return gzip.compress(body, compresslevel=5, mtime=0)


def body_etag(body):
    return '"%s"' % hashlib.sha1(body).hexdigest()[:20]


class ResponseCache:
    """Recent bodies of the read-heavy UI endpoints, keyed by path and
    query. An entry is fresh while the database has seen no write since
    it was made (`version`, sqlite total_changes) and it is younger than
    max_age, or, for `ttl` endpoints, for ttl seconds whatever was
    written: those serve rollups that move every few minutes. The UI
    refreshes every 15 s, so most refreshes are answered from here and,
    with the ETag, as a bodiless 304.

    lookup() can also hand out an entry that is no longer fresh but
    younger than `stale` seconds: the caller answers with it at once and
    recomputes in the background (claim / release keep that to one
    thread per key), so only the first request for a key waits for the
    slow rollups."""

    def __init__(self, size=64):
        self.size = size
        self.lock = threading.Lock()
        self.items = collections.OrderedDict()
        self.busy = set()
        self.gen = 0

    def lookup(self, key, version, max_age, ttl=0, stale=0):
        """(entry, fresh). (None, False) when there is nothing usable."""
        with self.lock:
            e = self.items.get(key)
            if not e:
                return None, False
            now = time.monotonic()
            age = now - e["t"]
            if age < ttl or (e["v"] == version and age < max_age):
                self.items.move_to_end(key)
                e["used"] = now
                return e, True
            if age < stale:
                e["used"] = now
                return e, False
            del self.items[key]
            return None, False

    def get(self, key, version, max_age, ttl=0):
        e, fresh = self.lookup(key, version, max_age, ttl)
        return e if fresh else None

    def put(self, key, version, body, gen=None, used=True):
        """gen: the value of self.gen when the body's computation began;
        a body computed before the last clear() is not stored.
        used=False: not made for a request (CacheWarmer); the entry
        keeps the time its key was last asked for."""
        now = time.monotonic()
        e = {"v": version, "t": now, "body": body, "etag": body_etag(body), "gz": None, "used": now}
        with self.lock:
            if gen is not None and gen != self.gen:
                return e
            old = self.items.get(key)
            if not used:
                e["used"] = old["used"] if old else 0
            self.items[key] = e
            self.items.move_to_end(key)
            while len(self.items) > self.size:
                self.items.popitem(last=False)
        return e

    def claim(self, key):
        """True for the one caller that may recompute `key` now."""
        with self.lock:
            if key in self.busy:
                return False
            self.busy.add(key)
            return True

    def release(self, key):
        with self.lock:
            self.busy.discard(key)

    def recent(self, secs):
        """Keys a request asked for in the last `secs` seconds, latest first."""
        t = time.monotonic() - secs
        with self.lock:
            keys = [k for k, e in self.items.items() if e["used"] >= t]
            return sorted(keys, key=lambda k: -self.items[k]["used"])

    def clear(self):
        with self.lock:
            self.items.clear()
            self.gen += 1


# GET endpoints answered from ResponseCache: path -> ttl seconds (0 =
# only while nothing was written). Session-specific (/api/me) and live
# poller data (/api/homes, /api/nodes, /api/alerts) are not cached.
CACHED_GETS = {"/api/channels": 0, "/api/dms": 0, "/api/messages": 0, "/api/mesh": 0,
               "/api/mesh/node": 0, "/api/spam_names": 0, "/api/changes": 0,
               "/api/homes/stats": 30, "/api/stats": 30, "/api/stats/traffic": 30,
               "/api/mesh/overlap": 30, "/api/stats/node": 30, "/api/graph": 30,
               # Its "after" window moves with the clock.
               "/api/changes/report": 30}
# Endpoints without a ttl whose answer for older data is still served
# (marked X-Stale) while the new one is computed: the heard-node list is
# 0.15 s of work on a Raspberry Pi and the data changes with every
# packet a home node logs, so every opening of the Nodes tab waited.
STALE_OK = {"/api/mesh"}
CACHE_MAX_AGE = 60
# A ttl endpoint's expired entry is still served this long while a
# background thread recomputes it (see ResponseCache); the response then
# carries "X-Stale: 1" and the UI asks again a few seconds later.
CACHE_STALE_MAX = 900


# ---------------------------------------------------------------------------
# Discord alerts
#
# Alerter checks a fixed set of conditions once a minute and right after
# each /log batch, and posts a Discord embed through a webhook when one
# starts (and, for most types, a "resolved" follow-up when it ends).
#
# Two kinds of alert:
#   condition  level-triggered (node offline, battery low, ...). Fires once
#              when it becomes true; nothing more until it clears. A
#              condition that comes back within cooldown_min of clearing
#              is held back until the cooldown ends, so a flapping node
#              cannot flood the channel. A condition held back by quiet
#              hours or the rate limit is sent later if still true.
#   event      one-shot (reboot, new repeater, mention, ...). Repeats of
#              the same subject within cooldown_min are dropped; events in
#              quiet hours or over the rate limit are dropped and logged.
#
# The webhook URL is a secret file (secrets_dir/discord_webhook, optional
# per-type override secrets_dir/discord_webhook.<type>), read at send
# time, never logged and never returned by the API. Messages carry names,
# short key prefixes (8 hex) and numbers; message text only with
# [alerts] discord_include_text = yes. No coordinates, tokens or full keys.

ALERT_COLOR = int(PALETTE["ACCENT"][1:], 16)
WEBHOOK_FILE = "discord_webhook"

# id -> (label, default on, {param: (default, lo, hi)}, sends "resolved")
# A param whose default is a str is an HH:MM time.
ALERT_TYPES = {
    "offline":   ("Home node offline", True, {"minutes": (15, 2, 1440)}, True),
    "reboot":    ("Home node rebooted", True, {}, False),
    "batt_low":  ("Battery low", True, {"pct": (20, 1, 99)}, True),
    "batt_crit": ("Battery critical", True, {"pct": (10, 1, 99)}, True),
    "on_batt":   ("On battery (power lost)", True,
                  {"reports": (3, 1, 12), "rearm_min": (120, 0, 1440), "hold_mv": (4000, 0, 4400)}, True),
    "firmware":  ("Firmware updated / OTA failed", True, {}, False),
    "mailbox":   ("Mailbox: DM stored while away", False, {}, False),
    "mention":   ("DM to a home identity / mention", False, {}, False),
    "spam":      ("Spam wave (hidden msgs / 10 min)", False, {"count": (30, 1, 1000)}, False),
    "busy":      ("Channel busy (15 min average)", True, {"pct": (25, 1, 100)}, True),
    "noise":     ("Noise floor jump vs 24 h median", True, {"db": (10, 3, 60)}, True),
    "rpt_new":   ("New repeater nearby", True, {"hops": (1, 0, 8)}, False),
    "rpt_lost":  ("Known repeater silent", False, {"hours": (24, 1, 720)}, True),
    "anon":      ("Retrying anonymous logins", False, {"per_hour": (10, 1, 10000)}, True),
    "lan_link":  ("LAN link down / mailbox fallback", True, {"minutes": (15, 5, 1440)}, True),
    "disk":      ("Hub disk space low", True, {"free_pct": (15, 1, 90)}, True),
    "summary":   ("Daily summary", False, {"at": ("08:00", None, None)}, False),
}
ALERT_GLOBAL = {"cooldown_min": (30, 0, 1440), "quiet_start": ("", None, None), "quiet_end": ("", None, None)}
# Per-type overrides, seconds: COOLDOWN replaces cooldown_min after a
# condition clears; MIN_GAP is the least time between two sends (spam
# waves come and go all day; one message a day is enough).
ALERT_COOLDOWN = {"spam": 6 * 3600}
ALERT_MIN_GAP = {"spam": 86400}
ALERT_LOG_KEEP = 1000
# on_batt: a cell above hold_mv whose voltage fell by less than this over
# the last `reports` stats reports is treated as still on a charger.
ON_BATT_DROP_MV = 10
EVENTS_PER_TICK = 5        # mention / new-repeater alerts sent per evaluation
REPEATER_KNOWN_DAYS = 7    # rpt_lost: only repeaters heard for at least this long
_HHMM = re.compile(r"^([01]\d|2[0-3]):[0-5]\d$")


def _hhmm_min(s):
    return int(s[:2]) * 60 + int(s[3:]) if s and _HHMM.match(s) else None


def in_quiet(now, start, end):
    """True when local time `now` is in [start, end) (HH:MM, wraps
    midnight when end <= start). Empty start or end = no quiet hours."""
    a, b = _hhmm_min(start), _hhmm_min(end)
    if a is None or b is None or a == b:
        return False
    lt = time.localtime(now)
    m = lt.tm_hour * 60 + lt.tm_min
    return a <= m < b if a < b else (m >= a or m < b)


def _clean_param(spec, v):
    d, lo, hi = spec
    if isinstance(d, str):
        v = (v or "").strip() if isinstance(v, str) else ""
        if v and not _HHMM.match(v):
            raise ValueError("time must be HH:MM")
        return v
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        raise ValueError("number expected")
    v = int(v)
    if not lo <= v <= hi:
        raise ValueError("must be %d..%d" % (lo, hi))
    return v


def _ago(sec):
    sec = int(max(0, sec))
    if sec < 3600:
        return "%d min" % (sec // 60)
    if sec < 172800:
        return "%d h %d min" % (sec // 3600, sec % 3600 // 60)
    return "%d days" % (sec // 86400)


def _median(vals):
    v = sorted(vals)
    n = len(v)
    return None if not n else (v[n // 2] if n % 2 else (v[n // 2 - 1] + v[n // 2]) / 2)


class Alerter:
    def __init__(self, cfg, store, poller=None):
        self.cfg, self.store, self.poller = cfg, store, poller
        self.sent = collections.deque()      # post times, for the local rate limit
        self.blocked_until = 0.0             # Discord 429 retry_after
        self.lock = threading.RLock()
        self.wake = threading.Event()
        self.disk_usage = shutil.disk_usage
        self.timeout = 10

    # -- settings
    def settings(self):
        rows = {r["type"]: r for r in self.store.q("SELECT * FROM alert_settings")}

        def load(t):
            try:
                return json.loads(rows[t]["params"] or "{}") if t in rows else {}
            except ValueError:
                return {}
        g = load("_global")
        out = {"global": {k: g.get(k, spec[0]) for k, spec in ALERT_GLOBAL.items()}, "types": {}}
        for t, (label, on, params, resolves) in ALERT_TYPES.items():
            p = load(t)
            out["types"][t] = {
                "label": label, "resolves": resolves,
                "enabled": bool(rows[t]["enabled"]) if t in rows and rows[t]["enabled"] is not None else on,
                "params": {k: p.get(k, spec[0]) for k, spec in params.items()},
                "limits": {k: [spec[1], spec[2]] for k, spec in params.items()},
            }
        return out

    def update_settings(self, j):
        """Validates and stores a partial settings update
        {global: {...}, types: {id: {enabled, params}}}. Raises ValueError."""
        if not isinstance(j, dict):
            raise ValueError("bad json")
        cur = self.settings()
        writes = []
        g = j.get("global")
        if g is not None:
            if not isinstance(g, dict):
                raise ValueError("global must be an object")
            new = dict(cur["global"])
            for k, v in g.items():
                if k not in ALERT_GLOBAL:
                    raise ValueError("unknown setting %s" % k)
                try:
                    new[k] = _clean_param(ALERT_GLOBAL[k], v)
                except ValueError as e:
                    raise ValueError("%s: %s" % (k, e))
            writes.append(("_global", None, json.dumps(new)))
        ts = j.get("types") or {}
        if not isinstance(ts, dict):
            raise ValueError("types must be an object")
        disabled = []
        for t, v in ts.items():
            if t not in ALERT_TYPES or not isinstance(v, dict):
                raise ValueError("unknown alert type %s" % t)
            c = cur["types"][t]
            en = c["enabled"]
            if "enabled" in v:
                if not isinstance(v["enabled"], bool):
                    raise ValueError("enabled must be true or false")
                en = v["enabled"]
            params = dict(c["params"])
            for k, pv in (v.get("params") or {}).items():
                spec = ALERT_TYPES[t][2].get(k)
                if not spec:
                    raise ValueError("unknown parameter %s.%s" % (t, k))
                try:
                    params[k] = _clean_param(spec, pv)
                except ValueError as e:
                    raise ValueError("%s.%s: %s" % (t, k, e))
            if t == "summary" and not params["at"]:
                raise ValueError("summary.at: time must be HH:MM")
            writes.append((t, 1 if en else 0, json.dumps(params)))
            if not en:
                disabled.append(t)
        for t, en, p in writes:
            self.store.q("INSERT INTO alert_settings (type, enabled, params) VALUES (?,?,?)"
                         " ON CONFLICT(type) DO UPDATE SET enabled=excluded.enabled, params=excluded.params",
                         (t, en, p))
        # A disabled type forgets its open conditions: no stale "resolved"
        # when it is switched on again.
        for t in disabled:
            self.store.q("DELETE FROM alert_state WHERE type=?", (t,))
        return self.settings()

    def webhook(self, typ=None):
        """Webhook URL for `typ` (per-type override, else the default), or
        "". Read on every send so a new secret works without a restart."""
        for name in ([WEBHOOK_FILE + "." + typ] if typ else []) + [WEBHOOK_FILE]:
            u = read_secret(os.path.join(self.cfg.secrets, name))
            if u:
                p = urllib.parse.urlsplit(u)
                if p.scheme in ("https", "http") and p.netloc:
                    return u
        return ""

    def overview(self):
        s = self.settings()
        for t in s["types"]:
            s["types"][t]["override"] = bool(read_secret(os.path.join(self.cfg.secrets, WEBHOOK_FILE + "." + t)))
        s["webhook"] = bool(self.webhook())
        s["include_text"] = self.cfg.alert_include_text
        s["base_url"] = self.cfg.base_url
        s["rate"] = {"max": self.cfg.alert_max_posts, "minutes": self.cfg.alert_window_min}
        s["log"] = self.store.q("SELECT t, type, subject, kind, title, status, detail FROM alert_log"
                                " ORDER BY id DESC LIMIT 50")
        s["active"] = self.store.q("SELECT type, key, since, notified FROM alert_state"
                                   " WHERE active=1 AND type != '_kv' ORDER BY since DESC")
        return s

    # -- small persistent key/value (high-water marks, last boot ids)
    def kv(self, k, default=None):
        r = self.store.q("SELECT info FROM alert_state WHERE key=?", ("kv:" + k,))
        if not r:
            return default
        try:
            return json.loads(r[0]["info"])
        except (TypeError, ValueError):
            return default

    def set_kv(self, k, v):
        self.store.q("INSERT INTO alert_state (key, type, info) VALUES (?, '_kv', ?)"
                     " ON CONFLICT(key) DO UPDATE SET info=excluded.info", ("kv:" + k, json.dumps(v)))

    # -- sending
    def log(self, now, typ, subject, kind, title, status, detail=""):
        self.store.q("INSERT INTO alert_log (t, type, subject, kind, title, status, detail) VALUES (?,?,?,?,?,?,?)",
                     (int(now), typ, subject, kind, title[:200], status, (detail or "")[:200]))

    def payload(self, typ, title, fields=(), text=None, resolved=False, now=None):
        e = {"title": ("Resolved: " if resolved else "") + title[:240], "color": ALERT_COLOR,
             "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now or time.time())),
             "footer": {"text": "home hub | " + ALERT_TYPES.get(typ, (typ,))[0]}}
        f = [{"name": str(k)[:256], "value": (str(v) or "-")[:1024], "inline": True} for k, v in fields if v is not None]
        if f:
            e["fields"] = f[:10]
        if self.cfg.base_url:
            e["url"] = self.cfg.base_url
        if text and self.cfg.alert_include_text:
            e["description"] = text[:1000]
        # allowed_mentions: names from the mesh could contain @everyone.
        return {"username": "Home hub", "embeds": [e], "allowed_mentions": {"parse": []}}

    def _http(self, url, body):
        """(status, retry_after seconds). Never raises; never logs the URL."""
        req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST",
                                     headers={"Content-Type": "application/json", "User-Agent": "homehub/" + VERSION})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                return r.status, 0
        except urllib.error.HTTPError as e:
            retry = 0.0
            if e.code == 429:
                try:
                    retry = float(json.loads(e.read(4096) or b"{}").get("retry_after", 0))
                except (ValueError, AttributeError, OSError):
                    retry = 0.0
                if not retry:
                    try:
                        retry = float(e.headers.get("Retry-After", "") or 0)
                    except ValueError:
                        retry = 0.0
                retry = max(1.0, min(retry or 5.0, 3600.0))
            return e.code, retry
        except (OSError, ValueError) as e:
            return 0, type(e).__name__

    def post(self, typ, body):
        """Sends one message. Returns (status, detail); status is sent,
        failed, ratelimited or no_webhook."""
        url = self.webhook(typ)
        if not url:
            return "no_webhook", "no webhook configured"
        now = time.time()
        if now < self.blocked_until:
            return "ratelimited", "Discord asked to wait %ds" % (self.blocked_until - now)
        window = self.cfg.alert_window_min * 60
        while self.sent and self.sent[0] <= now - window:
            self.sent.popleft()
        if len(self.sent) >= self.cfg.alert_max_posts:
            return "ratelimited", "over %d posts in %d min" % (self.cfg.alert_max_posts, self.cfg.alert_window_min)
        self.sent.append(now)
        for attempt in (0, 1):
            code, retry = self._http(url, body)
            if 200 <= code < 300:
                return "sent", ""
            if code == 429:
                if attempt == 0 and retry <= 5:
                    time.sleep(retry)
                    continue
                self.blocked_until = time.time() + retry
                return "ratelimited", "Discord 429, retry after %ds" % retry
            return "failed", ("HTTP %d" % code) if code else ("no answer (%s)" % retry)
        return "failed", "Discord 429"

    def send_test(self, typ=None):
        if typ is not None and typ not in ALERT_TYPES:
            raise ValueError("unknown alert type")
        now = time.time()
        title = "Test alert from the home hub"
        st, detail = self.post(typ, self.payload(typ or "test", title, [("Nodes", len(self.cfg.nodes))], now=now))
        self.log(now, typ or "test", "", "test", title, st, detail)
        return st, detail

    # -- alert primitives
    def _state(self, key):
        r = self.store.q("SELECT * FROM alert_state WHERE key=?", (key,))
        return r[0] if r else None

    def _blocked(self, now, g):
        return in_quiet(now, g["quiet_start"], g["quiet_end"])

    def cond(self, typ, subject, active, title, fields=(), resolved_title=None, now=None, g=None, cooldown=None):
        """Level-triggered alert `typ` for `subject`. `cooldown` (seconds)
        overrides the global / per-type hold-back after a resolve."""
        now = int(now if now is not None else time.time())
        g = g or self.settings()["global"]
        key = "%s:%s" % (typ, subject)
        st = self._state(key)
        if active:
            if not st or not st["active"]:
                self.store.q("INSERT INTO alert_state (key, type, active, notified, since, deferred) VALUES (?,?,1,0,?,'')"
                             " ON CONFLICT(key) DO UPDATE SET active=1, notified=0, since=excluded.since, deferred=''",
                             (key, typ, now))
                st = self._state(key)
            if st["notified"]:
                return
            why = None
            cd = cooldown if cooldown is not None else ALERT_COOLDOWN.get(typ, g["cooldown_min"] * 60)
            if st["cleared"] and now - st["cleared"] < cd:
                why = "cooldown"
            elif st["last_sent"] and now - st["last_sent"] < ALERT_MIN_GAP.get(typ, 0):
                why = "cooldown"
            elif self._blocked(now, g):
                why = "quiet"
            if why:
                status, detail = why, ""
            else:
                status, detail = self.post(typ, self.payload(typ, title, fields, now=now))
            if status == "sent":
                self.store.q("UPDATE alert_state SET notified=1, last_sent=? WHERE key=?", (now, key))
                self.log(now, typ, subject, "fire", title, status)
            elif st["deferred"] != status:
                # Logged once per state, not every minute while it waits.
                self.store.q("UPDATE alert_state SET deferred=? WHERE key=?", (status, key))
                self.log(now, typ, subject, "fire", title, status, detail)
        elif st and st["active"]:
            self.store.q("UPDATE alert_state SET active=0, cleared=? WHERE key=?", (now, key))
            if st["notified"] and ALERT_TYPES[typ][3] and resolved_title:
                if self._blocked(now, g):
                    self.log(now, typ, subject, "resolve", resolved_title, "quiet")
                else:
                    status, detail = self.post(typ, self.payload(typ, resolved_title, fields, resolved=True, now=now))
                    self.log(now, typ, subject, "resolve", resolved_title, status, detail)

    def event(self, typ, subject, title, fields=(), text=None, now=None, g=None):
        """One-shot alert; repeats of `subject` within the cooldown are dropped."""
        now = int(now if now is not None else time.time())
        g = g or self.settings()["global"]
        key = "%s:%s" % (typ, subject)
        st = self._state(key)
        if st and st["last_sent"] and now - st["last_sent"] < g["cooldown_min"] * 60:
            return "cooldown"
        if self._blocked(now, g):
            status, detail = "quiet", ""
        else:
            status, detail = self.post(typ, self.payload(typ, title, fields, text=text, now=now))
        self.log(now, typ, subject, "event", title, status, detail)
        if status == "sent":
            self.store.q("INSERT INTO alert_state (key, type, last_sent) VALUES (?,?,?)"
                         " ON CONFLICT(key) DO UPDATE SET last_sent=excluded.last_sent", (key, typ, now))
        return status

    def _resolve_missing(self, typ, current, now, g, title_of):
        """Clears every active `typ` condition whose subject is not in `current`."""
        for r in self.store.q("SELECT key FROM alert_state WHERE type=? AND active=1", (typ,)):
            subj = r["key"][len(typ) + 1:]
            if subj not in current:
                self.cond(typ, subj, False, "", resolved_title=title_of(subj), now=now, g=g)

    # -- evaluation
    def kick(self):
        self.wake.set()

    def run(self):
        while True:
            try:
                self.evaluate()
            except Exception as e:     # one bad check must not stop the others
                sys.stderr.write("alerts: %s: %s\n" % (type(e).__name__, e))
            self.wake.wait(60)
            self.wake.clear()

    def start(self):
        threading.Thread(target=self.run, name="alerts", daemon=True).start()

    def evaluate(self, now=None):
        now = int(now if now is not None else time.time())
        with self.lock:
            s = self.settings()
            g, T = s["global"], s["types"]
            for name, fn in (("offline", self._offline), ("boots", self._boots), ("battery", self._battery),
                             ("mailbox", self._mailbox), ("messages", self._messages), ("spam", self._spam),
                             ("radio", self._radio), ("repeaters", self._repeaters), ("anon", self._anon),
                             ("lan_link", self._lan_link), ("disk", self._disk), ("summary", self._summary)):
                try:
                    fn(now, g, T)
                except Exception as e:
                    sys.stderr.write("alerts: %s: %s: %s\n" % (name, type(e).__name__, e))
            self.store.q("DELETE FROM alert_log WHERE id <= (SELECT MAX(id) FROM alert_log) - ?", (ALERT_LOG_KEEP,))

    def _status(self, node):
        res = (self.poller.results if self.poller else {}).get(node)
        return res["body"] if res and res.get("code") == 200 and isinstance(res.get("body"), dict) else {}

    def _offline(self, now, g, T):
        t = T["offline"]
        stats = {r["node"]: r["last_post"] for r in self.store.q("SELECT node, last_post FROM node_stats")}
        last_stat = {r["node"]: r["t"] for r in self.store.q("SELECT node, MAX(received) t FROM home_stats GROUP BY node")}
        for n in self.cfg.nodes:
            res = (self.poller.results if self.poller else {}).get(n)
            seen = [x for x in (stats.get(n), last_stat.get(n), res and res.get("code") == 200 and res.get("at")) if x]
            if not seen:
                continue           # never heard from: not configured yet, not "offline"
            last = max(seen)
            if not t["enabled"]:
                continue
            # A node that announced a planned WiFi-off is silent on
            # purpose: no alert until that period (plus a margin) is over.
            if planned_silence(self.kv("wifi:" + n), now, last):
                self.cond("offline", n, False, "", [], "%s back online" % n, now, g)
                continue
            self.cond("offline", n, now - last > t["params"]["minutes"] * 60, "%s offline" % n,
                      [("Last heard", _ago(now - last) + " ago")], "%s back online" % n, now, g)

    def _boots(self, now, g, T):
        for n in self.cfg.nodes:
            st = self._status(n)
            boots = [x for x in (st.get("boot"), (self.store.feed(n) or {}).get("boot")) if isinstance(x, int) and x > 0]
            if not boots:
                continue
            boot = max(boots)
            fw = str(st["fw"])[:40] if isinstance(st.get("fw"), str) else None
            prev = self.kv("boot:" + n)
            self.set_kv("boot:" + n, {"boot": boot, "fw": fw or (prev or {}).get("fw")})
            ota = st.get("ota") if st.get("ota") in ("failed", "rolled_back") else None
            if ota and T["firmware"]["enabled"]:
                self.event("firmware", "%s:ota:%s:%d" % (n, ota, boot), "%s: OTA %s" % (n, ota.replace("_", " ")),
                           [("Firmware", fw or "?")], now=now, g=g)
            if not prev or boot <= prev.get("boot", 0):
                continue
            if fw and prev.get("fw") and fw != prev["fw"]:
                if T["firmware"]["enabled"]:
                    self.event("firmware", "%s:%s" % (n, fw), "%s updated to %s" % (n, fw),
                               [("Was", prev["fw"]), ("Boot", boot)], now=now, g=g)
            elif T["reboot"]["enabled"]:
                self.event("reboot", "%s:%d" % (n, boot), "%s rebooted" % n,
                           [("Boot count", boot), ("Starts since last check", boot - prev["boot"])], now=now, g=g)

    def _battery(self, now, g, T):
        for n in self.cfg.nodes:
            rows = self.store.q("SELECT batt_pct, batt_chg FROM home_stats WHERE node=? AND batt_pct IS NOT NULL"
                                " AND received >= ? ORDER BY t DESC LIMIT 1", (n, now - 3600))
            if not rows:
                continue
            pct, chg = rows[0]["batt_pct"], rows[0]["batt_chg"]
            for typ, word in (("batt_low", "low"), ("batt_crit", "critical")):
                t = T[typ]
                if not t["enabled"]:
                    continue
                lim = t["params"]["pct"]
                st = self._state("%s:%s" % (typ, n))
                # 3 points of hysteresis so a reading wobbling around the
                # threshold does not resolve and re-fire.
                active = pct <= lim or bool(st and st["active"] and pct < lim + 3)
                self.cond(typ, n, active, "%s battery %s: %d%%" % (n, word, pct),
                          [("Battery", "%d%%" % pct), ("Threshold", "%d%%" % lim), ("Charge", chg)],
                          "%s battery back to %d%%" % (n, pct), now, g)
            if T["on_batt"]["enabled"]:
                self._on_batt(n, now, g, T["on_batt"]["params"])

    def _on_batt(self, n, now, g, prm):
        """on_batt for node `n`. The home node derives the charge state
        from the battery voltage trend, which wobbles when a charger holds
        a full cell (powerbank, solar), so: the state must hold for
        `reports` consecutive stats reports before it fires and before it
        resolves, a resolve is followed by `rearm_min` minutes in which it
        cannot fire again, and a cell still at >= `hold_mv` that has not
        dropped over those reports does not count as power lost."""
        need = prm["reports"]
        rows = self.store.q("SELECT batt_chg, batt_mv FROM home_stats WHERE node=? AND batt_pct IS NOT NULL"
                            " AND received >= ? ORDER BY t DESC LIMIT ?", (n, now - 3600, need))
        if len(rows) < need:
            return
        st = self._state("on_batt:" + n)
        was_active = bool(st and st["active"])
        dis = [r["batt_chg"] == "discharging" for r in rows]
        if was_active:
            active = any(dis)                   # resolves only after `need` reports off battery
        else:
            mv = [r["batt_mv"] for r in rows if isinstance(r["batt_mv"], (int, float))]
            held = (prm["hold_mv"] > 0 and len(mv) == need and min(mv) >= prm["hold_mv"]
                    and mv[-1] - mv[0] < ON_BATT_DROP_MV)     # rows are newest first
            active = all(dis) and not held and bool(self.store.q(
                "SELECT 1 FROM home_stats WHERE node=? AND batt_chg IN ('charging','full')"
                " AND received >= ? LIMIT 1", (n, now - 7 * 86400)))
        pct = self.store.q("SELECT batt_pct FROM home_stats WHERE node=? AND batt_pct IS NOT NULL"
                           " ORDER BY t DESC LIMIT 1", (n,))[0]["batt_pct"]
        self.cond("on_batt", n, active, "%s is on battery (external power lost)" % n, [("Battery", "%d%%" % pct)],
                  "%s has external power again" % n, now, g, cooldown=prm["rearm_min"] * 60)

    def _mailbox(self, now, g, T):
        # Needs firmware that reports "mbox": {"n": stored, "away": bool} in
        # GET /status; nothing happens with older firmware.
        for n in self.cfg.nodes:
            mb = self._status(n).get("mbox")
            if not isinstance(mb, dict) or not isinstance(mb.get("n"), int):
                continue
            prev = self.kv("mbox:" + n)
            self.set_kv("mbox:" + n, mb["n"])
            if T["mailbox"]["enabled"] and prev is not None and mb["n"] > prev and mb.get("away") is True:
                self.event("mailbox", "%s:%d" % (n, mb["n"]), "%s: new DM stored for you" % n,
                           [("Waiting", mb["n"])], now=now, g=g)
            fb = mb.get("fallback")
            if T["lan_link"]["enabled"] and isinstance(fb, bool):
                self.cond("lan_link", n + ":fallback", fb, "%s: mailbox using the mesh fallback" % n, [],
                          "%s: mailbox back on the LAN link" % n, now, g)

    def _messages(self, now, g, T):
        hwm = self.kv("msg_hwm")
        top = self.store.q("SELECT COALESCE(MAX(rowid), 0) m FROM events")[0]["m"]
        if hwm is None or not T["mention"]["enabled"]:
            self.set_kv("msg_hwm", top)
            return
        rows = self.store.q("SELECT rowid id, eid, type, channel, ident, peer_key, sender, text, received FROM events"
                            " WHERE rowid > ? AND type IN ('chan', 'dm') ORDER BY rowid LIMIT 200", (hwm,))
        names = self.cfg.me_names()
        spam_n = [r["rule"] for r in self.store.spam_rules(self.cfg, "name")]
        spam_t = [r["rule"] for r in self.store.spam_rules(self.cfg, "text")]
        sent = 0
        for r in rows:
            hwm = r["id"]
            if r["type"] == "dm":
                title = "DM to %s from %s" % (r["ident"], r["sender"] or "?")
                fields = [("From key", (r["peer_key"] or "")[:8] or "?")]
            elif mentions_any(r["text"], names) and not any(spam_rule_matches(x, r["sender"]) for x in spam_n) \
                    and not any(text_rule_matches(x, r["text"]) for x in spam_t) and not self._is_resend(r):
                title = "Mention in %s by %s" % (r["channel"], r["sender"] or "?")
                fields = []
            else:
                continue
            self.event("mention", r["eid"], title, fields, text=r["text"], now=now, g=g)
            sent += 1
            if sent >= EVENTS_PER_TICK:
                break
        self.set_kv("msg_hwm", hwm)

    def _is_resend(self, r):
        """True when chan event `r` is a re-send of an earlier copy (see
        fold_messages), so it alerts once per group. Approximates the
        group start by any earlier copy in the window."""
        k = fold_key(r["channel"], r["sender"], r["text"])
        prev = self.store.q("SELECT channel, sender, text FROM events WHERE type='chan' AND channel=?"
                            " AND rowid < ? AND received >= ?", (r["channel"], r["id"], r["received"] - FOLD_WINDOW))
        return any(fold_key(p["channel"], p["sender"], p["text"]) == k for p in prev)

    def _spam(self, now, g, T):
        t = T["spam"]
        if not t["enabled"]:
            return
        rows = self.store.q("SELECT sender, text FROM events WHERE type='chan' AND received >= ?", (now - 600,))
        rules = [(r["rule"], r["kind"]) for r in self.store.spam_rules(self.cfg, "name") + self.store.spam_rules(self.cfg, "text")]
        hits, n = {}, 0
        for r in rows:
            m = [rule for rule, kind in rules if (spam_rule_matches(rule, r["sender"]) if kind == "name"
                                                  else text_rule_matches(rule, r["text"]))]
            if m:
                n += 1
                for x in m:
                    hits[x] = hits.get(x, 0) + 1
        topr = max(hits, key=hits.get) if hits else None
        self.cond("spam", "all", n > t["params"]["count"], "Spam wave: %d hidden messages in 10 min" % n,
                  [("Top rule", "%s (%d)" % (topr, hits[topr]) if topr else "-")], "Spam wave over", now, g)

    def _radio(self, now, g, T):
        for n in self.cfg.nodes:
            if T["busy"]["enabled"]:
                r = self.store.q("SELECT SUM(dur) d, SUM(rx_air_ms + tx_air_ms) a, COUNT(*) c FROM home_stats"
                                 " WHERE node=? AND received >= ?", (n, now - 900 - 60))[0]
                if r["d"] and r["d"] >= 600:
                    busy = r["a"] / (r["d"] * 10.0)
                    lim = T["busy"]["params"]["pct"]
                    self.cond("busy", n, busy >= lim, "%s: channel busy %.0f%% for 15 min" % (n, busy),
                              [("Busy", "%.1f%%" % busy), ("Threshold", "%d%%" % lim)],
                              "%s: channel busy back to %.0f%%" % (n, busy), now, g)
            if T["noise"]["enabled"]:
                cur = self.store.q("SELECT AVG(noise_avg) v FROM home_stats WHERE node=? AND noise_n > 0"
                                   " AND received >= ?", (n, now - 900))[0]["v"]
                base = [r["noise_avg"] for r in self.store.q(
                    "SELECT noise_avg FROM home_stats WHERE node=? AND noise_n > 0 AND received >= ? AND received < ?",
                    (n, now - 86400, now - 900))]
                med = _median(base)
                if cur is None or med is None or len(base) < 24:
                    continue
                d = T["noise"]["params"]["db"]
                self.cond("noise", n, cur - med > d, "%s: noise floor up %.0f dB" % (n, cur - med),
                          [("Now", "%.1f dBm" % cur), ("24 h median", "%.1f dBm" % med)],
                          "%s: noise floor back to %.0f dBm" % (n, cur), now, g)

    def _repeaters(self, now, g, T):
        hwm = self.kv("rpt_hwm")
        if hwm is None or not T["rpt_new"]["enabled"]:
            self.set_kv("rpt_hwm", now)
        else:
            rows = self.store.q(
                "SELECT m.key, m.name, m.first_seen, (SELECT MIN(hops) FROM node_seen s WHERE s.key=m.key AND s.via_lan=0) hops"
                " FROM mesh_nodes m WHERE m.role=2 AND m.first_seen > ? ORDER BY m.first_seen LIMIT 50", (hwm,))
            sent = 0
            for r in rows:
                hwm = max(hwm, r["first_seen"])
                if r["hops"] is None or r["hops"] > T["rpt_new"]["params"]["hops"] or sent >= EVENTS_PER_TICK:
                    continue
                self.event("rpt_new", r["key"][:8], "New repeater nearby: %s" % (r["name"] or r["key"][:8]),
                           [("Key", r["key"][:8]), ("Hops", r["hops"])], now=now, g=g)
                sent += 1
            self.set_kv("rpt_hwm", hwm)
        t = T["rpt_lost"]
        if not t["enabled"]:
            return
        silent = now - t["params"]["hours"] * 3600
        cur = {}
        for r in self.store.q("SELECT key, name, last_seen FROM mesh_nodes WHERE role=2 AND first_seen <= ?"
                              " AND last_seen < ? AND last_seen >= ?",
                              (now - REPEATER_KNOWN_DAYS * 86400, silent, silent - 3 * 86400)):
            cur[r["key"][:8]] = r
            self.cond("rpt_lost", r["key"][:8], True, "Repeater %s not heard for %s" % (r["name"] or r["key"][:8],
                      _ago(now - r["last_seen"])), [("Key", r["key"][:8])], None, now, g)
        for r in self.store.q("SELECT key FROM alert_state WHERE type='rpt_lost' AND active=1"):
            k = r["key"][len("rpt_lost:"):]
            if k in cur:
                continue
            m = self.store.q("SELECT name, last_seen FROM mesh_nodes WHERE substr(key,1,8)=? AND role=2", (k,))
            if m and m[0]["last_seen"] >= silent:
                self.cond("rpt_lost", k, False, "", resolved_title="Repeater %s heard again" % (m[0]["name"] or k),
                          now=now, g=g)

    def _anon(self, now, g, T):
        t = T["anon"]
        if not t["enabled"]:
            return
        lim = t["params"]["per_hour"]
        cur = {}
        for r in self.store.q("SELECT pub, dest, MAX(n) n FROM (SELECT pub, dest, hour, SUM(n) n FROM anon_hourly"
                              " WHERE hour >= ? GROUP BY pub, dest, hour) GROUP BY pub, dest HAVING MAX(n) >= ?",
                              (now // 3600 * 3600 - 3600, lim)):
            subj = "%s>%02x" % (r["pub"][:8], r["dest"])
            cur[subj] = r
            self.cond("anon", subj, True, "Repeated anonymous logins: %s to %02x" % (r["pub"][:8], r["dest"]),
                      [("Sender", r["pub"][:8]), ("Target hash", "%02x" % r["dest"]), ("Per hour", r["n"])], None, now, g)
        self._resolve_missing("anon", cur, now, g, lambda s: "Anonymous logins %s stopped" % s)

    def _lan_link(self, now, g, T):
        t = T["lan_link"]
        if not t["enabled"]:
            return
        win = t["params"]["minutes"] * 60
        for n in self.cfg.nodes:
            had = self.store.q("SELECT SUM(lan_rx) x FROM home_stats WHERE node=? AND received >= ? AND received < ?",
                               (n, now - 86400, now - win))[0]["x"]
            r = self.store.q("SELECT SUM(dur) d, SUM(lan_rx) x FROM home_stats WHERE node=? AND received >= ?",
                             (n, now - win))[0]
            if not had or not r["d"] or r["d"] < win * 0.6:
                continue
            self.cond("lan_link", n, r["x"] == 0, "%s: no LAN link traffic for %s" % (n, _ago(win)),
                      [("Received over LAN (24 h before)", had)], "%s: LAN link traffic again" % n, now, g)

    def _disk(self, now, g, T):
        t = T["disk"]
        if not t["enabled"]:
            return
        d = os.path.dirname(os.path.abspath(self.cfg.db))
        u = self.disk_usage(d)
        free = 100.0 * u.free / u.total if u.total else 100.0
        size = sum(os.path.getsize(self.cfg.db + x) for x in ("", "-wal") if os.path.exists(self.cfg.db + x))
        self.cond("disk", "hub", free < t["params"]["free_pct"], "Hub disk space low: %.0f%% free" % free,
                  [("Free", "%.1f GB (%.0f%%)" % (u.free / 1e9, free)), ("Database", "%.1f MB" % (size / 1e6))],
                  "Hub disk space back to %.0f%% free" % free, now, g)

    def _summary(self, now, g, T):
        t = T["summary"]
        if not t["enabled"]:
            return
        at = _hhmm_min(t["params"]["at"])
        lt = time.localtime(now)
        m = lt.tm_hour * 60 + lt.tm_min
        day = time.strftime("%Y-%m-%d", lt)
        # Sent once per day, within 2 hours of the set time (a hub that
        # was down all morning does not send yesterday's summary at night).
        if at is None or not at <= m < at + 120 or self.kv("summary_day") == day:
            return
        self.set_kv("summary_day", day)
        since = now - 86400
        msgs = self.store.q("SELECT type, COUNT(*) n FROM events WHERE received >= ? GROUP BY type", (since,))
        cnt = {r["type"]: r["n"] for r in msgs}
        heard = self.store.q("SELECT COUNT(*) n, SUM(first_seen >= ?) new FROM mesh_nodes WHERE last_seen >= ?",
                             (since, since))[0]
        alerts = self.store.q("SELECT COUNT(*) n FROM alert_log WHERE t >= ? AND status='sent' AND kind != 'test'",
                              (since,))[0]["n"]
        fields = [("Channel msgs", cnt.get("chan", 0)), ("DMs", cnt.get("dm", 0)),
                  ("Nodes heard", "%d (%d new)" % (heard["n"] or 0, heard["new"] or 0)), ("Alerts sent", alerts)]
        for n in list(self.cfg.nodes)[:5]:
            b = battery_status(self.store, n, self.cfg.batt_low_pct, now)
            off = self._state("offline:" + n)
            fields.append((n, ("offline" if off and off["active"] else "online") +
                           (", %d%% %s" % (b["pct"], b["charge"]) if b and b["pct"] is not None else "")))
        self.event("summary", day, "Daily summary " + day, fields, now=now, g=g)


class Hub:
    def __init__(self, cfg, store, poller=None):
        self.cfg = cfg
        self.store = store
        self.poller = poller
        self.fails = {}   # ip -> (count, first_at), login throttle
        self.flock = threading.Lock()
        pw = read_secret(cfg.ui_password_file)
        if not pw:
            raise SystemExit("UI password file missing: %s (run: homehub.py init)" % cfg.ui_password_file)
        self.pw_salt, self.pw_hash = hash_password(pw)
        self.alerter = Alerter(cfg, store, poller)
        self.rcache = ResponseCache()
        self.warmer = None      # CacheWarmer, started by main()
        self.compute_lock = threading.Lock()    # one background rollup computation at a time

    def check_password(self, pw):
        return hmac.compare_digest(hash_password(pw, self.pw_salt)[1], self.pw_hash)

    def throttled(self, ip):
        with self.flock:
            c, t0 = self.fails.get(ip, (0, time.time()))
            if time.time() - t0 > 600:
                self.fails.pop(ip, None)
                return False
            return c >= 10

    def failed(self, ip):
        with self.flock:
            c, t0 = self.fails.get(ip, (0, time.time()))
            self.fails[ip] = (c + 1, t0)


def mesh_diff(nodes, a, b):
    """Splits a merged node list into heard only by a, only by b, and by
    both (with both sides' signal), for the diff view."""
    out = {"a": a, "b": b, "only_a": [], "only_b": [], "both": []}
    for n in nodes:
        sides = {s["observer"]: s for s in n["seen"]}
        sa, sb = sides.get(a), sides.get(b)
        row = {k: n[k] for k in ("key", "name", "role", "last_seen", "lat", "lon")}
        if sa and sb:
            row["a_side"], row["b_side"] = sa, sb
            ra, rb = sa["best_rssi"], sb["best_rssi"]
            row["delta"] = (ra - rb) if ra is not None and rb is not None else None
            out["both"].append(row)
        elif sa:
            row["a_side"] = sa
            out["only_a"].append(row)
        elif sb:
            row["b_side"] = sb
            out["only_b"].append(row)
    out["both"].sort(key=lambda r: -(abs(r["delta"]) if r["delta"] is not None else -1))
    return out


def mesh_overlap(nodes, observers):
    """Overlap of N home nodes over a merged node list (Store.mesh_nodes):
    per home node how many nodes it hears and how many only it hears, how
    many nodes are heard by k of the N home nodes, and per node which home
    nodes heard it (k = len(by)) with each one's best signal."""
    observers = list(observers)
    homes = {o: {"name": o, "heard": 0, "only": 0} for o in observers}
    buckets = {k: 0 for k in range(1, len(observers) + 1)}
    rows = []
    for n in nodes:
        sides = {s["observer"]: s for s in n["seen"] if s["observer"] in homes}
        if not sides:
            continue
        k = len(sides)
        buckets[k] += 1
        for o in sides:
            homes[o]["heard"] += 1
        if k == 1:
            homes[next(iter(sides))]["only"] += 1
        rssi = {o: s["best_rssi"] for o, s in sides.items() if s["best_rssi"] is not None}
        best = max(rssi, key=rssi.get) if rssi else None
        row = {x: n[x] for x in ("key", "name", "role", "last_seen", "lat", "lon")}
        row.update({"k": k, "by": sorted(sides), "best": best,
                    "sides": {o: {x: s.get(x) for x in ("best_rssi", "best_snr", "hops", "last_seen", "scope",
                                                         "route", "tcode", "via_lan")}
                              for o, s in sides.items()}})
        rows.append(row)
    rows.sort(key=lambda r: (r["k"], -(r["last_seen"] or 0)))
    return {"observers": observers, "n": len(observers), "total": len(rows),
            "homes": [homes[o] for o in observers],
            "buckets": [{"k": k, "n": v} for k, v in sorted(buckets.items())], "nodes": rows}


def home_overview(store, cfg, alerter, results, now=None):
    """Status summary per home node for the Homes tab: reachability (last
    heard over any path), what the node's GET /status reports (firmware,
    reset reason, OTA result, mailbox; older firmware leaves them out),
    battery with time to empty, LAN link traffic in the last hour, the
    region scope it hears most and its active alerts."""
    now = int(now or time.time())
    stats = {r["node"]: r for r in store.q("SELECT * FROM node_stats")}
    last_stat = {r["node"]: r["t"] for r in store.q("SELECT node, MAX(received) t FROM home_stats GROUP BY node")}
    link = {r["node"]: r for r in store.q(
        "SELECT node, SUM(lan_rx) rx, SUM(lan_tx) tx, SUM(dur) d FROM home_stats WHERE received >= ? GROUP BY node",
        (now - 3600,))}
    region = {}
    for r in store.q("SELECT observer, scope, COUNT(*) n FROM node_obs WHERE received >= ? AND source='push'"
                     " AND via_lan=0 AND scope IS NOT NULL AND scope NOT IN ('none','unknown')"
                     " GROUP BY 1, 2 ORDER BY n DESC", (now - 7 * 86400,)):
        region.setdefault(r["observer"], r["scope"])
    active = store.q("SELECT type, key, since FROM alert_state WHERE active=1 AND type != '_kv'")
    planned = {}
    for r in store.q("SELECT key, info FROM alert_state WHERE type='_kv' AND key LIKE 'kv:wifi:%'"):
        try:
            planned[r["key"][len("kv:wifi:"):]] = json.loads(r["info"])
        except (TypeError, ValueError):
            pass
    out = []
    for n in cfg.nodes.values():
        res = results.get(n.name)
        body = res["body"] if res and res.get("code") == 200 and isinstance(res.get("body"), dict) else {}
        seen = [x for x in ((stats.get(n.name) or {}).get("last_post"), last_stat.get(n.name),
                            res and res.get("code") == 200 and res.get("at")) if x]
        last = max(seen) if seen else None
        lk = link.get(n.name)
        mb = body.get("mbox") if isinstance(body.get("mbox"), dict) else None
        out.append({
            "name": n.name, "last_seen": last,
            "online": last is not None and now - last <= ONLINE_SECS,
            # Planned WiFi-off the node announced and is still inside
            # ({"reason", "since", "until"}), or None.
            "wifi_off": planned_silence(planned.get(n.name), now, last),
            "api": bool(n.api_url and n.api_token), "poll": res,
            "fw": str(body["fw"])[:40] if isinstance(body.get("fw"), str) else None,
            "reset": str(body["reset"])[:16] if isinstance(body.get("reset"), str) else None,
            "ota": str(body["ota"])[:16] if isinstance(body.get("ota"), str) else None,
            "boot": body.get("boot") if isinstance(body.get("boot"), int) else None,
            "mbox": mb,
            # Powerbank keep-alive mode and power losses since boot (keepalive.h).
            "ka": str(body["ka"])[:24] if isinstance(body.get("ka"), str) else None,
            "pwrloss": body["pwrloss"] if isinstance(body.get("pwrloss"), int) else None,
            "battery": battery_status(store, n.name, cfg.batt_low_pct, now),
            "link": {"rx": lk["rx"] or 0, "tx": lk["tx"] or 0, "secs": lk["d"] or 0} if lk else None,
            "region": body["region"] if isinstance(body.get("region"), str) else region.get(n.name),
            "alerts": [{"type": a["type"], "key": a["key"], "since": a["since"]} for a in active
                       if alert_subject_home(a["key"].split(":", 1)[-1], [n.name]) == n.name],
        })
    return out


# Windows of the Homes tab (days) and the bucket size each one is drawn
# at: 5-minute rows for up to 3 days, hourly rollups up to 30, days beyond.
HOMES_WINDOWS = (1, 3, 7, 30, 90, 365)


def homes_bucket(days):
    return 300 if days <= 3 else 3600 if days <= 30 else 86400


def traffic_unique(store, names, since, now):
    """Packets the home nodes `names` heard per hour from the hour
    `since` on: {hour: (unique, {node: packets})}. unique counts a packet
    hash several of them heard once, at the highest of their counts.

    traffic_hourly has a row per (node, hour, kind, type, hash), tens of
    thousands per week, and aggregating a whole window takes a second on
    a Raspberry Pi. An hour's result is kept once the hour is over (the
    current hour and the one before still receive parts) and dropped when
    a late part is added to that hour (Store._traffic_new) or rows are
    pruned, so a request only reads the hours not seen before."""
    names = list(names)
    live = now // 3600 * 3600 - 3600
    closed = range(since // 3600 * 3600, live, 3600)
    with store.memo_lock:
        memo = store.uniq_memo.setdefault(tuple(names), {})
        seq = store.uniq_seq
        out = {h: memo[h] for h in closed if h in memo}
    q0 = next((h for h in closed if h not in out), max(live, since))
    w, wa = homes_sql("node", names)
    cols = "".join(", SUM(CASE WHEN node = ? THEN n ELSE 0 END) a%d" % i for i in range(len(names)))
    sums = "".join(", SUM(a%d) a%d" % (i, i) for i in range(len(names)))
    got = {}
    for r in store.q("SELECT hour, SUM(m) u" + sums + " FROM (SELECT hour, MAX(n) m" + cols +
                     " FROM traffic_hourly WHERE hour >= ?" + w + " GROUP BY hour, kind, ptype, hash) GROUP BY hour",
                     tuple(names) + (q0,) + wa):
        got[r["hour"]] = (r["u"], {n: r["a%d" % i] for i, n in enumerate(names) if r["a%d" % i]})
    with store.memo_lock:
        keep = store.uniq_seq == seq       # nothing was written while we read
        for h in closed:
            if h >= q0:
                out[h] = got.get(h, (0, {}))
                if keep:
                    memo[h] = out[h]
    for h, v in got.items():
        if h >= live:
            out[h] = v
    return out


def homes_combined(store, cfg, days, now=None, homes=None):
    """Combined series for the Homes tab over the last `days` days: one
    series per selected home node (all when `homes` is None) on a shared
    time axis, plus totals across the selection.

    `x` holds bucket end times; every per-home list is aligned to it, with
    None where the node sent no stats. Counts (rx, tx, relay, dup, LAN)
    are sums per bucket; duty and rx airtime are percent of the reporting
    time; noise and battery are averages. `unique` counts the packets the
    selection heard once each: per hour a packet hash heard by several
    home nodes counts at the highest of their counts, as in Stats >
    Chattiness. `types` are received packets per payload type summed over
    the selection (not deduplicated). `alerts` / `mailbox` count fired
    alerts and "DM stored while away" events per bucket; the hub keeps no
    mailbox fill history, only those events and the current count in the
    status rows."""
    now = int(now or time.time())
    names = list(homes) if homes is not None else list(cfg.nodes)
    step = homes_bucket(days)
    since = now - days * 86400
    b0 = since // step * step
    x = [b + step for b in range(b0, now // step * step + step, step)]
    bi = {b: i for i, b in enumerate(range(b0, now // step * step + step, step))}
    nb = len(x)
    w, wa = homes_sql("node", names)
    if step == 300:
        rows = store.q("SELECT node, t - 1 t, dur, rx, tx, relay, dup, lan_rx, lan_tx, rx_air_ms, tx_air_ms,"
                       " noise_n, noise_avg * noise_n noise_sum, noise_min, noise_max, types,"
                       " CASE WHEN batt_mv IS NOT NULL THEN 1 ELSE 0 END batt_n, batt_mv batt_sum,"
                       " batt_pct batt_pct_sum FROM home_stats WHERE t > ?" + w, (b0,) + wa)
    else:
        rows = store.q("SELECT node, hour t, dur, rx, tx, relay, dup, lan_rx, lan_tx, rx_air_ms, tx_air_ms,"
                       " noise_n, noise_sum, noise_min, noise_max, types, batt_n, batt_sum, batt_pct_sum"
                       " FROM home_hourly WHERE hour >= ?" + w, (b0,) + wa)
    sums = ("dur", "rx", "tx", "relay", "dup", "lan_rx", "lan_tx", "rx_air_ms", "tx_air_ms",
            "noise_n", "noise_sum", "batt_n", "batt_sum", "batt_pct_sum")
    acc = {n: [None] * nb for n in names}
    types = {}
    type_home = {n: [0] * 16 for n in names}
    for r in rows:
        i = bi.get(r["t"] // step * step)
        if i is None or r["node"] not in acc:
            continue
        a = acc[r["node"]][i]
        if a is None:
            a = acc[r["node"]][i] = dict.fromkeys(sums, 0)
            a["noise_min"] = a["noise_max"] = None
        for k in sums:
            a[k] += r[k] or 0
        for k, f in (("noise_min", min), ("noise_max", max)):
            if r[k] is not None:
                a[k] = r[k] if a[k] is None else f(a[k], r[k])
        try:
            for ti, v in enumerate(json.loads(r["types"] or "[]")[:16]):
                v = int(v)
                if v:
                    types.setdefault(ti, [0] * nb)[i] += v
                    type_home[r["node"]][ti] += v
        except (ValueError, TypeError):
            pass

    def series(n):
        out = {k: [None] * nb for k in ("rx", "tx", "relay", "dup", "lan_rx", "lan_tx", "duty", "rx_air",
                                         "noise_avg", "noise_min", "noise_max", "batt_mv", "batt_pct")}
        for i, a in enumerate(acc[n]):
            if a is None:
                continue
            for k in ("rx", "tx", "relay", "dup", "lan_rx", "lan_tx"):
                out[k][i] = a[k]
            out["duty"][i] = _duty(a["tx_air_ms"], a["dur"])
            out["rx_air"][i] = _duty(a["rx_air_ms"], a["dur"])
            if a["noise_n"]:
                out["noise_avg"][i] = round(a["noise_sum"] / a["noise_n"], 1)
                out["noise_min"][i], out["noise_max"][i] = a["noise_min"], a["noise_max"]
            if a["batt_n"]:
                out["batt_mv"][i] = round(a["batt_sum"] / a["batt_n"])
                out["batt_pct"][i] = round(a["batt_pct_sum"] / a["batt_n"])
        return out

    per = {n: series(n) for n in names}
    total = {}
    for k in ("rx", "tx", "relay", "dup", "lan_rx", "lan_tx"):
        total[k] = [None if all(per[n][k][i] is None for n in names) else sum(per[n][k][i] or 0 for n in names)
                    for i in range(nb)]

    # Unique packets: hourly hash rollups, so buckets are at least an hour.
    ustep = max(step, 3600)
    u0 = since // ustep * ustep
    ux = list(range(u0 + ustep, now // ustep * ustep + 2 * ustep, ustep))
    ui = {b - ustep: i for i, b in enumerate(ux)}
    uniq, u_home = [0] * len(ux), {n: [0] * len(ux) for n in names}
    for h, (u, per_node) in traffic_unique(store, names, u0, now).items():
        i = ui.get(h // ustep * ustep)
        if i is None:
            continue
        uniq[i] += u
        for n, v in per_node.items():
            u_home[n][i] += v

    alerts = {n: [0] * nb for n in names}
    mailbox = {n: [0] * nb for n in names}
    log = []
    for r in store.q("SELECT t, type, subject, kind, title, status FROM alert_log WHERE t >= ? AND kind = 'fire'"
                     " ORDER BY t", (b0,)):
        n = alert_subject_home(r["subject"], names)
        i = bi.get(r["t"] // step * step)
        if n is None or i is None:
            continue
        (mailbox if r["type"] == "mailbox" else alerts)[n][i] += 1
        log.append(dict(r, home=n))

    return {
        "days": days, "step": step, "homes": names, "x": x,
        "limit": eu_band(cfg.radio_mhz),
        "per_home": per, "total": total,
        "unique": {"step": ustep, "x": ux, "total": uniq, "per_home": u_home},
        "types": [{"type": PAYLOAD_TYPES[t], "n": sum(v), "series": v,
                   "per_home": {n: type_home[n][t] for n in names}}
                  for t, v in sorted(types.items(), key=lambda kv: -sum(kv[1]))],
        "alerts": alerts, "mailbox": mailbox, "alert_log": log[-30:][::-1],
        "signal": homes_signal(store, names, days, now),
    }


# Buckets with fewer direct samples than this are drawn as gaps.
SIGNAL_MIN_N = 3


def _pct(v, p):
    """p-th percentile (0..100) of the sorted list v, linear between ranks."""
    if not v:
        return None
    k = (len(v) - 1) * p / 100.0
    lo = int(k)
    hi = min(lo + 1, len(v) - 1)
    return round(v[lo] + (v[hi] - v[lo]) * (k - lo), 1)


def signal_step(days):
    """Bucket size of the received-signal charts: 5 minutes up to a day
    (homes_signal falls back to hourly when that is too sparse), then
    hourly up to 30 days, then daily."""
    return 300 if days <= 1 else 3600 if days <= 30 else 86400


def homes_signal(store, names, days, now, step=None, model=True):
    """Received SNR / RSSI of packets each home node heard directly (no
    hops, not bridged over the LAN), and RSSI margin over the noise floor.

    Samples are node_obs rows (ADVERTs, pushed and snapshot) plus message
    sightings with hops = 0. Per home node and bucket the result holds
    p10 / median / p90 and the sample count `n`; buckets without samples
    are None. Margin uses the noise_avg the same home node reported for
    the same bucket (home_stats for 5-minute buckets, home_hourly
    otherwise), so a bucket without a noise reading has no margin.
    `model` holds signal_model() for the same buckets.

    5-minute buckets are used only when at least half of the non-empty
    ones reach SIGNAL_MIN_N samples; otherwise the day is drawn hourly."""
    if step is None:
        step = signal_step(days)
        if step == 300:
            fine = homes_signal(store, names, days, now, 300, model=False)
            got = [v["n"] for h in fine["per_home"].values() for v in h["rssi"] + h["snr"] if v]
            if got and 2 * sum(n >= SIGNAL_MIN_N for n in got) >= len(got):
                if model:
                    fine["model"] = signal_model(store, names, days, now, 300)
                return fine
            step = 3600
    b0 = (now - days * 86400) // step * step
    starts = list(range(b0, now // step * step + step, step))
    bi = {b: i for i, b in enumerate(starts)}
    nb = len(starts)
    w, wa = homes_sql("observer", names)
    samples = {n: {} for n in names}
    w2, wa2 = homes_sql("node", names)
    # Plain tuples rather than store.q's dicts: 30 days can be thousands
    # of rows and per-row objects dominate the time on a Pi.
    with store.lock:
        cur = store.db.cursor()
        cur.row_factory = None
        rows = cur.execute(
            "SELECT observer, (received - ?) / ?, rssi, snr FROM node_obs WHERE received >= ?" + w +
            " AND hops = 0 AND COALESCE(via_lan, 0) = 0 AND (rssi IS NOT NULL OR snr IS NOT NULL)"
            " UNION ALL SELECT node, (received - ?) / ?, rssi, snr FROM sightings WHERE received >= ?" + w2 +
            " AND hops = 0 AND (rssi IS NOT NULL OR snr IS NOT NULL)",
            (b0, step, b0) + wa + (b0, step, b0) + wa2).fetchall()
    for n, i, rssi, snr in rows:
        if i < nb and n in samples:
            samples[n].setdefault(i, []).append((rssi, snr))
    noise = {n: {} for n in names}
    if step == 300:
        nrows = store.q("SELECT node, t - 1 t, noise_avg * noise_n s, noise_n c FROM home_stats"
                        " WHERE t > ? AND noise_n > 0" + w2, (b0,) + wa2)
    else:
        nrows = store.q("SELECT node, hour t, noise_sum s, noise_n c FROM home_hourly"
                        " WHERE hour >= ? AND noise_n > 0" + w2, (b0,) + wa2)
    for r in nrows:
        i = bi.get(r["t"] // step * step)
        if i is not None and r["node"] in noise:
            a = noise[r["node"]].setdefault(i, [0.0, 0])
            a[0] += r["s"] or 0
            a[1] += r["c"]

    def stats(vals):
        v = sorted(vals)
        return {"p10": _pct(v, 10), "med": _pct(v, 50), "p90": _pct(v, 90), "n": len(v)} if v else None

    per = {}
    for n in names:
        out = {"snr": [None] * nb, "rssi": [None] * nb, "margin": [None] * nb}
        for i, smp in samples[n].items():
            out["snr"][i] = stats([s for _, s in smp if s is not None])
            out["rssi"][i] = stats([r for r, _ in smp if r is not None])
            nz = noise[n].get(i)
            if nz and nz[1]:
                floor = nz[0] / nz[1]
                out["margin"][i] = stats([r - floor for r, _ in smp if r is not None])
        per[n] = out
    return {"step": step, "x": [b + step for b in starts], "min_n": SIGNAL_MIN_N, "per_home": per,
            "model": signal_model(store, names, days, now, step) if model else None}


# ---------------------------------------------------------------------------
# Signal model: "reception vs normal" and home-vs-home differences.
#
# The raw percentiles above mix up three things: which nodes happened to
# talk in a bucket (a weak node showing up pulls the median down), how
# chatty each node is (one node sending 50 packets outweighs ten that
# sent one), and how many samples there are. The model removes the first
# two by comparing every packet with what the same home normally hears
# from the same node, and shows the third as a confidence band.
#
#   baseline(home, node, bucket)  median of the node's samples at that
#       home in the MODEL_BASE_DAYS before the bucket starts (the bucket
#       itself is never part of its own baseline). Nodes with fewer than
#       MODEL_BASE_MIN samples there are left out of that bucket.
#   node deviation  median over the node's samples in the bucket of
#       (value - baseline): one number per node, however chatty.
#   bucket estimate  weighted mean of the node deviations, weight
#       min(sqrt(samples), MODEL_W_CAP), so a busy node counts a bit more
#       but cannot dominate.
#   band  5th..95th percentile of MODEL_BOOT bootstrap estimates that
#       resample the nodes with replacement (90 % interval). Buckets with
#       fewer than MODEL_MIN_NODES nodes get no band.
#   smooth  local-level Kalman filter + RTS smoother over the buckets.
#       Process noise MODEL_Q_PER_H dB^2 per hour of bucket; measurement
#       variance from the bootstrap band, or MODEL_NODE_SD^2 / nodes for
#       buckets without one, so sparse buckets lean on their neighbours
#       and dense ones dominate.
#
# A lasting change (new antenna) shows at full size for the first days
# and then fades as it becomes part of the trailing baseline; the
# home-vs-home chart, which needs no baseline, keeps showing it.

MODEL_BASE_DAYS = 7
MODEL_BASE_MIN = 5
MODEL_W_CAP = 3.0
MODEL_BOOT = 200
MODEL_MIN_NODES = 3
MODEL_Q_PER_H = 0.25
MODEL_NODE_SD = 4.0
# Home-vs-home: buckets with fewer matched packets than this get no band.
PAIR_MIN_N = 3

_BOOT_IDX = {}
_BOOT_MEMO = collections.OrderedDict()
_BOOT_MEMO_MAX = 50000


def _boot_rows(m):
    """MODEL_BOOT resampling index rows for m items, seeded by m so the
    band is the same on every request."""
    rows = _BOOT_IDX.get(m)
    if rows is None:
        import random
        rnd = random.Random(0x5A17 + m)
        rows = _BOOT_IDX[m] = [[int(rnd.random() * m) for _ in range(m)] for _ in range(MODEL_BOOT)]
        if len(_BOOT_IDX) > 512:
            _BOOT_IDX.clear()
    return rows


def _boot_band(kind, vals, wts=None):
    """(lo, hi) 5th / 95th percentile of the bootstrap distribution of the
    weighted mean (kind "mean") or the median (kind "med") of vals.
    Memoised on the inputs: past buckets do not change between requests."""
    key = (kind, tuple(vals), tuple(wts) if wts else None)
    hit = _BOOT_MEMO.get(key)
    if hit is not None:
        return hit
    m = len(vals)
    rows = _boot_rows(m)
    if kind == "mean":
        wd = [v * w for v, w in zip(vals, wts)]
        g1, g2 = wd.__getitem__, wts.__getitem__
        est = sorted(sum(map(g1, r)) / sum(map(g2, r)) for r in rows)
    else:
        g = vals.__getitem__
        h = m // 2
        if m % 2:
            est = sorted(sorted(map(g, r))[h] for r in rows)
        else:
            est = []
            for r in rows:
                s = sorted(map(g, r))
                est.append((s[h - 1] + s[h]) / 2)
            est.sort()
    out = (est[int(0.05 * (MODEL_BOOT - 1))], est[int(math.ceil(0.95 * (MODEL_BOOT - 1)))])
    _BOOT_MEMO[key] = out
    if len(_BOOT_MEMO) > _BOOT_MEMO_MAX:
        _BOOT_MEMO.popitem(last=False)
    return out


def kalman_smooth(est, var, q):
    """Local-level Kalman filter plus Rauch-Tung-Striebel smoother.
    est[i] is a measurement (None = missing) with variance var[i]; q is
    the process variance per step. Returns the smoothed level per index,
    None before the first and after the last measurement."""
    n = len(est)
    idx = [i for i in range(n) if est[i] is not None]
    if not idx:
        return [None] * n
    first, last = idx[0], idx[-1]
    xf, pf, xp, pp = [0.0] * n, [0.0] * n, [0.0] * n, [0.0] * n
    x, p = est[first], var[first]
    for i in range(first, last + 1):
        if i > first:
            p += q
        xp[i], pp[i] = x, p
        if est[i] is not None:
            k = p / (p + var[i])
            x += k * (est[i] - x)
            p *= 1 - k
        xf[i], pf[i] = x, p
    out = [None] * n
    xs = xf[last]
    out[last] = xs
    for i in range(last - 1, first - 1, -1):
        c = pf[i] / pp[i + 1] if pp[i + 1] else 0.0
        xs = xf[i] + c * (xs - xp[i + 1])
        out[i] = xs
    return [None if v is None else round(v, 2) for v in out]


def _direct_samples(store, names, t0, t1):
    """Direct samples with t0 <= received < t1 as tuples
    (home, received, node id, packet id, rssi, snr). Node id is the mesh
    key for ADVERTs, the sender for channel messages and the peer key for
    DMs; packet id is the same at every home that heard the packet."""
    w, wa = homes_sql("o.observer", names)
    w2, wa2 = homes_sql("s.node", names)
    with store.lock:
        cur = store.db.cursor()
        cur.row_factory = None
        return cur.execute(
            "SELECT o.observer, o.received, o.key, o.key || ':' || o.adv_ts, o.rssi, o.snr FROM node_obs o"
            " WHERE o.received >= ? AND o.received < ?" + w + " AND o.hops = 0 AND COALESCE(o.via_lan, 0) = 0"
            " AND (o.rssi IS NOT NULL OR o.snr IS NOT NULL)"
            " UNION ALL SELECT s.node, s.received,"
            " CASE WHEN e.type = 'dm' THEN 'dm:' || COALESCE(e.peer_key, '') ELSE 'ch:' || COALESCE(e.sender, '') END,"
            " 'ev:' || s.ev, s.rssi, s.snr FROM sightings s JOIN events e ON e.rowid = s.ev"
            " WHERE s.received >= ? AND s.received < ?" + w2 + " AND s.hops = 0 AND e.type IN ('chan', 'dm')"
            " AND (s.rssi IS NOT NULL OR s.snr IS NOT NULL)",
            (t0, t1) + wa + (t0, t1) + wa2).fetchall()


def _model_span(store, homes, pairs, step, s0, s1):
    """Per-bucket model inputs for the buckets starting s0..s1 (inclusive):
    ({home: {start: (nodes heard, [(snr dev, weight)], [(rssi dev, weight)])}},
     {(a, b): {start: ([snr a - b], [rssi a - b])}})."""
    nb = (s1 - s0) // step + 1
    base_s = MODEL_BASE_DAYS * 86400
    sel = sorted(set(homes) | {h for p in pairs for h in p})
    rows = _direct_samples(store, sel, s0 - (base_s if homes else 0), s1 + step)
    tracks = {}
    for h, t, node, _, rssi, snr in rows:
        if h in homes:
            tracks.setdefault((h, node), []).append((t, rssi, snr))
    heard = {h: [0] * nb for h in homes}
    devs = {h: {"snr": [[] for _ in range(nb)], "rssi": [[] for _ in range(nb)]} for h in homes}
    for (h, node), tr in tracks.items():
        tr.sort()
        times = [x[0] for x in tr]
        by_b = {}
        for k, x in enumerate(tr):
            i = (x[0] - s0) // step
            if i >= 0:
                by_b.setdefault(i, []).append(k)
        for i in by_b:
            heard[h][i] += 1
        for mi, metric in ((2, "snr"), (1, "rssi")):
            # Sliding sorted window of the trailing baseline samples: each
            # sample is inserted and removed once as the buckets advance.
            win, lo, hi = [], 0, 0
            out = devs[h][metric]
            for i in sorted(by_b):
                bs = s0 + i * step
                nlo = bisect.bisect_left(times, bs - base_s)
                nhi = bisect.bisect_left(times, bs)
                for k in range(hi, nhi):
                    if tr[k][mi] is not None:
                        bisect.insort(win, tr[k][mi])
                for k in range(lo, nlo):
                    if tr[k][mi] is not None:
                        del win[bisect.bisect_left(win, tr[k][mi])]
                lo, hi = nlo, nhi
                m = len(win)
                if m < MODEL_BASE_MIN:
                    continue
                cur = [tr[k][mi] for k in by_b[i] if tr[k][mi] is not None]
                if not cur:
                    continue
                base = win[m // 2] if m % 2 else (win[m // 2 - 1] + win[m // 2]) / 2.0
                out[i].append((round(_median([v - base for v in cur]), 2),
                               min(math.sqrt(len(cur)), MODEL_W_CAP)))
    hres = {h: {s0 + i * step: (heard[h][i], devs[h]["snr"][i], devs[h]["rssi"][i]) for i in range(nb)}
            for h in homes}
    pres = {}
    if pairs:
        pk = {}
        for h, t, node, pid, rssi, snr in rows:
            if t >= s0:
                pk.setdefault(h, {}).setdefault(pid, (t, rssi, snr))
        for a, b in pairs:
            d = {s0 + i * step: ([], []) for i in range(nb)}
            pb = pk.get(b, {})
            for pid, (t, ra, sa) in pk.get(a, {}).items():
                o = pb.get(pid)
                if o is None:
                    continue
                c = d[s0 + (min(t, o[0]) - s0) // step * step]
                if sa is not None and o[2] is not None:
                    c[0].append(round(sa - o[2], 2))
                if ra is not None and o[1] is not None:
                    c[1].append(round(ra - o[1], 2))
            pres[(a, b)] = d
    return hres, pres


# Closed buckets never change (received is the hub clock at ingest), so
# their model inputs are cached per store: only the open bucket and any
# never-seen ones are computed per request.
MODEL_GRACE = 120
_MODEL_CACHE_MAX = 100000


def signal_model(store, names, days, now, step):
    """Reception vs normal per home node, nodes heard directly, and the
    differences between the first selected home and each other one; see
    the comment block above. Bucket starts match homes_signal's."""
    b0 = (now - days * 86400) // step * step
    starts = list(range(b0, now // step * step + step, step))
    nb = len(starts)
    cache = store.__dict__.setdefault("_model_cache", {})
    if len(cache) > _MODEL_CACHE_MAX:
        cache.clear()
    pairs = [(names[0], b) for b in names[1:]]
    keys = [("h", h) for h in names] + [("p",) + p for p in pairs]
    missing = [s for s in starts if any((k, step, s) not in cache for k in keys)]
    got = {}
    z = 1.645
    if missing:
        hres, pres = _model_span(store, names, pairs, step, missing[0], missing[-1])
        for k in keys:
            res = hres[k[1]] if k[0] == "h" else pres[k[1:]]
            for st, v in res.items():
                got[(k, step, st)] = v
                if st + step + MODEL_GRACE <= now:
                    cache[(k, step, st)] = v

    def cell(k, st):
        v = got.get((k, step, st))
        return v if v is not None else cache[(k, step, st)]

    def derived(k, st, fn):
        """fn(cell) for one bucket, kept with the cached closed buckets."""
        ck = (k, step, st, "d")
        v = cache.get(ck)
        if v is None:
            v = fn(cell(k, st))
            if st + step + MODEL_GRACE <= now:
                cache[ck] = v
        return v

    def home_cell(c):
        res = [c[0]]
        for ci in (1, 2):
            dv = sorted(c[ci])
            if not dv:
                res.append(None)
                continue
            vals = [d for d, _ in dv]
            wts = [w for _, w in dv]
            m = len(vals)
            est = round(sum(v * w for v, w in dv) / sum(wts), 2)
            if m >= MODEL_MIN_NODES:
                a, b = _boot_band("mean", vals, wts)
                res.append((est, round(a, 2), round(b, 2), m, max(((b - a) / (2 * z)) ** 2, 0.05)))
            else:
                res.append((est, None, None, m, MODEL_NODE_SD ** 2 / m))
        return res

    def pair_cell(c):
        res = []
        for ci in (0, 1):
            v = sorted(c[ci])
            if not v:
                res.append(None)
            elif len(v) >= PAIR_MIN_N:
                x, y = _boot_band("med", v)
                res.append((round(_median(v), 2), round(x, 2), round(y, 2), len(v), v))
            else:
                res.append((round(_median(v), 2), None, None, len(v), v))
        return res

    q = MODEL_Q_PER_H * step / 3600.0
    per = {}
    for h in names:
        cells = [derived(("h", h), st, home_cell) for st in starts]
        out = {"nodes": [c[0] for c in cells]}
        for ci, metric in ((1, "snr"), (2, "rssi")):
            col = [c[ci] or (None, None, None, 0, 0.0) for c in cells]
            est = [c[0] for c in col]
            var = [c[4] for c in col]
            out[metric] = {"est": est, "lo": [c[1] for c in col], "hi": [c[2] for c in col],
                           "n": [c[3] for c in col], "smooth": kalman_smooth(est, var, q)}
        per[h] = out

    pout = []
    for a, b in pairs:
        cells = [derived(("p", a, b), st, pair_cell) for st in starts]
        res = {"a": a, "b": b}
        for ci, metric in ((0, "snr"), (1, "rssi")):
            col = [c[ci] or (None, None, None, 0, ()) for c in cells]
            tot = sorted(v for c in col for v in c[4])
            summ = None
            if tot:
                summ = {"med": round(_median(tot), 2), "n": len(tot)}
                if len(tot) >= PAIR_MIN_N:
                    x, y = _boot_band("med", tot)
                    summ["lo"], summ["hi"] = round(x, 2), round(y, 2)
            res[metric] = {"med": [c[0] for c in col], "lo": [c[1] for c in col], "hi": [c[2] for c in col],
                           "n": [c[3] for c in col], "all": summ}
        pout.append(res)
    return {"per_home": per, "pairs": pout,
            "params": {"base_days": MODEL_BASE_DAYS, "base_min": MODEL_BASE_MIN, "w_cap": MODEL_W_CAP,
                       "boot": MODEL_BOOT, "min_nodes": MODEL_MIN_NODES, "q_per_h": MODEL_Q_PER_H,
                       "node_sd": MODEL_NODE_SD, "pair_min_n": PAIR_MIN_N}}

# ---------------------------------------------------------------------------
# Antenna / placement change reports

CHANGE_WINDOWS = (6, 24, 72, 168)       # hours before and after a change
CHANGE_TEXT_MAX = 200
# Below these the report says "low confidence": paired directly-heard
# nodes, and observations per window on the changed home node.
CHANGE_MIN_PAIRS = 5
CHANGE_MIN_OBS = 20


def validate_change(cfg, j, now=None):
    """{home, t, text} from a create / edit request; raises ValueError."""
    if not isinstance(j, dict):
        raise ValueError("bad json")
    home = j.get("home")
    if home not in cfg.nodes:
        raise ValueError("unknown home node")
    text = j.get("text")
    if not isinstance(text, str) or not text.strip():
        raise ValueError("describe the change")
    text = "".join(ch for ch in text.strip() if ch >= " ")[:CHANGE_TEXT_MAX]
    t = j.get("t")
    if isinstance(t, bool) or not isinstance(t, (int, float)):
        raise ValueError("bad time")
    t = int(t)
    if t < CLOCK_SET or t > int(now or time.time()) + 86400:
        raise ValueError("time out of range")
    return {"home": home, "t": t, "text": text}


def list_changes(store, homes=None):
    w, wa = homes_sql("home", homes)
    return store.q("SELECT id, home, t, text, created, updated FROM changes WHERE 1=1" + w + " ORDER BY t DESC", wa)


def _direct_signal(store, observer, t0, t1):
    """{key: ([rssi], [snr])} of the mesh nodes `observer` heard directly
    (0 hops, not over the LAN link) with t0 <= received < t1."""
    out = {}
    for r in store.q("SELECT key, rssi, snr FROM node_obs WHERE observer=? AND received>=? AND received<?"
                     " AND hops=0 AND COALESCE(via_lan,0)=0 AND rssi IS NOT NULL", (observer, t0, t1)):
        a = out.setdefault(r["key"], ([], []))
        a[0].append(r["rssi"])
        if r["snr"] is not None:
            a[1].append(r["snr"])
    return out


def _paired(before, after):
    """Per-node median RSSI / SNR in both windows for the nodes heard in
    both, and the medians of the per-node deltas (after - before)."""
    rows = []
    for k in sorted(set(before) & set(after)):
        b, a = before[k], after[k]
        r = {"key": k, "n_before": len(b[0]), "n_after": len(a[0]),
             "rssi_before": _median(b[0]), "rssi_after": _median(a[0]),
             "snr_before": _median(b[1]), "snr_after": _median(a[1])}
        r["rssi_delta"] = round(r["rssi_after"] - r["rssi_before"], 1)
        r["snr_delta"] = (round(r["snr_after"] - r["snr_before"], 2)
                          if r["snr_before"] is not None and r["snr_after"] is not None else None)
        rows.append(r)
    sd = [r["snr_delta"] for r in rows if r["snr_delta"] is not None]
    return rows, {"pairs": len(rows), "rssi_delta": _median([r["rssi_delta"] for r in rows]),
                  "snr_delta": _median(sd)}


def _window_stats(store, home, t0, t1):
    """Noise floor median, reporting hours and packet counts of `home`
    over [t0, t1): raw 5-minute rows, hourly rollups when those are gone."""
    rows = store.q("SELECT dur, rx, noise_avg, noise_n FROM home_stats WHERE node=? AND t>? AND t<=?",
                   (home, t0, t1))
    if rows:
        noise = [r["noise_avg"] for r in rows if r["noise_n"] and r["noise_avg"] is not None]
    else:
        rows = store.q("SELECT dur, rx, CASE WHEN noise_n > 0 THEN noise_sum / noise_n END noise_avg, noise_n"
                       " FROM home_hourly WHERE node=? AND hour>=? AND hour+3600<=?", (home, t0, t1))
        noise = [r["noise_avg"] for r in rows if r["noise_avg"] is not None]
    hours = sum(r["dur"] or 0 for r in rows) / 3600.0
    rx = sum(r["rx"] or 0 for r in rows)
    # traffic_hourly is hourly: whole hours that start inside the window.
    uniq = store.q("SELECT COALESCE(SUM(n),0) n FROM traffic_hourly WHERE node=? AND hour>=? AND hour<?",
                   (home, -(-t0 // 3600) * 3600, t1))[0]["n"]
    med = _median(noise)
    return {"hours": round(hours, 1), "noise": round(med, 1) if med is not None else None,
            "noise_samples": len(noise), "rx": rx,
            "rx_per_h": round(rx / hours, 1) if hours else None,
            "unique": uniq, "unique_per_h": round(uniq / hours, 1) if hours and uniq else None}


def _delta(a, b, nd=1):
    return round(b - a, nd) if a is not None and b is not None else None


def change_report(store, cfg, change, hours, now=None):
    """Before / after comparison for one recorded change: `hours` before
    the change against up to `hours` after it (shorter while the after
    window is still filling). Signal is compared per mesh node heard
    directly in both windows, so a different mix of traffic does not
    skew it; the other home nodes measure the same nodes over the same
    windows as a control for the mesh itself getting louder or quieter."""
    now = int(now or time.time())
    home, t = change["home"], change["t"]
    W = hours * 3600
    b0, b1, a0 = t - W, t, t
    a1 = min(t + W, now)
    collected = max(0, a1 - a0)
    names = {r["key"]: r["name"] for r in store.q("SELECT key, name FROM mesh_nodes")}

    before, after = _direct_signal(store, home, b0, b1), _direct_signal(store, home, a0, a1)
    rows, summ = _paired(before, after)
    for r in rows:
        r["name"] = names.get(r["key"])
    obs_b = sum(len(v[0]) for v in before.values())
    obs_a = sum(len(v[0]) for v in after.values())

    controls, ctrl_rows = [], []
    for o in cfg.nodes:
        if o == home:
            continue
        crows, cs = _paired(_direct_signal(store, o, b0, b1), _direct_signal(store, o, a0, a1))
        ctrl_rows += crows
        controls.append(dict(cs, home=o))
    ctrl = {"pairs": len(ctrl_rows), "rssi_delta": _median([r["rssi_delta"] for r in ctrl_rows]),
            "snr_delta": _median([r["snr_delta"] for r in ctrl_rows if r["snr_delta"] is not None]),
            "homes": controls}
    rel = {"rssi_delta": _delta(ctrl["rssi_delta"], summ["rssi_delta"]),
           "snr_delta": _delta(ctrl["snr_delta"], summ["snr_delta"], 2)}

    sb, sa = _window_stats(store, home, b0, b1), _window_stats(store, home, a0, a1)
    kb, ka = set(before), set(after)
    lst = lambda ks: sorted(({"key": k, "name": names.get(k)} for k in ks), key=lambda x: (x["name"] or "~", x["key"]))

    notes = []
    if collected < W:
        notes.append("still collecting: %.0f h of %d h after the change" % (collected / 3600.0, hours))
    if summ["pairs"] < CHANGE_MIN_PAIRS:
        notes.append("only %d node%s heard directly in both windows" % (summ["pairs"], "" if summ["pairs"] == 1 else "s"))
    if min(obs_b, obs_a) < CHANGE_MIN_OBS:
        notes.append("few direct observations (%d before, %d after)" % (obs_b, obs_a))
    if not ctrl["pairs"]:
        notes.append("no control: no other home node heard the same nodes in both windows")
    return {
        "change": change, "hours": hours, "now": now,
        "before": {"t0": b0, "t1": b1}, "after": {"t0": a0, "t1": a1},
        "collected_h": round(collected / 3600.0, 1), "complete": collected >= W,
        "noise": {"before": sb["noise"], "after": sa["noise"], "delta": _delta(sb["noise"], sa["noise"]),
                  "samples_before": sb["noise_samples"], "samples_after": sa["noise_samples"]},
        "signal": dict(summ, nodes=rows, obs_before=obs_b, obs_after=obs_a),
        "control": ctrl, "relative": rel,
        "direct": {"before": len(kb), "after": len(ka), "gained": lst(ka - kb), "lost": lst(kb - ka)},
        "packets": {"before": sb, "after": sa},
        "confidence": "low" if notes and (summ["pairs"] < CHANGE_MIN_PAIRS or min(obs_b, obs_a) < CHANGE_MIN_OBS)
                      else "ok",
        "notes": notes,
    }


# A home node counts as online when the hub heard from it (log POST,
# stats event or a successful status poll) within this many seconds.
ONLINE_SECS = 15 * 60


def alert_subject_home(subject, names):
    """The home node an alert subject ("home-a", "home-a:fallback") is
    about, or None for hub-wide alerts (mentions, disk, summary)."""
    subject = subject or ""
    for n in sorted(names, key=len, reverse=True):
        if subject == n or subject.startswith(n + ":"):
            return n
    return None


# ---------------------------------------------------------------------------
# Network graph (Nodes > Graph)
#
# Links are derived from the paths of heard ADVERTs (node_obs): a flood
# packet collects the hash of every repeater that forwards it, so a path
# h1 h2 .. hk heard by a home node means origin - h1 - h2 - .. - hk -
# home. A hash is the first 1 to 3 bytes of a public key and several
# known nodes can share one, so a hop is resolved to every candidate
# and each candidate link carries a share of the packet (1 / number of
# candidates, multiplied over the two ends of the link).

GRAPH_WINDOWS = (1, 7, 30)
GRAPH_MAX_COMBOS = 16      # candidate pairs drawn for one link of one path
GRAPH_RELAY_ROLES = (2, 3)  # repeater, room server: the roles that forward


def path_hops(path, hops):
    """The hop hashes (hex strings, first hop first) of a stored path,
    or None when the path is empty or does not divide into `hops` hashes
    of 1 to 3 bytes. node_obs keeps no hash size; it follows from the
    hop count."""
    if not path or not hops or len(path) % 2:
        return None
    n = len(path) // 2
    if n % hops or not 1 <= n // hops <= 3:
        return None
    size = n // hops * 2
    return [path[i:i + size] for i in range(0, len(path), size)]


def graph_candidates(relays, h, cutoff, exclude=()):
    """Ids of the known relaying nodes a path hash can stand for, most
    recently heard first. relays: [(id, key, last_seen)]. Nodes heard
    since `cutoff` win over older ones: a repeater that went silent
    before the window is a candidate only when no current one matches.
    exclude: ids that cannot be this hop (the packet's origin and the
    home node that heard it)."""
    c = [r for r in relays if r[1].startswith(h) and r[0] not in exclude]
    recent = [r for r in c if r[2] >= cutoff]
    c = sorted(recent or c, key=lambda r: (-r[2], r[1]))
    return [r[0] for r in c]


def expand_path(origin, home, hops):
    """Candidate links of one heard packet.

    hops: per hop the list of candidate ids (one id for a hop that is
    known or an unknown placeholder). Returns (links, nodes, truncated):
    links {(a, b): share} with a < b, where share is 1 / (candidates at
    one end * candidates at the other), which is what expanding the path
    into every combination and adding up the combinations that use the
    link comes to; nodes {id: share} for the hops; truncated is True
    when a link had more than GRAPH_MAX_COMBOS candidate pairs and the
    least recently heard candidates were left out (the kept pairs keep
    their true share, so the shares then add up to less than 1)."""
    seq = [[origin]] + hops + [[home]]
    links, nodes, truncated = {}, {}, False
    for c in hops:
        for i in c[:GRAPH_MAX_COMBOS]:
            nodes[i] = max(nodes.get(i, 0), 1.0 / len(c))
    for A, B in zip(seq, seq[1:]):
        share = 1.0 / (len(A) * len(B))
        while len(A) * len(B) > GRAPH_MAX_COMBOS:
            if len(A) >= len(B):
                A = A[:-1]
            else:
                B = B[:-1]
            truncated = True
        for a in A:
            for b in B:
                if a != b:
                    k = (a, b) if a < b else (b, a)
                    links[k] = links.get(k, 0) + share
    return links, nodes, truncated


def build_graph(obs, known, homes, cutoff):
    """Nodes and links from heard-ADVERT observations.

    obs: rows {key, observer, adv_ts, hops, path, snr, received} (RF
    receptions only, any order). known: rows {key, name, role, lat, lon,
    last_seen} of every known mesh node. homes: {home node name: its own
    mesh key or None}. Node ids are the mesh key, "home:<name>" for a
    home node, and "?<hash>" for a path hash no known relay matches.

    A packet (key, adv_ts) heard by several home nodes counts once per
    link, with the largest share any of them gave it. Returns
    {"nodes": [...], "links": [...], "meta": {...}}; links refer to
    nodes by index."""
    home_id = {name: "home:" + name for name in homes}
    key_home = {k: "home:" + name for name, k in homes.items() if k}
    info = {r["key"]: r for r in known}
    relays = [(key_home.get(r["key"], r["key"]), r["key"], r["last_seen"] or 0)
              for r in known if r["role"] in GRAPH_RELAY_ROLES or r["key"] in key_home]
    # Relays by key prefix of each hash size, and the ranked candidates
    # per hash: path hashes repeat all the time, and with a year of
    # history a scan of every relay per hop would dominate.
    by_prefix, ranked = {}, {}
    for r in relays:
        for size in (2, 4, 6):
            by_prefix.setdefault(r[1][:size], []).append(r)

    def candidates(h, exclude):
        c = ranked.get(h)
        if c is None:
            c = ranked[h] = graph_candidates(by_prefix.get(h, ()), h, cutoff)
        if exclude[0] in c or exclude[1] in c:
            return graph_candidates(by_prefix.get(h, ()), h, cutoff, exclude)
        return c

    meta = {"observations": 0, "packets": 0, "no_path": 0, "hops": 0, "ambiguous": 0, "unknown": 0,
            "truncated": 0}
    memo = {}
    links, nodes = {}, {}

    def node(i):
        n = nodes.get(i)
        if n is None:
            n = nodes[i] = {"id": i, "adverts": 0, "relayed": 0.0, "heard": 0}
        return n

    def flush(pkt_links, pkt_nodes, origin):
        if origin is None:
            return
        meta["packets"] += 1
        node(origin)["adverts"] += 1
        for k, (share, last) in pkt_links.items():
            e = links.get(k)
            if e is None:
                e = links[k] = {"packets": 0, "weight": 0.0, "snr_sum": 0.0, "snr_n": 0, "last": 0}
            e["packets"] += 1
            e["weight"] += share
            e["last"] = max(e["last"], last)
        for i, share in pkt_nodes.items():
            node(i)["relayed"] += share

    cur, pkt_links, pkt_nodes, origin = None, {}, {}, None
    for r in sorted(obs, key=lambda r: (r["key"], r["adv_ts"] or 0, r["observer"])):
        home = home_id.get(r["observer"])
        if home is None:
            continue
        hops_n = r["hops"] or 0
        mk = (r["key"], r["observer"], r["path"] or "", hops_n)
        ex = memo.get(mk)
        if ex is None:
            o = key_home.get(r["key"], r["key"])
            hashes = path_hops(r["path"], hops_n) if hops_n else []
            if hashes is None or o == home:
                ex = memo[mk] = False
            else:
                cands, amb, unk = [], 0, 0
                for h in hashes:
                    c = candidates(h, (o, home))
                    if not c:
                        c, unk = ["?" + h], unk + 1
                    elif len(c) > 1:
                        amb += 1
                    cands.append(c)
                l, n, trunc = expand_path(o, home, cands)
                last = cands[-1][:GRAPH_MAX_COMBOS] if cands else [o]
                ex = memo[mk] = (o, home, l, n, trunc, len(hashes), amb, unk,
                                 [(a, home) if a < home else (home, a) for a in last if a != home])
        if ex is False:
            meta["no_path"] += 1
            continue
        o, home, l, n, trunc, nh, amb, unk, into_home = ex
        meta["observations"] += 1
        meta["hops"] += nh
        meta["ambiguous"] += amb
        meta["unknown"] += unk
        meta["truncated"] += 1 if trunc else 0
        pk = (r["key"], r["adv_ts"])
        if pk != cur:
            flush(pkt_links, pkt_nodes, origin)
            cur, pkt_links, pkt_nodes, origin = pk, {}, {}, o
        node(home)["heard"] += 1
        for k, share in l.items():
            old = pkt_links.get(k)
            pkt_links[k] = (max(share, old[0]) if old else share, max(r["received"], old[1]) if old else r["received"])
        for i, share in n.items():
            pkt_nodes[i] = max(share, pkt_nodes.get(i, 0))
        if r["snr"] is not None:
            # The SNR a home node measured belongs to the last hop.
            for k in into_home:
                e = links.get(k)
                if e is None:
                    e = links[k] = {"packets": 0, "weight": 0.0, "snr_sum": 0.0, "snr_n": 0, "last": 0}
                e["snr_sum"] += r["snr"]
                e["snr_n"] += 1
    flush(pkt_links, pkt_nodes, origin)

    for name in homes:
        node(home_id[name])
    home_key = {v: k for k, v in key_home.items()}
    out_nodes = []
    for i in sorted(nodes):
        n = nodes[i]
        m = info.get(home_key.get(i, i))
        d = {"id": i, "kind": "home" if i.startswith("home:") else "unknown" if i.startswith("?") else "node",
             "name": i[5:] if i.startswith("home:") else (m["name"] if m else "") or "",
             "role": m["role"] if m else None, "last_seen": m["last_seen"] if m else None,
             "lat": m["lat"] if m else None, "lon": m["lon"] if m else None,
             "adverts": n["adverts"], "relayed": round(n["relayed"], 2), "heard": n["heard"]}
        if m and m["key"] != i:
            d["key"] = m["key"]
        out_nodes.append(d)
    index = {n["id"]: j for j, n in enumerate(out_nodes)}
    out_links = []
    for (a, b) in sorted(links):
        e = links[(a, b)]
        if not e["packets"]:
            continue
        out_links.append({"a": index[a], "b": index[b], "packets": e["packets"], "weight": round(e["weight"], 3),
                          "snr": round(e["snr_sum"] / e["snr_n"], 1) if e["snr_n"] else None,
                          "last": e["last"]})
    return {"nodes": out_nodes, "links": out_links, "meta": meta}


def graph_data(store, cfg, days, now=None, homes=None):
    """GET /api/graph: build_graph() over the ADVERTs the (selected) home
    nodes received by radio in the last `days`. Copies that came in over
    the LAN link are left out: their path ends at another home node.
    A home node is matched to its own mesh identity by name, as in
    home_positions(), so a home that also repeats shows up as one node.
    Its position is the one in its own ADVERT, if it sends one; the
    lat / lon of homehub.ini are not sent to the browser."""
    now = now or int(time.time())
    cutoff = now - days * 86400
    names = homes or list(cfg.nodes)
    w, wa = homes_sql("observer", homes)
    obs = store.q("SELECT key, observer, adv_ts, hops, path, snr, received FROM node_obs"
                  " WHERE received >= ? AND source = 'push' AND COALESCE(via_lan, 0) = 0" + w, (cutoff,) + wa)
    known = store.q("SELECT key, name, role, lat, lon, last_seen FROM mesh_nodes")
    reported = {r["node"]: r["reported_name"] for r in store.q("SELECT node, reported_name FROM node_stats")}
    by_name = {}
    for r in sorted(known, key=lambda r: r["last_seen"] or 0):
        if r["name"]:
            by_name[r["name"].lower()] = r["key"]
    own = {}
    for name in names:
        own[name] = by_name.get(name.lower()) or by_name.get((reported.get(name) or name).lower())
    g = build_graph(obs, known, own, cutoff)
    g.update(days=days, homes=names, max_combos=GRAPH_MAX_COMBOS)
    g.update(hash_paths(obs, known))
    return g


def hash_paths(obs, known):
    """Data of the Hashes layout: the relayed paths as heard, without
    resolving hashes to nodes.

    Returns {"hpaths": [{"h": home, "p": hex, "n": count}], "hnames":
    {byte: [[name, role], ...]}}. p is the first byte of every hop hash,
    nearest the home node first (stored paths are origin first), so
    p[0:2] is the last repeater before the home. Identical (home, p)
    pairs are merged and counted. hnames lists, for every first byte
    that occurs in a path, all known nodes whose key starts with it,
    repeaters first, then room servers, each most recently heard first."""
    count = {}
    for r in obs:
        hops = path_hops(r["path"], r["hops"])
        if not hops:
            continue
        p = "".join(h[:2] for h in reversed(hops)).lower()
        k = (r["observer"], p)
        count[k] = count.get(k, 0) + 1
    used = {k[1][i:i + 2] for k in count for i in range(0, len(k[1]), 2)}
    names = {}
    for m in known:
        b = (m["key"] or "")[:2].lower()
        if b in used:
            names.setdefault(b, []).append(m)
    relay = lambda m: {2: 0, 3: 1}.get(m["role"], 2)
    hnames = {b: [[m["name"] or m["key"][:8], m["role"]] for m in sorted(v, key=lambda m: (relay(m), -(m["last_seen"] or 0)))]
              for b, v in sorted(names.items())}
    return {"hpaths": [{"h": h, "p": p, "n": n} for (h, p), n in sorted(count.items())], "hnames": hnames}


# The slow rollup endpoints. They need nothing from the request but the
# query, so CacheWarmer can also compute them from a cached path.
ROLLUPS = ("/api/homes/stats", "/api/stats", "/api/stats/traffic", "/api/mesh", "/api/graph")


def rollup(store, cfg, p, qs):
    """Body of the rollup endpoint p for the parsed query qs. The
    answers carry no "computed at" time: they are recomputed every 30 s
    while a page is open, and a field that differs each time would
    change the ETag and make the UI rebuild the page for nothing."""
    def one(k, d):
        return qs.get(k, [d])[0]
    H = parse_homes(qs.get("homes", [None])[0], cfg.nodes)
    if p == "/api/homes/stats":
        days = int(one("days", "3"))
        return homes_combined(store, cfg, days if days in HOMES_WINDOWS else 3, homes=H)
    if p == "/api/stats":
        return stats_overview(store, cfg, max(1, min(365, int(one("days", "30")))), homes=H)
    if p == "/api/stats/traffic":
        hours = int(one("hours", "24"))
        return traffic_stats(store, cfg, hours if hours in TRAFFIC_WINDOWS else 24, homes=H)
    if p == "/api/mesh":
        days = max(1, min(365, int(one("days", "7"))))
        return {"observers": H or list(cfg.nodes), "all_observers": list(cfg.nodes), "nodes": store.mesh_nodes(days, H)}
    if p == "/api/graph":
        days = int(one("days", "7"))
        return graph_data(store, cfg, days if days in GRAPH_WINDOWS else 7, homes=H)
    raise KeyError(p)


# What the UI asks for when the Homes, Stats and Nodes tabs are opened
# with their default window and no home filter.
WARM_PATHS = ("/api/homes/stats?days=3", "/api/stats?days=30", "/api/stats/traffic?hours=24", "/api/mesh?days=7",
              "/api/graph?days=7")
REFRESH_DELAY = 0.25        # seconds a background recomputation waits, see api_refresh
WARM_EVERY = 300       # seconds between two rounds
WARM_KEEP = 3600       # other rollup answers are kept warm this long after their last request
WARM_MAX = 8           # ... the most recently asked ones, so a round stays a few seconds of CPU


class CacheWarmer(threading.Thread):
    """Recomputes rollup answers before anybody asks for them.

    A rollup takes up to a second on a Raspberry Pi. Its cache entry is
    served for CACHE_STALE_MAX after it was made, so one round every
    WARM_EVERY seconds means a request for a warmed path never waits for
    the computation: it gets the entry from the last round and, when
    that is older than the ttl, the usual background refresh. Warmed are
    WARM_PATHS, from start-up on, and every rollup path a browser asked
    for in the last WARM_KEEP seconds (another window, a home filter).
    kick() starts a round at once, after the cache was cleared."""

    def __init__(self, hub, every=WARM_EVERY):
        super().__init__(daemon=True, name="cache-warmer")
        self.hub, self.every, self.wake = hub, every, threading.Event()

    def kick(self):
        self.wake.set()

    def paths(self):
        recent = [k for k in self.hub.rcache.recent(WARM_KEEP)
                  if k not in WARM_PATHS and urllib.parse.urlsplit(k).path in ROLLUPS]
        return list(WARM_PATHS) + recent[:WARM_MAX]

    def warm_once(self):
        """One round; returns the number of entries stored."""
        hub, done = self.hub, 0
        for key in self.paths():
            if not hub.rcache.claim(key):
                continue        # a request is recomputing it right now
            try:
                u = urllib.parse.urlsplit(key)
                with hub.compute_lock:
                    gen, version = hub.rcache.gen, hub.store.version()
                    body = json.dumps(rollup(hub.store, hub.cfg, u.path, urllib.parse.parse_qs(u.query))).encode()
                e = hub.rcache.put(key, version, body, gen, used=False)
                if len(body) >= GZIP_MIN:
                    e["gz"] = gzip_body(body)
                done += 1
            except Exception as e:      # the next round tries again
                sys.stderr.write("cache warm %s: %r\n" % (key, e))
            finally:
                hub.rcache.release(key)
        return done

    def run(self):
        while True:
            self.warm_once()
            self.wake.wait(self.every)
            self.wake.clear()


def make_handler(hub):
    cfg, store = hub.cfg, hub.store
    static_cache = {}
    rcache = hub.rcache

    class H(BaseHTTPRequestHandler):
        server_version = "homehub/" + VERSION
        sys_version = ""
        protocol_version = "HTTP/1.1"
        # Headers and body are separate writes; with Nagle's algorithm
        # the body of a small response waited for the client's delayed
        # ACK of the headers, about 40 ms per request.
        disable_nagle_algorithm = True

        def log_message(self, fmt, *args):
            sys.stderr.write("%s %s\n" % (self.client_address[0], fmt % args))

        # -- helpers
        def send(self, code, body, ctype="application/json", headers=None, etag=None, gz=None,
                 cache="no-store"):
            """etag: validator of a 200 body (made here when None); a
            matching If-None-Match gets a bodiless 304. gz: the body
            already compressed, if the caller keeps it. cache: the
            Cache-Control value (static files are revalidated with the
            ETag; API responses are never stored by the browser)."""
            if isinstance(body, (dict, list)):
                body = json.dumps(body).encode()
            elif isinstance(body, str):
                body = body.encode()
            extra = {}
            if code == 200 and self.command in ("GET", "HEAD"):
                etag = etag or body_etag(body)
                extra["ETag"] = etag
                if etag in [t.strip() for t in self.headers.get("If-None-Match", "").split(",")]:
                    code, body = 304, b""
                elif len(body) >= GZIP_MIN and ctype.startswith(GZIP_TYPES):
                    extra["Vary"] = "Accept-Encoding"
                    if "gzip" in self.headers.get("Accept-Encoding", ""):
                        body = gz if gz is not None else gzip_body(body)
                        extra["Content-Encoding"] = "gzip"
            self.send_response(code)
            if code != 304:
                self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            for k, v in extra.items():
                self.send_header(k, v)
            self.send_header("Cache-Control", cache)
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Content-Security-Policy",
                             "default-src 'self'; img-src 'self' data:%s; style-src 'self'; script-src 'self'; frame-ancestors 'none'"
                             % ((" " + tile_origin(cfg.map_tiles)) if cfg.map_tiles else ""))
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            t0 = getattr(self, "_t0", None)
            if t0 is not None:
                # Handler time (and cache state) for the browser's network panel and the benchmark.
                self.send_header("Server-Timing", "app;dur=%.1f%s" % (
                    (time.monotonic() - t0) * 1000, ";desc=" + self._cache if getattr(self, "_cache", None) else ""))
                self._t0 = None
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def body(self, cap):
            try:
                n = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                n = -1
            if n < 0 or n > cap:
                self.send(413, {"error": "body too large"})
                self.close_connection = True
                return None
            return self.rfile.read(n)

        def sid(self):
            c = cookies.SimpleCookie()
            try:
                c.load(self.headers.get("Cookie", ""))
            except cookies.CookieError:
                return None
            m = c.get("hh_sid")
            return m.value if m else None

        def session(self):
            return store.session(self.sid())

        def gate(self):
            if not cfg.client_allowed(self.client_address[0]):
                self.send(403, {"error": "LAN clients only"})
                return False
            return True

        # -- routing
        def do_HEAD(self):
            self.do_GET()

        def do_GET(self):
            if not self.gate():
                return
            u = urllib.parse.urlsplit(self.path)
            p, qs = u.path, urllib.parse.parse_qs(u.query)
            if p == "/healthz":
                return self.send(200, {"ok": True})
            if p.startswith("/static/"):
                return self.static(p[len("/static/"):])
            if p in ("/favicon.svg", "/ezos-icon-32.png", "/ezos-icon-180.png", "/favicon.ico"):
                # Browser icons, served before login like /static/.
                return self.static("ezos-icon-32.png" if p == "/favicon.ico" else p[1:])
            if p == "/box.svg":
                return self.box(qs)
            if p == "/login":
                return self.static("login.html")
            s = self.session()
            if p == "/":
                if not s:
                    return self.send(302, "", "text/plain", {"Location": "/login"})
                return self.static("index.html")
            if not p.startswith("/api/"):
                return self.send(404, {"error": "not found"})
            if not s:
                return self.send(401, {"error": "login required"})
            self._t0, self._cache = time.monotonic(), None
            try:
                return self.api_get(p, qs, s)
            except (ValueError, KeyError) as e:
                return self.send(400, {"error": str(e)})

        def do_POST(self):
            if not self.gate():
                return
            p = urllib.parse.urlsplit(self.path).path
            if p == "/log":
                return self.post_log()
            if p == "/api/coverage/upload":
                return self.post_coverage()
            if p == "/login":
                return self.post_login()
            s = self.session()
            if not s:
                return self.send(401, {"error": "login required"})
            if not hmac.compare_digest(self.headers.get("X-CSRF", ""), s["csrf"]):
                return self.send(403, {"error": "bad csrf token"})
            # A UI action may change what the ttl-cached endpoints show
            # (hide rules, changes, alerts).
            rcache.clear()
            if hub.warmer:
                hub.warmer.kick()
            raw = self.body(MAX_UI_BODY)
            if raw is None:
                return
            if p == "/logout":
                store.end_session(self.sid())
                return self.send(200, {"ok": True}, headers={"Set-Cookie": "hh_sid=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict"})
            if p == "/api/send":
                try:
                    return self.api_send(json.loads(raw or b"{}"))
                except ValueError:
                    return self.send(400, {"error": "bad json"})
            if p == "/api/coverage/delete":
                try:
                    j = json.loads(raw or b"{}")
                except ValueError:
                    return self.send(400, {"error": "bad json"})
                name = j.get("name") if isinstance(j, dict) else None
                if not isinstance(name, str) or not COVERAGE_NAME.match(name):
                    return self.send(400, {"error": "bad name"})
                with store.lock:
                    n = store.db.execute("DELETE FROM coverage_logs WHERE name = ?", (name,)).rowcount
                if not n:
                    return self.send(404, {"error": "no such log"})
                return self.send(200, {"ok": True})
            if p in ("/api/changes/save", "/api/changes/delete"):
                return self.change_edit(p.endswith("/delete"), raw)
            if p in ("/api/alerts/settings", "/api/alerts/test"):
                try:
                    j = json.loads(raw or b"{}")
                    if p.endswith("/test"):
                        st, detail = hub.alerter.send_test(j.get("type") if isinstance(j, dict) else None)
                        return self.send(200 if st == "sent" else 502 if st == "failed" else 400,
                                         {"status": st, "detail": detail})
                    hub.alerter.update_settings(j)
                except ValueError as e:
                    return self.send(400, {"error": str(e)})
                return self.send(200, hub.alerter.overview())
            if p in ("/api/spam_names/add", "/api/spam_names/remove", "/api/spam_names/preview"):
                try:
                    j = json.loads(raw or b"{}")
                except ValueError:
                    return self.send(400, {"error": "bad json"})
                if not isinstance(j, dict):
                    return self.send(400, {"error": "bad json"})
                kind = j.get("kind", "name")
                if kind not in ("name", "text"):
                    return self.send(400, {"error": "kind must be name or text"})
                try:
                    rule = (validate_spam_rule if kind == "name" else validate_text_rule)(j.get("rule"))
                except ValueError as e:
                    return self.send(400, {"error": str(e)})
                if p.endswith("/preview"):
                    n, senders = store.spam_preview(kind, rule)
                    return self.send(200, {"count": n, "senders": senders})
                return self.spam_edit(p.endswith("/add"), kind, rule)
            return self.send(404, {"error": "not found"})

        def change_edit(self, delete, raw):
            try:
                j = json.loads(raw or b"{}")
            except ValueError:
                return self.send(400, {"error": "bad json"})
            cid = j.get("id") if isinstance(j, dict) else None
            if cid is not None and (isinstance(cid, bool) or not isinstance(cid, int)):
                return self.send(400, {"error": "bad id"})
            now = int(time.time())
            if delete:
                with store.lock:
                    n = store.db.execute("DELETE FROM changes WHERE id=?", (cid,)).rowcount
                return self.send(200 if n else 404, {"ok": True} if n else {"error": "no such change"})
            try:
                c = validate_change(cfg, j, now)
            except ValueError as e:
                return self.send(400, {"error": str(e)})
            with store.lock:
                if cid is None:
                    cid = store.db.execute("INSERT INTO changes (home,t,text,created,updated) VALUES (?,?,?,?,?)",
                                           (c["home"], c["t"], c["text"], now, now)).lastrowid
                elif not store.db.execute("UPDATE changes SET home=?, t=?, text=?, updated=? WHERE id=?",
                                          (c["home"], c["t"], c["text"], now, cid)).rowcount:
                    return self.send(404, {"error": "no such change"})
            return self.send(200, dict(c, id=cid))

        def spam_list(self):
            return {"rules": store.spam_rules(cfg, "name") + store.spam_rules(cfg, "text"), "max": SPAM_RULES_MAX}

        def spam_edit(self, add, kind, rule):
            table = "spam_names" if kind == "name" else "spam_text"
            have = store.spam_rules(cfg, kind)
            hit = [r for r in have if _fold(r["rule"]) == _fold(rule)]
            if add:
                if not hit:
                    if len(have) >= SPAM_RULES_MAX:
                        return self.send(400, {"error": "at most %d rules" % SPAM_RULES_MAX})
                    store.q("INSERT OR IGNORE INTO " + table + " (rule, added) VALUES (?, ?)", (rule, int(time.time())))
            else:
                if not hit:
                    return self.send(404, {"error": "no such rule"})
                if hit[0]["source"] == "config":
                    return self.send(400, {"error": "rule is set in homehub.ini"})
                store.q("DELETE FROM " + table + " WHERE rule = ?", (rule,))
            return self.send(200, self.spam_list())

        # -- static
        def static(self, name):
            if "/" in name or name.startswith(".") or not name:
                return self.send(404, {"error": "not found"})
            # Only names that exist directly in STATIC are served. The
            # path is built from the directory listing, never from the
            # request, so no request can reach a file outside STATIC.
            root = os.path.realpath(STATIC)
            try:
                listed = {n: n for n in os.listdir(root)}
            except OSError:
                listed = {}
            real = listed.get(name)
            if real is None:
                return self.send(404, {"error": "not found"})
            path = os.path.join(root, real)
            if os.path.dirname(os.path.realpath(path)) != root:
                return self.send(404, {"error": "not found"})
            name = real
            ext = os.path.splitext(name)[1]
            if ext not in MIME or not os.path.isfile(path):
                return self.send(404, {"error": "not found"})
            st = os.stat(path)
            key = (name, st.st_mtime_ns, st.st_size)
            e = static_cache.get(name)
            if not e or e["key"] != key:
                with open(path, "rb") as f:
                    data = f.read()
                gz = gzip_body(data) if len(data) >= GZIP_MIN and MIME[ext].startswith(GZIP_TYPES) else None
                e = static_cache[name] = {"key": key, "body": data, "etag": body_etag(data), "gz": gz}
            # no-cache: the browser keeps the file but asks each time, so
            # an upgrade is picked up on the next load (the answer is
            # usually a bodiless 304).
            self.send(200, e["body"], MIME[ext], etag=e["etag"], gz=e["gz"], cache="no-cache")

        def box(self, qs):
            fill = qs.get("f", ["S1"])[0]
            ring = qs.get("ring", [None])[0]
            try:
                r = int(qs.get("r", ["2"])[0])
            except ValueError:
                r = 2
            if fill not in PALETTE or (ring and ring not in PALETTE) or r not in (0, 1, 2, 5):
                return self.send(404, {"error": "unknown box"})
            svg = box_svg(PALETTE[fill], r, PALETTE[ring] if ring else None)
            self.send(200, svg, MIME[".svg"])

        # -- node receiver
        def post_log(self):
            auth = self.headers.get("Authorization", "")
            node = cfg.node_for_token(auth[7:].strip()) if auth.startswith("Bearer ") else None
            if not node:
                self.body(MAX_LOG_BODY)
                return self.send(401, {"error": "bad or missing token"}, headers={"WWW-Authenticate": "Bearer"})
            raw = self.body(MAX_LOG_BODY)
            if raw is None:
                return
            try:
                items = json.loads(raw.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                return self.send(400, {"error": "body is not JSON"})
            if not isinstance(items, list):
                return self.send(400, {"error": "body must be a JSON array"})
            reported = ""
            for it in items:
                if isinstance(it, dict) and isinstance(it.get("node"), str):
                    reported = it["node"][:64]
            stored, dup, rej = store.ingest(node.name, items, reported)
            self.send(200, {"ok": True, "stored": stored, "dup": dup, "rejected": rej})
            if stored:
                hub.alerter.kick()
            st = store.feed(node.name)
            if hub.poller and st and st["want_since"] is not None:
                hub.poller.wake.set()      # gap: catch up now, not in a minute

        # -- coverage upload (T-Deck, bearer token; no session / CSRF)
        def post_coverage(self):
            auth = self.headers.get("Authorization", "")
            tok = read_secret(cfg.coverage_token_file)
            given = auth[7:].strip() if auth.startswith("Bearer ") else ""
            if not tok or not given or not hmac.compare_digest(tok.encode(), given.encode()):
                self.body(MAX_COVERAGE_BODY)
                return self.send(401, {"error": "bad or missing token"}, headers={"WWW-Authenticate": "Bearer"})
            raw = self.body(MAX_COVERAGE_BODY)
            if raw is None:
                return
            qs = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            name = qs.get("name", [""])[0]
            if not COVERAGE_NAME.match(name):
                return self.send(400, {"error": "bad name"})
            try:
                rows, stripped = store_coverage(store, cfg, name, raw.decode("utf-8", "replace"))
            except ValueError as e:
                return self.send(400, {"error": str(e)})
            return self.send(200, {"ok": True, "rows": rows, "stripped": stripped})

        # -- login
        def post_login(self):
            ip = self.client_address[0]
            raw = self.body(MAX_UI_BODY)
            if raw is None:
                return
            if hub.throttled(ip):
                return self.send(429, {"error": "too many attempts, wait 10 minutes"})
            try:
                pw = json.loads(raw).get("password", "")
            except (ValueError, AttributeError):
                pw = ""
            if not isinstance(pw, str) or not hub.check_password(pw):
                hub.failed(ip)
                time.sleep(0.5)
                return self.send(401, {"error": "wrong password"})
            sid, _ = store.new_session()
            self.send(200, {"ok": True}, headers={
                "Set-Cookie": "hh_sid=%s; Path=/; Max-Age=%d; HttpOnly; SameSite=Strict" % (sid, SESSION_TTL)})

        # -- UI API
        def api_get(self, p, qs, s):
            ttl = CACHED_GETS.get(p)
            if ttl is None:
                return self.api_get_live(p, qs, s)
            key = self.path
            e, fresh = rcache.lookup(key, store.version(), CACHE_MAX_AGE, ttl, CACHE_STALE_MAX if ttl or p in STALE_OK else 0)
            self._cache = "hit" if fresh else "stale"
            if e is not None and not fresh and rcache.claim(key):
                threading.Thread(target=self.api_refresh, args=(key, p, qs, s), daemon=True).start()
            if e is None:
                self._cache = "miss"
                out = self.api_capture(p, qs, s)
                if out.get("code") != 200 or out.get("a") or out.get("k"):
                    return self.send(out["code"], out["body"], *out["a"], **out["k"])
                e = rcache.put(key, store.version(), json.dumps(out["body"]).encode())
            if e["gz"] is None and len(e["body"]) >= GZIP_MIN:
                e["gz"] = gzip_body(e["body"])
            return self.send(200, e["body"], etag=e["etag"], gz=e["gz"], headers=None if fresh or self._cache == "miss" else {"X-Stale": "1"})

        def api_capture(self, p, qs, s):
            """What api_get_live would send, as {code, body, a, k}. Runs
            on a copy of the handler, so it also works on a background
            thread while this handler answers its next request."""
            h, out = copy.copy(self), {}
            h.send = lambda code, body, *a, **k: out.update(code=code, body=body, a=a, k=k)
            h.api_get_live(p, qs, s)
            return out

        def api_refresh(self, key, p, qs, s):
            """Background recomputation of an expired ttl entry. It
            starts REFRESH_DELAY after the request, so the old answer
            (and the others a page asks for with it) is on its way before
            the computation takes the interpreter, and one runs at a
            time: three at once took as long as three in a row, and every
            request in between waited for all of them."""
            try:
                time.sleep(REFRESH_DELAY)
                with hub.compute_lock:
                    gen, version = rcache.gen, store.version()
                    out = self.api_capture(p, qs, s)
                if out.get("code") == 200 and not out.get("a") and not out.get("k"):
                    e = rcache.put(key, version, json.dumps(out["body"]).encode(), gen)
                    if len(e["body"]) >= GZIP_MIN:
                        e["gz"] = gzip_body(e["body"])
            except Exception as e:      # the stale entry ages out; the next request computes inline
                sys.stderr.write("cache refresh %s: %r\n" % (p, e))
            finally:
                rcache.release(key)

        def api_get_live(self, p, qs, s):
            def one(k, d=None):
                return qs.get(k, [d])[0]
            # Global home node filter from the UI (?homes=a,b); None = all.
            H = parse_homes(one("homes"), cfg.nodes)
            ew, ea = homes_event_sql(H)
            if p == "/api/me":
                return self.send(200, {"csrf": s["csrf"], "version": VERSION, "my_names": cfg.me_names(),
                                       "map_tiles": cfg.map_tiles})
            if p == "/api/channels":
                rows = store.q("SELECT channel, COUNT(*) n, MAX(rowid) last_row, MAX(received) last"
                               " FROM events e WHERE channel IS NOT NULL" + ew +
                               " GROUP BY channel ORDER BY last DESC", ea)
                known = {r["channel"] for r in rows}
                for n in cfg.nodes.values():
                    if H is not None and n.name not in H:
                        continue
                    for c in n.channels:
                        if c not in known:
                            rows.append({"channel": c, "n": 0, "last": None, "last_row": None})
                            known.add(c)
                return self.send(200, rows)
            if p == "/api/dms":
                rows = store.q(
                    "SELECT ident, peer_key, COUNT(*) n, MAX(received) last,"
                    " (SELECT sender FROM events e2 WHERE e2.type='dm' AND e2.ident=e.ident AND"
                    "  e2.peer_key=e.peer_key ORDER BY rowid DESC LIMIT 1) peer"
                    " FROM events e WHERE ident IS NOT NULL AND peer_key IS NOT NULL AND channel IS NULL" + ew +
                    " GROUP BY ident, peer_key ORDER BY last DESC", ea)
                return self.send(200, rows)
            if p == "/api/messages":
                limit = max(1, min(200, int(one("limit", "100"))))
                before = int(one("before", str(1 << 62)))
                where, args = ["e.rowid < ?"], [before]
                if H is not None:
                    where.append(ew[len(" AND "):]); args += list(ea)
                if one("channel"):
                    where.append("e.channel = ?"); args.append(one("channel"))
                elif one("ident"):
                    where.append("e.ident = ? AND e.peer_key = ? AND e.channel IS NULL")
                    args += [one("ident"), one("peer", "")]
                if one("q"):
                    qv = one("q")[:100].replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
                    where.append("(e.text LIKE ? ESCAPE '\\' OR e.sender LIKE ? ESCAPE '\\')")
                    args += ["%" + qv + "%", "%" + qv + "%"]
                spam, spam_args = store.spam_filter(cfg)
                rules = spam != "0"
                show_hidden = one("hidden") == "1"
                # Hidden rows matching this view (ignores `before`), for
                # the UI's "Show hidden (N)" toggle.
                n_hidden = 0
                if rules and one("meta") == "1":
                    n_hidden = store.q("SELECT COUNT(*) n FROM events e WHERE " + " AND ".join(where[1:] + [spam]),
                                       args[1:] + spam_args)[0]["n"]
                if not show_hidden:
                    where.append("NOT " + spam); args += spam_args
                mine = one("mentions") == "1"
                if mine:
                    # Narrow in SQL, then apply the exact @[Name] rules.
                    where.append("e.text LIKE '%@[%'")
                rows = store.q(
                    "SELECT e.rowid id, e.eid, e.type, e.channel, e.ident, e.peer_key, e.sender, e.text,"
                    " e.ts, e.received, " + spam + " AS hidden FROM events e WHERE " + " AND ".join(where) +
                    " ORDER BY e.rowid DESC LIMIT ?", spam_args + args + [limit * 20 if mine else limit])
                if mine:
                    names = cfg.me_names()
                    rows = [r for r in rows if mentions_any(r["text"], names)][:limit]
                # Re-send folding: pull channel rows up to FOLD_WINDOW
                # around the page so groups crossing the page edge are
                # complete. A group is shown on the page holding its first
                # copy; later copies on this page that belong to an older
                # first copy are left for the next page.
                page = {r["id"] for r in rows}
                chan = [r for r in rows if r["type"] == "chan"]
                if chan:
                    lo = min(r["received"] for r in chan) - FOLD_WINDOW
                    hi = max(r["received"] for r in chan) + FOLD_WINDOW
                    ctx = store.q(
                        "SELECT e.rowid id, e.eid, e.type, e.channel, e.ident, e.peer_key, e.sender, e.text,"
                        " e.ts, e.received, " + spam + " AS hidden FROM events e WHERE " +
                        " AND ".join(where[1:] + ["e.type = 'chan'", "e.received BETWEEN ? AND ?"]) +
                        " ORDER BY e.rowid LIMIT 2000", spam_args + args[1:] + [lo, hi])
                    rows = rows + [r for r in ctx if r["id"] not in page]
                if rows:
                    ids = [r["id"] for r in rows]
                    sg = store.q("SELECT ev, node, rssi, snr, hops, route, tcode, scope FROM sightings WHERE ev IN (%s)"
                                 % ",".join("?" * len(ids)), ids)
                    by = {}
                    for x in sg:
                        by.setdefault(x["ev"], []).append(x)
                    for r in rows:
                        r["seen"] = by.get(r["id"], [])
                for r in rows:
                    r["hidden"] = bool(r["hidden"])
                    if H is not None:
                        r["seen"] = [x for x in r.get("seen", []) if x["node"] in H]
                rows = fold_messages(rows, keep=page)
                if one("meta") == "1":
                    return self.send(200, {"messages": rows, "hidden": n_hidden})
                return self.send(200, rows)
            if p == "/api/spam_names":
                return self.send(200, self.spam_list())
            if p == "/api/alerts":
                ov = hub.alerter.overview()
                if H is not None:
                    keep = lambda subj: alert_subject_home(subj, cfg.nodes) in H + [None]
                    ov["log"] = [r for r in ov["log"] if keep(r["subject"])]
                    ov["active"] = [r for r in ov["active"] if keep(r["key"].split(":", 1)[-1])]
                return self.send(200, ov)
            if p == "/api/homes":
                ov = home_overview(store, cfg, hub.alerter, hub.poller.results if hub.poller else {})
                return self.send(200, [h for h in ov if H is None or h["name"] in H])
            if p in ROLLUPS:
                return self.send(200, rollup(store, cfg, p, qs))
            if p == "/api/changes":
                return self.send(200, {"changes": list_changes(store, H), "windows": CHANGE_WINDOWS})
            if p == "/api/changes/report":
                rows = store.q("SELECT id, home, t, text, created, updated FROM changes WHERE id=?",
                               (int(one("id", "0")),))
                if not rows:
                    return self.send(404, {"error": "no such change"})
                hours = int(one("hours", "24"))
                if hours not in CHANGE_WINDOWS:
                    hours = 24
                # The "after" window ends at the last full 5 minutes (the
                # stats interval), not at the current second: the answer
                # then only changes when there is something new, and an
                # open Homes page is not rebuilt for it every minute.
                return self.send(200, change_report(store, cfg, rows[0], hours, now=int(time.time()) // 300 * 300))
            if p == "/api/nodes":
                stats = {r["node"]: r for r in store.q("SELECT * FROM node_stats")}
                res = (hub.poller.results if hub.poller else {})
                out = []
                for n in cfg.nodes.values():
                    out.append({
                        "name": n.name, "api": bool(n.api_url and n.api_token),
                        "log": bool(n.log_token), "identities": n.identities, "channels": n.channels,
                        "stats": stats.get(n.name), "status": res.get(n.name),
                        "feed": store.feed(n.name),
                        "battery": battery_status(store, n.name, cfg.batt_low_pct)})
                return self.send(200, out)
            if p == "/api/mesh/overlap":
                days = max(1, min(365, int(one("days", "7"))))
                obs = H or list(cfg.nodes)
                return self.send(200, mesh_overlap(store.mesh_nodes(days, H), obs))
            if p == "/api/mesh/node":
                key = (one("key") or "").lower()
                rows = store.q("SELECT * FROM mesh_nodes WHERE key=?", (key,))
                if not rows:
                    return self.send(404, {"error": "unknown node"})
                n = rows[0]
                hw, ha = homes_sql("observer", H)
                n["seen"] = store.q("SELECT * FROM node_seen WHERE key=?" + hw + " ORDER BY observer", (key,) + ha)
                n["history"] = store.q("SELECT observer, name, adv_ts, rssi, snr, hops, path, via_lan, source,"
                                       " received, route, tcode, scope FROM node_obs WHERE key=?" + hw +
                                       " ORDER BY received DESC LIMIT 200", (key,) + ha)
                # Scope breakdown over the whole retained history.
                n["scopes"] = store.q("SELECT observer, COALESCE(scope,'untagged') scope, route, COUNT(*) n,"
                                      " MIN(hops) min_hops, MAX(hops) max_hops, MAX(received) last"
                                      " FROM node_obs WHERE key=? AND source='push' AND via_lan=0" + hw +
                                      " GROUP BY 1,2,3 ORDER BY n DESC", (key,) + ha)
                # Noise floor of the observing home node at the time, and
                # how far the ADVERT's RSSI was above it.
                if n["history"]:
                    t0 = min(h["received"] for h in n["history"])
                    t1 = max(h["received"] for h in n["history"])
                    look = {o: noise_lookup(store, o, t0, t1) for o in {h["observer"] for h in n["history"]}}
                    for h in n["history"]:
                        nz = look[h["observer"]](h["received"])
                        h["noise"] = round(nz, 1) if nz is not None else None
                        h["margin"] = round(h["rssi"] - nz, 1) if nz is not None and h["rssi"] is not None else None
                return self.send(200, n)
            if p == "/api/stats/home":
                node = one("node", "")
                if node not in cfg.nodes:
                    return self.send(404, {"error": "unknown node"})
                hours = max(1, min(24 * 365, int(one("hours", "48"))))
                out = stats_home(store, node, hours)
                out["limit"] = eu_band(cfg.radio_mhz)
                out["battery"] = battery_status(store, node, cfg.batt_low_pct)
                return self.send(200, out)
            if p == "/api/stats/node":
                key = (one("key") or "").lower()
                days = max(1, min(365, int(one("days", "7"))))
                out = stats_node(store, key, days, homes=H)
                out["threshold"] = cfg.chatty_per_hour
                return self.send(200, out)
            if p == "/api/coverage":
                return self.send(200, {"logs": coverage_logs(store),
                                       "home_radius_m": cfg.coverage_home_radius_m})
            if p == "/api/coverage/points":
                name = one("name") or None
                if name and not COVERAGE_NAME.match(name):
                    raise ValueError("bad name")
                return self.send(200, {"points": coverage_points(store, name)})
            if p == "/api/mesh/diff":
                days = max(1, min(365, int(one("days", "7"))))
                a, b = one("a", ""), one("b", "")
                return self.send(200, mesh_diff(store.mesh_nodes(days), a, b))
            return self.send(404, {"error": "not found"})

        def api_send(self, j):
            node = cfg.nodes.get(j.get("node", ""))
            if not node:
                return self.send(400, {"error": "unknown node"})
            text = j.get("text", "")
            ident = j.get("identity", "")
            if not isinstance(text, str) or not text.strip():
                return self.send(400, {"error": "text empty"})
            if not isinstance(ident, str) or not ident:
                return self.send(400, {"error": "pick an identity"})
            body = {"identity": ident, "text": text}
            if j.get("channel"):
                body["channel"] = str(j["channel"])
            elif j.get("to"):
                body["to"] = str(j["to"])
            else:
                return self.send(400, {"error": "channel or to required"})
            code, resp = node_request(node, "POST", "/send", body)
            if code == 200 and isinstance(resp, dict) and resp.get("id"):
                store.add_outgoing(node.name, str(resp["id"])[:8], ident, body.get("channel"),
                                   body.get("to", "").lower() or None, text.encode()[:MAX_TEXT].decode("utf-8", "ignore"))
                return self.send(200, {"ok": True, "id": resp["id"]})
            # Relay the node's refusal (401/403/404/429/503) to the UI as-is.
            return self.send(502 if code in (0, 200) else code,
                             {"error": resp.get("error", "send failed") if isinstance(resp, dict) else "send failed",
                              "node_status": code})

    return H


# ---------------------------------------------------------------------------
# CLI

def cmd_init(cfg_path, args):
    cfg = Config(cfg_path)
    os.makedirs(cfg.secrets, mode=0o700, exist_ok=True)
    os.chmod(cfg.secrets, 0o700)
    made = []
    if not read_secret(cfg.ui_password_file) or args.rotate_ui:
        write_secret(cfg.ui_password_file, secrets.token_urlsafe(18))
        made.append(cfg.ui_password_file)
    for n in cfg.nodes.values():
        for kind in ("log_token", "api_token"):
            f = os.path.join(cfg.secrets, "%s.%s" % (n.name, kind))
            if not read_secret(f):
                # The node API wants 16..128 chars, no spaces.
                write_secret(f, secrets.token_urlsafe(24))
                made.append(f)
    if not read_secret(cfg.coverage_token_file):
        # T-Deck pref hub_cov_tok (Settings) holds the same value.
        write_secret(cfg.coverage_token_file, secrets.token_urlsafe(24))
        made.append(cfg.coverage_token_file)
    # Report only a count; neither the values nor the secret file paths
    # go to stdout (which may end up in a log). The secrets directory is
    # set by secrets_dir in the config file.
    count = 0
    for _ in made:
        count += 1
    if count:
        print("wrote %d new secret file(s); see secrets_dir in %s" % (count, cfg_path))
    else:
        print("nothing to do; all secrets exist (secrets_dir in %s)" % cfg_path)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("-c", "--config", default=os.environ.get("HOMEHUB_CONFIG", "/etc/homehub/homehub.ini"))
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("serve")
    ini = sub.add_parser("init", help="create missing UI password and node tokens (0600)")
    ini.add_argument("--rotate-ui", action="store_true", help="replace the UI password")
    a = ap.parse_args(argv)
    if a.cmd == "init":
        return cmd_init(a.config, a)
    cfg = Config(a.config)
    store = Store(cfg.db)
    poller = StatusPoller(cfg, store)
    poller.start()
    hub = Hub(cfg, store, poller)
    hub.alerter.start()

    def janitor():
        while True:
            store.prune(cfg.retention_days, cfg.node_history_days, cfg.stats_days, cfg.stats_raw_days,
                        cfg.traffic_days)
            time.sleep(3600)
    threading.Thread(target=janitor, daemon=True).start()

    hub.warmer = CacheWarmer(hub)
    hub.warmer.start()

    srv = ThreadingHTTPServer((cfg.bind, cfg.port), make_handler(hub))
    srv.daemon_threads = True
    print("homehub listening on %s:%d, %d node(s)" % (cfg.bind, cfg.port, len(cfg.nodes)), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
