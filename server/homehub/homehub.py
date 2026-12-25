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
import configparser
import hashlib
import hmac
import ipaddress
import json
import os
import secrets
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "2"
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

class NodeCfg:
    def __init__(self, name, api_url, log_token, api_token, identities, channels):
        self.name = name
        self.api_url = api_url.rstrip("/") if api_url else ""
        self.log_token = log_token
        self.api_token = api_token
        self.identities = identities
        self.channels = channels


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
        self.allow = [ipaddress.ip_network(n.strip(), strict=False)
                      for n in s.get("allow", DEFAULT_ALLOW).split(",") if n.strip()]
        self.ui_password_file = os.path.join(self.secrets, "ui_password")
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
CREATE TABLE IF NOT EXISTS sightings (
    ev INTEGER NOT NULL REFERENCES events(rowid) ON DELETE CASCADE,
    node TEXT NOT NULL,
    rssi INTEGER, snr REAL, hops INTEGER,
    received INTEGER NOT NULL,
    PRIMARY KEY (ev, node)
);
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
    PRIMARY KEY (key, observer)
);
CREATE INDEX IF NOT EXISTS seen_obs ON node_seen (observer, last_seen);
CREATE TABLE IF NOT EXISTS node_obs (
    id INTEGER PRIMARY KEY,
    key TEXT NOT NULL, observer TEXT NOT NULL, eid TEXT, name TEXT,
    adv_ts INTEGER, rssi INTEGER, snr REAL, hops INTEGER, path TEXT, via_lan INTEGER,
    source TEXT NOT NULL, received INTEGER NOT NULL,
    UNIQUE (observer, key, adv_ts)
);
CREATE INDEX IF NOT EXISTS obs_key ON node_obs (key, id);
CREATE INDEX IF NOT EXISTS obs_recv ON node_obs (received);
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
"""
SCHEMA_VERSION = 2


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


def validate_node_event(e):
    """Normalised heard-node event ("type":"node"), or None."""
    key = _hex(e.get("key"), 64)
    if not key or len(key) != 64:
        return None
    path = _hex(e.get("path", ""), 128)
    if path is None:
        return None
    lat, lon = _num(e.get("lat")), _num(e.get("lon"))
    if lat is None or lon is None or not (-90 <= lat <= 90 and -180 <= lon <= 180):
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
    }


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
        with self.lock:
            self.db.execute("PRAGMA journal_mode=WAL")
            self.db.execute("PRAGMA foreign_keys=ON")
            # Every table is CREATE IF NOT EXISTS, so an older database
            # gains the new tables in place and keeps its rows.
            self.db.executescript(SCHEMA)
            self.db.execute("PRAGMA user_version=%d" % SCHEMA_VERSION)
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass

    def q(self, sql, args=()):
        with self.lock:
            return [dict(r) for r in self.db.execute(sql, args).fetchall()]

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
                    else:
                        dup += 1
                        ev = c.execute("SELECT rowid FROM events WHERE type=? AND eid=?",
                                       (e["type"], e["eid"])).fetchone()[0]
                    c.execute("INSERT OR IGNORE INTO sightings (ev,node,rssi,snr,hops,received)"
                              " VALUES (?,?,?,?,?,?)", (ev, node, e["rssi"], e["snr"], e["hops"], now))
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
            "INSERT OR IGNORE INTO node_obs (key,observer,eid,name,adv_ts,rssi,snr,hops,path,via_lan,source,received)"
            " VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
            (e["key"], observer, e.get("eid"), e["name"], e["adv_ts"], e["rssi"], e["snr"], e["hops"],
             e.get("path"), e.get("via_lan", 0), source, seen_at))
        if not cur.rowcount:
            return False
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
            " hops,path,path_hash_size,via_lan,adv_ts,source) VALUES (?,?,?,?,1,?,?,?,?,?,?,?,?,?,?)"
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
            " best_snr=CASE WHEN excluded.best_rssi IS NOT NULL AND (best_rssi IS NULL OR excluded.best_rssi>best_rssi)"
            "  THEN excluded.best_snr ELSE best_snr END,"
            " best_rssi=CASE WHEN best_rssi IS NULL OR excluded.best_rssi>best_rssi THEN COALESCE(excluded.best_rssi, best_rssi)"
            "  ELSE best_rssi END,"
            " last_seen=MAX(last_seen, excluded.last_seen)",
            (e["key"], observer, seen_at, seen_at, e["rssi"], e["snr"], e["rssi"], e["snr"], e["hops"],
             e.get("path"), e.get("path_hash_size"), e.get("via_lan", 0), e["adv_ts"], source))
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
                    e = validate_node_event(dict(n, path=""))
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

    def mesh_nodes(self, days):
        """Merged list: every node heard in the last `days`, with one entry
        per observing home node."""
        cutoff = int(time.time()) - days * 86400
        nodes = self.q("SELECT * FROM mesh_nodes WHERE last_seen >= ? ORDER BY last_seen DESC", (cutoff,))
        seen = self.q("SELECT key, observer, first_seen, last_seen, count, last_rssi, last_snr, best_rssi,"
                      " best_snr, hops, path, path_hash_size, via_lan, source FROM node_seen WHERE last_seen >= ?",
                      (cutoff,))
        by = {}
        for s in seen:
            by.setdefault(s["key"], []).append(s)
        for n in nodes:
            n["seen"] = sorted(by.get(n["key"], []), key=lambda s: s["observer"])
            rs = [s["best_rssi"] for s in n["seen"] if s["best_rssi"] is not None]
            n["best_rssi"] = max(rs) if rs else None
        return nodes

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

    def prune(self, days, node_days=None):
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


def make_handler(hub):
    cfg, store = hub.cfg, hub.store

    class H(BaseHTTPRequestHandler):
        server_version = "homehub/" + VERSION
        sys_version = ""
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            sys.stderr.write("%s %s\n" % (self.client_address[0], fmt % args))

        # -- helpers
        def send(self, code, body, ctype="application/json", headers=None):
            if isinstance(body, (dict, list)):
                body = json.dumps(body).encode()
            elif isinstance(body, str):
                body = body.encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Content-Security-Policy",
                             "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; frame-ancestors 'none'")
            for k, v in (headers or {}).items():
                self.send_header(k, v)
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
            if p == "/login":
                return self.post_login()
            s = self.session()
            if not s:
                return self.send(401, {"error": "login required"})
            if not hmac.compare_digest(self.headers.get("X-CSRF", ""), s["csrf"]):
                return self.send(403, {"error": "bad csrf token"})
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
            return self.send(404, {"error": "not found"})

        # -- static
        def static(self, name):
            if "/" in name or name.startswith(".") or not name:
                return self.send(404, {"error": "not found"})
            path = os.path.join(STATIC, name)
            ext = os.path.splitext(name)[1]
            if ext not in MIME or not os.path.isfile(path):
                return self.send(404, {"error": "not found"})
            with open(path, "rb") as f:
                data = f.read()
            self.send(200, data, MIME[ext])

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
            st = store.feed(node.name)
            if hub.poller and st and st["want_since"] is not None:
                hub.poller.wake.set()      # gap: catch up now, not in a minute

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
            def one(k, d=None):
                return qs.get(k, [d])[0]
            if p == "/api/me":
                return self.send(200, {"csrf": s["csrf"], "version": VERSION})
            if p == "/api/channels":
                rows = store.q("SELECT channel, COUNT(*) n, MAX(rowid) last_row, MAX(received) last"
                               " FROM events WHERE channel IS NOT NULL GROUP BY channel ORDER BY last DESC")
                known = {r["channel"] for r in rows}
                for n in cfg.nodes.values():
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
                    " FROM events e WHERE ident IS NOT NULL AND peer_key IS NOT NULL AND channel IS NULL"
                    " GROUP BY ident, peer_key ORDER BY last DESC")
                return self.send(200, rows)
            if p == "/api/messages":
                limit = max(1, min(200, int(one("limit", "100"))))
                before = int(one("before", str(1 << 62)))
                where, args = ["e.rowid < ?"], [before]
                if one("channel"):
                    where.append("e.channel = ?"); args.append(one("channel"))
                elif one("ident"):
                    where.append("e.ident = ? AND e.peer_key = ? AND e.channel IS NULL")
                    args += [one("ident"), one("peer", "")]
                if one("q"):
                    qv = one("q")[:100].replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
                    where.append("(e.text LIKE ? ESCAPE '\\' OR e.sender LIKE ? ESCAPE '\\')")
                    args += ["%" + qv + "%", "%" + qv + "%"]
                rows = store.q(
                    "SELECT e.rowid id, e.eid, e.type, e.channel, e.ident, e.peer_key, e.sender, e.text,"
                    " e.ts, e.received FROM events e WHERE " + " AND ".join(where) +
                    " ORDER BY e.rowid DESC LIMIT ?", args + [limit])
                if rows:
                    ids = [r["id"] for r in rows]
                    sg = store.q("SELECT ev, node, rssi, snr, hops FROM sightings WHERE ev IN (%s)"
                                 % ",".join("?" * len(ids)), ids)
                    by = {}
                    for x in sg:
                        by.setdefault(x["ev"], []).append(x)
                    for r in rows:
                        r["seen"] = by.get(r["id"], [])
                return self.send(200, rows)
            if p == "/api/nodes":
                stats = {r["node"]: r for r in store.q("SELECT * FROM node_stats")}
                res = (hub.poller.results if hub.poller else {})
                out = []
                for n in cfg.nodes.values():
                    out.append({
                        "name": n.name, "api": bool(n.api_url and n.api_token),
                        "log": bool(n.log_token), "identities": n.identities, "channels": n.channels,
                        "stats": stats.get(n.name), "status": res.get(n.name),
                        "feed": store.feed(n.name)})
                return self.send(200, out)
            if p == "/api/mesh":
                days = max(1, min(365, int(one("days", "7"))))
                return self.send(200, {"observers": list(cfg.nodes), "nodes": store.mesh_nodes(days)})
            if p == "/api/mesh/node":
                key = (one("key") or "").lower()
                rows = store.q("SELECT * FROM mesh_nodes WHERE key=?", (key,))
                if not rows:
                    return self.send(404, {"error": "unknown node"})
                n = rows[0]
                n["seen"] = store.q("SELECT * FROM node_seen WHERE key=? ORDER BY observer", (key,))
                n["history"] = store.q("SELECT observer, name, adv_ts, rssi, snr, hops, path, via_lan, source,"
                                       " received FROM node_obs WHERE key=? ORDER BY received DESC LIMIT 200", (key,))
                return self.send(200, n)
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
    for m in made:
        print("wrote", m)   # paths only, never the values
    if not made:
        print("nothing to do; secrets exist in", cfg.secrets)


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

    def janitor():
        while True:
            store.prune(cfg.retention_days, cfg.node_history_days)
            time.sleep(3600)
    threading.Thread(target=janitor, daemon=True).start()

    srv = ThreadingHTTPServer((cfg.bind, cfg.port), make_handler(hub))
    srv.daemon_threads = True
    print("homehub listening on %s:%d, %d node(s)" % (cfg.bind, cfg.port, len(cfg.nodes)), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
