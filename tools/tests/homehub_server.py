#!/usr/bin/env python3
"""Host tests for server/homehub/homehub.py: the /log receiver (auth,
dedupe across retries and nodes, malformed items), UI login + CSRF, the
message queries, relaying node send API errors, and heard-node tracking
(per-observer rows, seq gap detection and catch-up, snapshot merge, the
diff query, migrating a schema-1 database), and statistics (stats event
ingest, dedupe and hourly rollup, catch-up of missed intervals, node
chattiness, signal margin over the noise floor, the Stats API,
retention and backfill when migrating a schema-2 database), and Discord
alerts against a mock webhook (cooldown, resolve, rate limit, 429).

Run: python3 tools/tests/homehub_server.py
"""
import gzip
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "server", "homehub"))
import homehub  # noqa: E402


def event(**kw):
    # Shape of lanapi::encodeEvent.
    e = {"type": "chan", "channel": "#t", "from": "bob", "text": "hi", "ts": 1700000000,
         "rssi": -80, "snr": 5.25, "hops": 1, "id": "a1b2c3d4", "node": "home-a"}
    e.update(kw)
    return e


KEY_A = "aa" * 32
KEY_B = "bb" * 32
KEY_C = "cc" * 32


def node_event(key=KEY_A, **kw):
    # Shape of lanapi::encodeEvent for EventType::kNode.
    e = {"type": "node", "key": key, "name": "rpt-1", "role": 2, "adv_ts": 1700000100,
         "sig_valid": True, "via_lan": False, "path": "a1", "path_hash_size": 1,
         "ts": 1700000100, "rssi": -90, "snr": 2.5, "hops": 1, "id": "0000aa01", "node": "home-a"}
    e.update(kw)
    return e


def stats_event(up=300, ts=1700000300, **kw):
    # Shape of lanapi::encodeEvent for EventType::kStats.
    e = {"type": "stats", "dur": 300, "up": up, "rx": 40, "tx": 12, "relay": 9, "lan_rx": 3,
         "lan_tx": 5, "dup": 17, "lan_supp": 1, "malformed": 0, "crc": 2, "rx_air_ms": 5200,
         "tx_air_ms": 1400, "duty": 0.467, "types": [0, 0, 1, 0, 6, 2] + [0] * 10,
         "heap": 120000, "heap_min": 90000, "noise_n": 290, "noise_min": -121.5,
         "noise_avg": -117.0, "noise_max": -104.0, "ts": ts, "rssi": 0, "snr": 0.0, "hops": 0,
         "id": "00000000", "node": "home-a"}
    e.update(kw)
    return e


def traffic_event(up=300, ts=1700000300, rows=None, **kw):
    # Shape of lanapi::encodeEvent for EventType::kTraffic.
    e = {"type": "traffic", "dur": 300, "up": up, "part": 0, "parts": 1, "overflow": 0,
         "rows": rows if rows is not None else [], "chans": {}, "ts": ts, "rssi": 0, "snr": 0.0,
         "hops": 0, "id": "00000000", "node": "home-a"}
    e.update(kw)
    return e


class FakeNode(BaseHTTPRequestHandler):
    """Stands in for a home node's send API (src/home/lan_api.cpp)."""
    reply = (200, {"id": "0badf00d", "queued": True})
    last = None
    status_code = 200
    events = {"node": "home-a", "boot": 1, "first_seq": 1, "last_seq": 0, "pending": 0,
              "more": False, "events": []}
    nodes = []
    gets = []

    def log_message(self, *a):
        pass

    def _send(self, code, j):
        b = json.dumps(j).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        FakeNode.gets.append(self.path)
        if self.path.startswith("/events"):
            since = int(self.path.split("since=")[1])
            j = dict(FakeNode.events)
            j["events"] = [e for e in j["events"] if e["seq"] > since]
            return self._send(200, j)
        if self.path.startswith("/nodes"):
            off = int(self.path.split("offset=")[1].split("&")[0])
            return self._send(200, {"node": "home-a", "boot": 1, "total": len(FakeNode.nodes),
                                    "offset": off, "nodes": FakeNode.nodes[off:off + 16]})
        if FakeNode.status_code != 200:
            return self._send(FakeNode.status_code, {"error": "down"})
        self._send(200, {"queue": 0, "log_queue": 2, "idents": 1, "sent": 3})

    def do_POST(self):
        n = int(self.headers["Content-Length"])
        FakeNode.last = (self.headers.get("Authorization"), json.loads(self.rfile.read(n)))
        self._send(*FakeNode.reply)


class HubTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        d = cls.tmp.name
        cls.node_srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeNode)
        threading.Thread(target=cls.node_srv.serve_forever, daemon=True).start()
        ini = os.path.join(d, "hub.ini")
        with open(ini, "w") as f:
            f.write("[server]\nbind=127.0.0.1\nport=0\ndb=hub.db\nsecrets_dir=sec\nmy_names=Base Camp, me2\n"
                    "spam_names=ExampleSpam#, SpamBot#, bad#name#, \n"
                    "spam_text=\"cheap pills\", a*b*c*d\n"
                    "[node:home-a]\napi_url=http://127.0.0.1:%d\nidentities=bot\nchannels=#t\n"
                    "[node:home-b]\n" % cls.node_srv.server_address[1])
        homehub.cmd_init(ini, type("A", (), {"rotate_ui": False})())
        sec = os.path.join(d, "sec")
        for name in os.listdir(sec):
            assert os.stat(os.path.join(sec, name)).st_mode & 0o077 == 0, name
        cls.cfg = homehub.Config(ini)
        cls.store = homehub.Store(cls.cfg.db)
        cls.hub = homehub.Hub(cls.cfg, cls.store)
        handler = homehub.make_handler(cls.hub)
        handler.log_message = lambda *a: None
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.base = "http://127.0.0.1:%d" % cls.srv.server_address[1]
        cls.pw = homehub.read_secret(cls.cfg.ui_password_file)
        cls.cookie = None
        cls.csrf = None

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.node_srv.shutdown()
        cls.tmp.cleanup()

    def req(self, method, path, body=None, headers=None, raw=None):
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        r = urllib.request.Request(self.base + path, data=data, method=method, headers=headers or {})
        try:
            with urllib.request.urlopen(r) as resp:
                return resp.status, resp.read(), resp.headers
        except urllib.error.HTTPError as e:
            return e.code, e.read(), e.headers

    def log(self, node, items):
        return self.req("POST", "/log", items,
                        {"Authorization": "Bearer " + self.cfg.nodes[node].log_token,
                         "Content-Type": "application/json"})

    def login(self):
        if self.cookie:
            return
        code, _, h = self.req("POST", "/login", {"password": self.pw})
        self.assertEqual(code, 200)
        type(self).cookie = h["Set-Cookie"].split(";")[0]
        code, b, _ = self.req("GET", "/api/me", headers={"Cookie": self.cookie})
        type(self).csrf = json.loads(b)["csrf"]

    def ui(self, method, path, body=None, csrf=True):
        h = {"Cookie": self.cookie, "Content-Type": "application/json"}
        if csrf:
            h["X-CSRF"] = self.csrf
        code, b, _ = self.req(method, path, body, h)
        return code, json.loads(b)

    # ------------------------------------------------------------------

    def test_alert_settings_round_trip(self):
        # What Settings > Discord alerts sends: every type plus global.
        self.login()
        code, j = self.ui("GET", "/api/alerts")
        self.assertEqual(code, 200)
        orig = j["types"]["summary"]["enabled"]
        body = {"global": j["global"], "types": {t: {"enabled": v["enabled"], "params": v["params"]}
                                                 for t, v in j["types"].items()}}
        body["types"]["on_batt"]["enabled"] = False
        body["types"]["summary"]["enabled"] = not orig
        code, j = self.ui("POST", "/api/alerts/settings", body)
        self.assertEqual(code, 200)
        self.assertFalse(j["types"]["on_batt"]["enabled"])
        code, j = self.ui("GET", "/api/alerts")
        self.assertFalse(j["types"]["on_batt"]["enabled"])
        self.assertEqual(j["types"]["summary"]["enabled"], not orig)
        row = self.store.q("SELECT enabled FROM alert_settings WHERE type='on_batt'")[0]
        self.assertEqual(row["enabled"], 0)
        # A rejected save says why and changes nothing.
        code, j = self.ui("POST", "/api/alerts/settings", {"types": {"on_batt": {"enabled": True, "params": {"reports": 99}}}})
        self.assertEqual(code, 400)
        self.assertIn("on_batt.reports", j["error"])
        self.assertFalse(self.ui("GET", "/api/alerts")[1]["types"]["on_batt"]["enabled"])
        self.assertEqual(self.ui("POST", "/api/alerts/settings", body, csrf=False)[0], 403)
        self.ui("POST", "/api/alerts/settings", {"types": {"on_batt": {"enabled": True}, "summary": {"enabled": orig}}})

    def test_ui_post_clears_response_cache(self):
        self.login()
        self.ui("GET", "/api/channels")
        self.assertTrue(self.hub.rcache.items)
        self.ui("POST", "/api/alerts/settings", {"types": {"busy": {"enabled": True}}})
        self.assertFalse(self.hub.rcache.items)

    def test_changes_crud(self):
        self.login()
        t = int(time.time()) - 3600
        code, j = self.ui("POST", "/api/changes/save", {"home": "home-a", "t": t, "text": " new dipole\n moved "})
        self.assertEqual(code, 200)
        cid = j["id"]
        self.assertEqual(j["text"], "new dipole moved")
        self.assertEqual(self.ui("POST", "/api/changes/save", {"home": "nope", "t": t, "text": "x"})[0], 400)
        self.assertEqual(self.ui("POST", "/api/changes/save", {"home": "home-a", "t": 5, "text": "x"})[0], 400)
        self.assertEqual(self.ui("POST", "/api/changes/save", {"home": "home-a", "t": t, "text": " "})[0], 400)
        self.assertEqual(self.ui("POST", "/api/changes/save", {"home": "home-a", "t": t, "text": "x"}, csrf=False)[0], 403)
        code, j = self.ui("POST", "/api/changes/save", {"id": cid, "home": "home-b", "t": t, "text": "edited"})
        self.assertEqual(code, 200)
        code, j = self.ui("GET", "/api/changes")
        row = [c for c in j["changes"] if c["id"] == cid][0]
        self.assertEqual((row["home"], row["text"]), ("home-b", "edited"))
        self.assertEqual(self.ui("GET", "/api/changes?homes=home-a")[1]["changes"], [])
        code, r = self.ui("GET", "/api/changes/report?id=%d&hours=6" % cid)
        self.assertEqual(code, 200)
        self.assertEqual(r["hours"], 6)
        self.assertEqual(r["confidence"], "low")
        self.assertEqual(self.ui("POST", "/api/changes/delete", {"id": cid})[0], 200)
        self.assertEqual(self.ui("POST", "/api/changes/delete", {"id": cid})[0], 404)
        self.assertEqual(self.ui("GET", "/api/changes/report?id=%d" % cid)[0], 404)

    def test_log_auth(self):
        self.assertEqual(self.req("POST", "/log", [event()])[0], 401)
        self.assertEqual(self.req("POST", "/log", [event()], {"Authorization": "Bearer nope"})[0], 401)

    def test_log_dedupe_and_sightings(self):
        batch = [event(id="00000001", text="one"), event(id="00000002", text="two")]
        code, b, _ = self.log("home-a", batch)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(b), {"ok": True, "stored": 2, "dup": 0, "rejected": 0})
        # The node retries a batch it did not see acknowledged.
        self.assertEqual(json.loads(self.log("home-a", batch)[1])["dup"], 2)
        # A second node heard the same packet: same id, one stored event.
        code, b, _ = self.log("home-b", [event(id="00000001", text="one", node="home-b", rssi=-99)])
        self.assertEqual(json.loads(b)["dup"], 1)
        self.login()
        _, msgs = self.ui("GET", "/api/messages?channel=%23t")
        one = [m for m in msgs if m["eid"] == "00000001"]
        self.assertEqual(len(one), 1)
        self.assertEqual(sorted(s["node"] for s in one[0]["seen"]), ["home-a", "home-b"])

    def test_log_malformed(self):
        code, b, _ = self.log("home-a", [{"type": "x"}, "str", event(id="zzzzzzzz"),
                                         event(type="dm", id="00000010", to="bot", from_key="a1b2c3d4e5f6")])
        self.assertEqual(code, 200)  # one bad item must not wedge the node's queue
        self.assertEqual(json.loads(b)["rejected"], 3)
        self.assertEqual(self.log("home-a", {"not": "array"})[0], 400)
        self.assertEqual(self.req("POST", "/log", raw=b"{oops",
                                  headers={"Authorization": "Bearer " + self.cfg.nodes["home-a"].log_token})[0], 400)

    def test_dm_listing(self):
        self.log("home-a", [event(type="dm", id="00000020", to="bot", from_key="0a0b0c0d0e0f",
                                  **{"from": "alice"}, text="secret plans")])
        self.login()
        _, dms = self.ui("GET", "/api/dms")
        self.assertTrue(any(d["ident"] == "bot" and d["peer_key"] == "0a0b0c0d0e0f" and d["peer"] == "alice"
                            for d in dms))
        _, hits = self.ui("GET", "/api/messages?q=plans")
        self.assertEqual([h["eid"] for h in hits], ["00000020"])
        _, hits = self.ui("GET", "/api/messages?q=%25")   # LIKE wildcards are literal
        self.assertEqual(hits, [])

    def test_fold_resends(self):
        # A client re-sends with one more trailing space on the name.
        self.log("home-a", [event(id="0000f001", channel="#fold", **{"from": "Lord"}, text="hello all", ts=1),
                            event(id="0000f002", channel="#fold", **{"from": "Lord "}, text="hello all ", ts=2),
                            event(id="0000f003", channel="#fold", **{"from": "Lord  "}, text="hello all", ts=3),
                            event(id="0000f004", channel="#fold", **{"from": "Other"}, text="hello all", ts=4)])
        self.log("home-b", [event(id="0000f002", channel="#fold", **{"from": "Lord "}, text="hello all ",
                                  node="home-b", rssi=-101)])
        # A copy outside the window starts a new group.
        old = self.store.q("SELECT received FROM events WHERE eid='0000f001'")[0]["received"]
        self.log("home-a", [event(id="0000f005", channel="#fold", **{"from": "Lord"}, text="hello all", ts=5)])
        self.store.db.execute("UPDATE events SET received=? WHERE eid='0000f005'", (old + homehub.FOLD_WINDOW + 1,))
        self.login()
        _, msgs = self.ui("GET", "/api/messages?channel=%23fold")
        self.assertEqual([m["eid"] for m in msgs], ["0000f005", "0000f004", "0000f001"])
        g = msgs[2]
        self.assertEqual(g["sender"], "Lord")
        self.assertEqual([c["eid"] for c in g["copies"]], ["0000f001", "0000f002", "0000f003"])
        self.assertEqual(sorted(s["node"] for s in g["copies"][1]["seen"]), ["home-a", "home-b"])
        self.assertEqual(len(msgs[0]["copies"]), 1)
        # Home filter: the copy only home-a heard keeps home-a's signal only.
        _, msgs = self.ui("GET", "/api/messages?channel=%23fold&homes=home-b")
        self.assertEqual([m["eid"] for m in msgs], ["0000f002"])
        self.assertEqual(msgs[0]["sender"], "Lord")
        # Search folds too, and pages never split or repeat a group.
        _, hits = self.ui("GET", "/api/messages?q=hello+all")
        self.assertEqual([len(h["copies"]) for h in hits if h["channel"] == "#fold"], [1, 1, 3])
        _, page = self.ui("GET", "/api/messages?channel=%23fold&limit=1&before=" + str(g["copies"][2]["id"] + 1))
        self.assertEqual(page, [])                     # f003 belongs to f001's group on a later page
        _, page = self.ui("GET", "/api/messages?channel=%23fold&limit=1&before=" + str(g["copies"][1]["id"]))
        self.assertEqual([len(m["copies"]) for m in page], [3])

    def test_sender_stats_strip(self):
        self.log("home-a", [event(id="0000f101", channel="#st", **{"from": "Spacey"}, text="a"),
                            event(id="0000f102", channel="#st", **{"from": "Spacey "}, text="b"),
                            event(id="0000f103", channel="#st", **{"from": "Spacey   "}, text="c")])
        self.login()
        _, st = self.ui("GET", "/api/stats?days=2")
        _, st2 = self.ui("GET", "/api/stats?days=2&homes=home-a")
        for s in (st, st2):
            sp = [t for t in s["talkers"] if t["sender"].startswith("Spacey")]
            self.assertEqual(sp, [{"sender": "Spacey", "n": 3}])

    def test_parse_mentions(self):
        p = homehub.parse_mentions
        self.assertEqual(p("hi @[Alice] and @[Bob Smith]!"), ["Alice", "Bob Smith"])
        self.assertEqual(p("mail @[Alice no close"), [])
        self.assertEqual(p("@[] and @[  ]"), [])
        self.assertEqual(p("@[broken @[Carol]"), ["Carol"])
        self.assertEqual(p("@[ x ]"), ["x"])
        self.assertEqual(p("@[" + "x" * 60 + "]"), [])
        self.assertEqual(p(None), [])
        self.assertTrue(homehub.mentions_any("yo @[ALICE]", ["alice"]))
        self.assertFalse(homehub.mentions_any("yo alice", ["alice"]))
        self.assertFalse(homehub.mentions_any("@[Alicia]", ["alice"]))

    def test_mentions_filter(self):
        self.assertEqual(self.cfg.me_names(), ["Base Camp", "me2", "bot", "home-a", "home-b"])
        self.log("home-a", [event(id="00000301", text="hey @[base camp] look"),
                            event(id="00000302", text="hey @[Base Camp look"),
                            event(id="00000303", text="@[bot] ping"),
                            event(id="00000304", text="@[Someone] else")])
        self.login()
        _, hits = self.ui("GET", "/api/messages?mentions=1")
        self.assertEqual(sorted(h["eid"] for h in hits), ["00000301", "00000303"])
        _, hits = self.ui("GET", "/api/messages?mentions=1&q=ping")
        self.assertEqual([h["eid"] for h in hits], ["00000303"])
        _, me = self.ui("GET", "/api/me")
        self.assertIn("Base Camp", me["my_names"])

    def test_ui_auth(self):
        self.assertEqual(self.req("GET", "/api/channels")[0], 401)
        self.assertEqual(self.req("POST", "/login", {"password": "wrong"})[0], 401)
        code, b, _ = self.req("GET", "/")   # redirected to the login page
        self.assertIn(b"Log in", b)
        self.login()
        code, j = self.ui("POST", "/api/send", {"node": "home-a"}, csrf=False)
        self.assertEqual(code, 403)

    def test_static_stays_in_static_dir(self):
        import http.client
        self.assertEqual(self.req("GET", "/static/app.js")[0], 200)
        port = self.srv.server_address[1]
        for path in ("/static/../homehub.py", "/static/..%2fhomehub.py", "/static/%2e%2e/homehub.py",
                     "/static/.hidden", "/static/../../etc/passwd", "/static//etc/passwd",
                     "/static/", "/static/..", "/static/nope.js", "/static/\\..\\homehub.py"):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            c.putrequest("GET", path, skip_accept_encoding=True)
            c.endheaders()
            r = c.getresponse()
            body = r.read()
            c.close()
            self.assertEqual(r.status, 404, path)
            self.assertNotIn(b"import ", body, path)

    def test_init_prints_no_secret_values(self):
        import contextlib
        import io
        with tempfile.TemporaryDirectory() as d:
            ini = os.path.join(d, "hub.ini")
            with open(ini, "w") as f:
                f.write("[server]\ndb=hub.db\nsecrets_dir=sec\n[node:n1]\napi_url=http://127.0.0.1:1\n")
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                homehub.cmd_init(ini, type("A", (), {"rotate_ui": True})())
            sec = os.path.join(d, "sec")
            text = out.getvalue()
            self.assertTrue(os.listdir(sec))
            for name in os.listdir(sec):
                val = homehub.read_secret(os.path.join(sec, name))
                self.assertTrue(val)
                self.assertNotIn(val, text, name)

    def test_send_relay(self):
        self.login()
        FakeNode.reply = (200, {"id": "0badf00d", "queued": True})
        code, j = self.ui("POST", "/api/send", {"node": "home-a", "identity": "bot", "channel": "#t", "text": "yo"})
        self.assertEqual((code, j["id"]), (200, "0badf00d"))
        auth, body = FakeNode.last
        self.assertEqual(auth, "Bearer " + self.cfg.nodes["home-a"].api_token)
        self.assertEqual(body, {"identity": "bot", "channel": "#t", "text": "yo"})
        _, msgs = self.ui("GET", "/api/messages?channel=%23t")
        self.assertTrue(any(m["type"] == "out" and m["text"] == "yo" for m in msgs))
        for c, err in ((429, "rate limited"), (403, "channel not in api channels"), (401, "bad or missing token")):
            FakeNode.reply = (c, {"error": err})
            code, j = self.ui("POST", "/api/send", {"node": "home-a", "identity": "bot", "to": "a1b2", "text": "x"})
            self.assertEqual((code, j["error"], j["node_status"]), (c, err, c))
        code, j = self.ui("POST", "/api/send", {"node": "home-b", "identity": "bot", "to": "a1b2", "text": "x"})
        self.assertEqual(code, 502)

    def test_status_poll(self):
        p = homehub.StatusPoller(self.cfg)
        p.poll_once()
        self.assertEqual(p.results["home-a"]["body"]["log_queue"], 2)
        self.assertNotIn("home-b", p.results)

    def test_lan_only(self):
        for ip in ("192.168.1.5", "10.1.2.3", "127.0.0.1", "::ffff:192.168.0.9"):
            self.assertTrue(self.cfg.client_allowed(ip), ip)
        for ip in ("8.8.8.8", "2001:db8::1", "bogus"):
            self.assertFalse(self.cfg.client_allowed(ip), ip)

    def test_box_svg(self):
        svg = homehub.box_svg("#111", 2, "#7FE3C4")
        # Corner row 0 is inset 2 px, so the first rect starts at x=2.
        self.assertIn('<rect x="2" y="0" width="12" height="1" fill="#7FE3C4"/>', svg)
        self.assertEqual(self.req("GET", "/box.svg?f=S1&r=5")[0], 200)
        self.assertEqual(self.req("GET", "/box.svg?f=evil")[0], 404)
        self.assertEqual(self.req("GET", "/static/../homehub.py")[0], 404)

    # -- heard nodes

    def test_node_events_per_observer(self):
        k = "dd" * 32
        code, b, _ = self.log("home-a", [node_event(k, rssi=-100, snr=-1.0)])
        self.assertEqual(json.loads(b)["stored"], 1)
        self.assertEqual(json.loads(self.log("home-a", [node_event(k)])[1])["dup"], 1)  # retry
        self.log("home-a", [node_event(k, adv_ts=1700000200, rssi=-80, snr=4.0, path="a1b2", hops=2)])
        self.log("home-b", [node_event(k, adv_ts=1700000200, rssi=-110, node="home-b", via_lan=False)])
        # A LAN copy has no RF metrics and must not count as signal.
        self.log("home-b", [node_event(k, adv_ts=1700000300, rssi=0, snr=0, via_lan=True, node="home-b")])
        rows = {r["observer"]: r for r in self.store.q("SELECT * FROM node_seen WHERE key=?", (k,))}
        self.assertEqual(rows["home-a"]["count"], 2)
        self.assertEqual((rows["home-a"]["best_rssi"], rows["home-a"]["last_rssi"]), (-80, -80))
        self.assertEqual((rows["home-a"]["path"], rows["home-a"]["hops"]), ("a1b2", 2))
        self.assertEqual(rows["home-b"]["best_rssi"], -110)
        self.assertEqual((rows["home-b"]["via_lan"], rows["home-b"]["last_rssi"]), (1, None))
        self.assertEqual(self.store.q("SELECT COUNT(*) n FROM node_obs WHERE key=?", (k,))[0]["n"], 4)
        # Bad keys / paths are rejected without wedging the batch.
        code, b, _ = self.log("home-a", [node_event("zz" * 32), node_event(k[:10]), node_event(k, path="abc")])
        self.assertEqual((code, json.loads(b)["rejected"]), (200, 3))
        self.login()
        _, j = self.ui("GET", "/api/mesh")
        n = [x for x in j["nodes"] if x["key"] == k][0]
        self.assertEqual([s["observer"] for s in n["seen"]], ["home-a", "home-b"])
        self.assertEqual(n["best_rssi"], -80)
        _, d = self.ui("GET", "/api/mesh/node?key=" + k)
        self.assertEqual(len(d["history"]), 4)
        self.assertEqual(self.ui("GET", "/api/mesh/node?key=00")[0], 404)

    def test_zero_position_is_no_position(self):
        e = homehub.validate_node_event(node_event("de" * 32, lat=0.0, lon=0.0))
        self.assertEqual((e["lat"], e["lon"]), (None, None))
        e = homehub.validate_node_event(node_event("de" * 32, lat=52.1, lon=5.2))
        self.assertEqual((e["lat"], e["lon"]), (52.1, 5.2))

    def test_map_tiles_setting(self):
        t = homehub.map_tiles_template
        self.assertEqual(t("osm"), homehub.OSM_TILES)
        self.assertEqual(t(""), homehub.OSM_TILES)
        self.assertEqual(t("none"), "")
        self.assertEqual(t("https://{s}.tile.example.org/{z}/{x}/{y}.png"), "https://{s}.tile.example.org/{z}/{x}/{y}.png")
        self.assertEqual(t("https://x.org/{z}/{x}.png"), "")          # no {y}
        self.assertEqual(t("javascript:{z}{x}{y}"), "")
        self.assertEqual(t("https://x.org/{z}/{x}/{y}.png; script-src *"), "")
        self.assertEqual(homehub.tile_origin("https://{s}.tile.example.org/{z}/{x}/{y}.png"), "https://*.tile.example.org")
        # Default config: /api/me hands the OSM template to the UI and the
        # CSP allows images from the tile host only.
        self.login()
        code, b, h = self.req("GET", "/api/me", headers={"Cookie": self.cookie})
        self.assertEqual(json.loads(b)["map_tiles"], homehub.OSM_TILES)
        self.assertIn("img-src 'self' data: https://tile.openstreetmap.org;", h["Content-Security-Policy"])

    def test_mbox_event_accepted(self):
        code, b, _ = self.log("home-a", [{"type": "mbox", "n": 3, "ts": 0, "rssi": 0, "snr": 0.0, "hops": 0,
                                          "id": "00000000", "node": "home-a"}])
        self.assertEqual((code, json.loads(b)["rejected"]), (200, 0))

    def test_wifi_event_marks_planned_silence(self):
        ev = {"type": "wifi", "state": "off", "reason": "night", "max_s": 3600, "ts": 0, "rssi": 0,
              "snr": 0.0, "hops": 0, "id": "00000000", "node": "home-a"}
        code, b, _ = self.log("home-a", [ev])
        self.assertEqual((code, json.loads(b)["rejected"]), (200, 0))
        code, j = self.ui("GET", "/api/homes?homes=home-a")
        row = [h for h in j if h["name"] == "home-a"][0]
        self.assertEqual(row["wifi_off"]["reason"], "night")
        self.assertGreater(row["wifi_off"]["until"], row["wifi_off"]["since"] + 3600)
        # Back on: the planned silence ends.
        code, b, _ = self.log("home-a", [dict(ev, state="on", max_s=0)])
        self.assertEqual((code, json.loads(b)["rejected"]), (200, 0))
        code, j = self.ui("GET", "/api/homes?homes=home-a")
        self.assertIsNone([h for h in j if h["name"] == "home-a"][0]["wifi_off"])
        # Malformed ones are rejected.
        for bad in (dict(ev, state="maybe"), dict(ev, max_s=-1), dict(ev, max_s="x")):
            code, b, _ = self.log("home-a", [bad])
            self.assertEqual(json.loads(b)["rejected"], 1)

    def test_favicons_before_login(self):
        for path, ctype in (("/favicon.svg", "image/svg+xml"), ("/ezos-icon-32.png", "image/png"),
                            ("/ezos-icon-180.png", "image/png"), ("/favicon.ico", "image/png")):
            code, _, h = self.req("GET", path)
            self.assertEqual((code, h["Content-Type"]), (200, ctype), path)

    def test_unsigned_does_not_rename(self):
        k = "ee" * 32
        self.log("home-a", [node_event(k, name="real")])
        self.log("home-a", [node_event(k, name="fake", sig_valid=False, adv_ts=1800000000)])
        self.assertEqual(self.store.q("SELECT name FROM mesh_nodes WHERE key=?", (k,))[0]["name"], "real")

    def test_diff(self):
        both, only_a, only_b = "01" * 32, "02" * 32, "03" * 32
        self.log("home-a", [node_event(both, rssi=-70), node_event(only_a)])
        self.log("home-b", [node_event(both, rssi=-100, node="home-b"), node_event(only_b, node="home-b")])
        self.login()
        _, d = self.ui("GET", "/api/mesh/diff?a=home-a&b=home-b")
        keys = lambda rows: {r["key"] for r in rows}
        self.assertIn(both, keys(d["both"]))
        self.assertIn(only_a, keys(d["only_a"]))
        self.assertIn(only_b, keys(d["only_b"]))
        self.assertNotIn(only_a, keys(d["both"]) | keys(d["only_b"]))
        row = [r for r in d["both"] if r["key"] == both][0]
        self.assertEqual(row["delta"], 30)

    def _feed(self, node="home-a"):
        return self.store.feed(node)

    def test_gap_and_catchup(self):
        st = homehub.Store(os.path.join(self.tmp.name, "gap.db"))
        mk = lambda seq, **kw: event(id="%08x" % (0x100 + seq), seq=seq, boot=1, text="m%d" % seq, **kw)
        st.ingest("home-a", [mk(1), mk(2)])
        self.assertIsNone(st.feed("home-a")["want_since"])
        st.ingest("home-a", [mk(5)])            # 3 and 4 never arrived
        f = st.feed("home-a")
        self.assertEqual((f["want_since"], f["gaps"], f["last_seq"], f["want_snapshot"]), (2, 1, 5, 1))
        FakeNode.events = {"node": "home-a", "boot": 1, "first_seq": 1, "last_seq": 6, "pending": 1,
                           "more": False,
                           "events": [mk(3), dict(node_event(KEY_C), seq=4, boot=1), mk(5), mk(6)]}
        FakeNode.nodes = []
        p = homehub.StatusPoller(self.cfg, st)
        p.pull(self.cfg.nodes["home-a"])
        f = st.feed("home-a")
        self.assertIsNone(f["want_since"])
        self.assertEqual((f["recovered"], f["lost"], f["catchups"], f["last_seq"]), (3, 0, 1, 6))
        self.assertEqual(f["want_snapshot"], 0)
        self.assertEqual(len(st.q("SELECT * FROM events WHERE text IN ('m3','m6')")), 2)
        self.assertEqual(len(st.q("SELECT * FROM node_obs WHERE key=?", (KEY_C,))), 1)
        # The pushes of 6 arriving later are duplicates and no gap.
        self.assertEqual(st.ingest("home-a", [mk(6), mk(7)])[1], 1)
        self.assertIsNone(st.feed("home-a")["want_since"])

    def test_catchup_lost_and_reboot(self):
        st = homehub.Store(os.path.join(self.tmp.name, "lost.db"))
        mk = lambda seq, boot=1: event(id="%08x" % (0x200 + seq + boot * 100), seq=seq, boot=boot)
        st.ingest("home-a", [mk(1)])
        st.ingest("home-a", [mk(40)])           # ring overflowed: only 30..40 left
        FakeNode.events = {"node": "home-a", "boot": 1, "first_seq": 30, "last_seq": 40, "pending": 0,
                           "more": False, "events": [mk(q) for q in range(30, 41)]}
        homehub.catch_up(st, self.cfg.nodes["home-a"])
        f = st.feed("home-a")
        self.assertEqual((f["lost"], f["recovered"]), (28, 10))
        # The node restarted: seq starts again at 1 under a new boot id,
        # which is not a gap.
        st.ingest("home-a", [mk(1, boot=2), mk(2, boot=2)])
        f = st.feed("home-a")
        self.assertEqual((f["boot"], f["last_seq"], f["want_since"], f["gaps"]), (2, 2, None, 1))
        # Restart seen by the pull first: the hub refetches from seq 0.
        st.want_catchup("home-a")
        FakeNode.events = {"node": "home-a", "boot": 3, "first_seq": 1, "last_seq": 2, "pending": 2,
                           "more": False, "events": [mk(1, boot=3), mk(2, boot=3)]}
        FakeNode.gets = []
        rec, lost = homehub.catch_up(st, self.cfg.nodes["home-a"])
        self.assertEqual((rec, lost), (2, 0))
        self.assertIn("/events?since=0", FakeNode.gets)
        self.assertEqual((st.feed("home-a")["boot"], st.feed("home-a")["last_seq"]), (3, 2))

    def test_snapshot(self):
        st = homehub.Store(os.path.join(self.tmp.name, "snap.db"))
        st.ingest("home-a", [node_event(KEY_A, adv_ts=1700000100)])
        FakeNode.nodes = [
            {"key": KEY_A, "name": "rpt-1", "has_key": True, "role": 2, "adv_ts": 1700000100, "age_s": 5,
             "rssi": -90, "snr": 2.5, "hops": 1, "sig_valid": True},           # already known
            {"key": KEY_B, "name": "bob", "has_key": True, "role": 1, "adv_ts": 1700000500, "age_s": 600,
             "rssi": -95, "snr": 1.0, "hops": 0, "sig_valid": True, "lat": 52.1, "lon": 4.3},
            {"key": "ab", "name": "nokey", "has_key": False, "age_s": 1}]
        self.assertEqual(homehub.snapshot(st, self.cfg.nodes["home-a"]), 1)
        b = st.q("SELECT * FROM node_seen WHERE key=?", (KEY_B,))[0]
        self.assertEqual((b["source"], b["best_rssi"]), ("pull", -95))
        self.assertLess(abs(b["last_seen"] - (homehub.time.time() - 600)), 5)
        self.assertEqual(st.q("SELECT lat FROM mesh_nodes WHERE key=?", (KEY_B,))[0]["lat"], 52.1)
        self.assertEqual(len(st.q("SELECT * FROM mesh_nodes")), 2)
        self.assertEqual(st.feed("home-a")["want_snapshot"], 0)

    def test_reachable_again_pulls(self):
        st = homehub.Store(os.path.join(self.tmp.name, "reach.db"))
        FakeNode.events = {"node": "home-a", "boot": 1, "first_seq": 1, "last_seq": 0, "pending": 0,
                           "more": False, "events": []}
        FakeNode.nodes = []
        p = homehub.StatusPoller(self.cfg, st)
        p.poll_once()                       # first poll: periodic pull
        FakeNode.status_code = 503
        try:
            p.poll_once()
        finally:
            FakeNode.status_code = 200
        FakeNode.gets = []
        p.poll_once()                       # back: pull without waiting pull_minutes
        self.assertTrue(any(g.startswith("/events") for g in FakeNode.gets))
        self.assertTrue(any(g.startswith("/nodes") for g in FakeNode.gets))
        FakeNode.gets = []
        p.poll_once()                       # steady state: status only
        self.assertEqual(FakeNode.gets, ["/status"])

    def test_migrate_v1_db(self):
        path = os.path.join(self.tmp.name, "v1.db")
        import sqlite3
        db = sqlite3.connect(path)
        db.executescript(homehub.SCHEMA.split("-- Heard nodes")[0])
        db.execute("INSERT INTO events (eid,type,text,received) VALUES ('c0ffee00','chan','kept',1)")
        db.commit()
        db.close()
        st = homehub.Store(path)
        self.assertEqual(st.q("SELECT text FROM events")[0]["text"], "kept")
        self.assertEqual(st.q("PRAGMA user_version")[0]["user_version"], homehub.SCHEMA_VERSION)
        st.ingest("home-a", [node_event(seq=1, boot=1)])
        self.assertEqual(len(st.q("SELECT * FROM node_seen")), 1)

    def test_retention(self):
        self.store.q("INSERT INTO events (eid,type,text,received) VALUES ('deadbeef','chan','old',1)")
        self.store.q("INSERT INTO node_obs (key,observer,source,received) VALUES ('ff','x','push',1)")
        self.store.prune(30, 30)
        self.assertEqual(self.store.q("SELECT * FROM events WHERE eid='deadbeef'"), [])
        self.assertEqual(self.store.q("SELECT * FROM node_obs WHERE key='ff'"), [])


    # -- statistics

    def test_stats_ingest_and_rollup(self):
        st = homehub.Store(os.path.join(self.tmp.name, "stats1.db"))
        t0 = 1700002800  # on an hour boundary
        evs = [stats_event(up=300 * (i + 1), ts=t0 + 300 * (i + 1), seq=i + 1, boot=4) for i in range(3)]
        self.assertEqual(st.ingest("home-a", evs), (3, 0, 0))
        # A retry and a catch-up page carry the same intervals: no double count.
        self.assertEqual(st.ingest("home-a", evs[:2]), (0, 2, 0))
        st.ingest("home-a", evs, track=False, source="pull")
        self.assertEqual(len(st.q("SELECT * FROM home_stats")), 3)
        h = st.q("SELECT * FROM home_hourly")
        self.assertEqual(len(h), 1)
        h = h[0]
        self.assertEqual((h["n"], h["dur"], h["rx"], h["tx_air_ms"], h["crc"]), (3, 900, 120, 4200, 6))
        self.assertAlmostEqual(h["noise_sum"] / h["noise_n"], -117.0)
        self.assertEqual((h["noise_min"], h["noise_max"]), (-121.5, -104.0))
        self.assertEqual(json.loads(h["types"])[4], 18)
        # Bad items are rejected, not stored.
        bad = [stats_event(up=5, dur=0), stats_event(up=6, rx=-1), stats_event(up=7, tx_air_ms=999999),
               stats_event(up=8, rx="x")]
        self.assertEqual(st.ingest("home-a", bad)[2], 4)
        # Noise out of range or min > max is dropped, the counts kept.
        st.ingest("home-a", [stats_event(up=9, noise_min=-90.0, noise_avg=-100.0)])
        r = st.q("SELECT noise_n, noise_avg, rx FROM home_stats WHERE up=9")[0]
        self.assertEqual((r["noise_n"], r["noise_avg"], r["rx"]), (0, None, 40))
        # Clock unset on the node: the hub's clock places the interval.
        st.ingest("home-a", [stats_event(up=10, ts=0)])
        r = st.q("SELECT t FROM home_stats WHERE up=10")[0]
        self.assertLess(abs(r["t"] - time.time()), 60)

    def test_battery_estimate_ignores_load_sags(self):
        # Readings as home-b sent them on 2026-12-27: resting voltage
        # falling 3890 -> 3770 mV over 5 h, every third reading taken
        # during a transmit and 60 mV low, the last one among them.
        st = homehub.Store(os.path.join(self.tmp.name, "sag.db"))
        now = int(time.time()) // 300 * 300
        evs = []
        for i in range(60):
            mv = 3890 - i * 2 - (60 if i % 3 == 2 else 0)
            evs.append(stats_event(up=300 * (i + 1), ts=now - 300 * (59 - i), seq=i + 1, boot=3,
                                   batt_mv=mv, batt_pct=10, batt_chg="discharging"))
        st.ingest("home-b", evs)
        b = homehub.battery_status(st, "home-b", 20, now=now)
        self.assertEqual(b["mv"], 3712)
        self.assertLess(abs(b["est_mv"] - 3772), 6)
        self.assertGreater(b["est_pct"], 25)
        self.assertFalse(b["low"])
        # About 30 % left at roughly 7 %/h.
        self.assertGreater(b["tte_h"], 3)
        self.assertLess(b["tte_h"], 6)

    def test_battery_estimate_flat_is_none(self):
        # A charger-fed node that reports "unknown": flat within ADC noise.
        st = homehub.Store(os.path.join(self.tmp.name, "flat.db"))
        now = int(time.time()) // 300 * 300
        st.ingest("home-a", [stats_event(up=300 * (i + 1), ts=now - 300 * (39 - i), seq=i + 1, boot=4,
                                         batt_mv=4027 - (5 if i % 7 == 0 else 0), batt_pct=81, batt_chg="unknown")
                             for i in range(40)])
        b = homehub.battery_status(st, "home-a", 20, now=now)
        self.assertIsNone(b["tte_h"])
        self.assertIsNone(b["empty_at"])
        self.assertEqual(b["est_pct"], 81)

    def test_battery_pct_curve_matches_firmware(self):
        for mv, pct in ((3300, 0), (3690, 10), (3770, 30), (3910, 65), (4200, 100), (3000, 0), (4300, 100)):
            self.assertEqual(homehub.batt_pct_from_mv(mv), pct)
        self.assertAlmostEqual(homehub.batt_pct_from_mv(3760), 27.5)

    def test_battery_ingest_and_status(self):
        st = homehub.Store(os.path.join(self.tmp.name, "batt.db"))
        now = int(time.time()) // 3600 * 3600
        # Two hours discharging at 6 mV/h around 3895 mV, where the curve
        # has 5 % per 40 mV: about 0.75 %/h, so roughly 80 h to empty.
        evs = [stats_event(up=300 * (i + 1), ts=now - 7200 + 300 * i, seq=i + 1, boot=2,
                           batt_mv=3900 - i // 2, batt_pct=64, batt_chg="discharging")
               for i in range(24)]
        self.assertEqual(st.ingest("home-a", evs), (24, 0, 0))
        b = homehub.battery_status(st, "home-a", 20, now=now)
        self.assertEqual((b["mv"], b["pct"], b["charge"], b["low"]), (3889, 64, "discharging", False))
        self.assertLess(b["slope_mv_h"], -5)
        self.assertLess(b["slope_pct_h"], -0.5)
        self.assertGreater(b["tte_h"], 50)
        self.assertLess(b["tte_h"], 120)
        self.assertAlmostEqual(b["empty_at"], evs[-1]["ts"] + b["tte_h"] * 3600, delta=400)
        h = st.q("SELECT batt_n, batt_sum, batt_min FROM home_hourly ORDER BY hour")
        self.assertEqual(sum(r["batt_n"] for r in h), 24)
        self.assertEqual(min(r["batt_min"] for r in h), 3889)
        # Low threshold, and no time to empty while charging.
        st.ingest("home-a", [stats_event(up=99999, ts=now + 300, batt_mv=3700, batt_pct=12, batt_chg="charging")])
        b = homehub.battery_status(st, "home-a", 20, now=now + 300)
        self.assertTrue(b["low"])
        self.assertIsNone(b["tte_h"])
        # Out-of-range readings are dropped, the interval kept.
        st.ingest("home-a", [stats_event(up=100000, batt_mv=9000, batt_pct=50)])
        self.assertIsNone(st.q("SELECT batt_mv FROM home_stats WHERE up=100000")[0]["batt_mv"])
        # A node without readings has no battery.
        self.assertIsNone(homehub.battery_status(st, "home-b", 20))
        # stats_home carries the series.
        rows = homehub.stats_home(st, "home-a", 6, now=now + 300)["rows"]
        self.assertTrue(any(r["batt_mv"] for r in rows))

    def test_migrate_v5_adds_battery_columns(self):
        import sqlite3
        path = os.path.join(self.tmp.name, "v5.db")
        db = sqlite3.connect(path)
        db.executescript(homehub.SCHEMA)
        db.execute("INSERT INTO events (eid,type,text,received) VALUES ('c0ffee01','chan','kept',1)")
        db.execute("PRAGMA user_version=5")
        db.commit()
        db.close()
        st = homehub.Store(path)
        self.assertTrue(st.backup_path and os.path.exists(st.backup_path))
        cols = {r["name"] for r in st.q("PRAGMA table_info(home_stats)")}
        self.assertTrue({"batt_mv", "batt_pct", "batt_chg"} <= cols)
        st.ingest("home-a", [stats_event(up=1, batt_mv=4000, batt_pct=80, batt_chg="full")])
        self.assertEqual(st.q("SELECT batt_chg FROM home_stats")[0]["batt_chg"], "full")

    def test_stats_catchup(self):
        # A stats event the push missed comes back through GET /events.
        import sqlite3  # noqa: F401
        self.store.ingest("home-a", [stats_event(up=60000, ts=1700100000, seq=1, boot=9)])
        FakeNode.events = {"node": "home-a", "boot": 9, "first_seq": 1, "last_seq": 3, "pending": 0,
                           "more": False, "events": [stats_event(up=60300, ts=1700100300, seq=2, boot=9),
                                                     stats_event(up=60600, ts=1700100600, seq=3, boot=9)]}
        self.store.ingest("home-a", [stats_event(up=60900, ts=1700100900, seq=4, boot=9)])
        self.assertEqual(self.store.feed("home-a")["want_since"], 1)
        rec, lost = homehub.catch_up(self.store, self.cfg.nodes["home-a"])
        self.assertEqual((rec, lost), (2, 0))
        ups = [r["up"] for r in self.store.q("SELECT up FROM home_stats WHERE node='home-a' AND boot=9 ORDER BY up")]
        self.assertEqual(ups, [60000, 60300, 60600, 60900])

    def test_chattiness_and_margin(self):
        st = homehub.Store(os.path.join(self.tmp.name, "stats2.db"))
        cfg = type("C", (), {"chatty_per_hour": 2.0, "radio_mhz": 869.618})()
        now = int(time.time()) // 3600 * 3600
        # Node A advertises 6 times in an hour (heard by both homes),
        # node B once.
        items_a, items_b = [], []
        for i in range(6):
            items_a.append(node_event(KEY_A, adv_ts=now - 3000 + i * 500, rssi=-90 - i, snr=2.0))
            items_b.append(node_event(KEY_A, adv_ts=now - 3000 + i * 500, rssi=-80, snr=5.0, node="home-b"))
        items_a.append(node_event(KEY_B, adv_ts=now - 100, name="quiet"))
        st.ingest("home-a", items_a)
        st.ingest("home-b", items_b)
        ch = homehub.chattiness(st, cfg, 1, now=now + 60)
        by = {r["key"]: r for r in ch["nodes"]}
        self.assertEqual(by[KEY_A]["adverts"], 6)  # counted once across both homes
        # Neither home sent stats and their first report was a minute ago:
        # too short a span for a rate.
        self.assertEqual(by[KEY_A]["span_s"], 60)
        self.assertIsNone(by[KEY_A]["per_hour"])
        self.assertFalse(by[KEY_A]["chatty"])
        self.assertFalse(by[KEY_B]["chatty"])
        # Noise floor for home-a in the same hour gives the margin.
        # Observations land in the hub's current hour; so does an interval
        # ending at its last second.
        st.ingest("home-a", [stats_event(up=1, ts=now + 3599, noise_avg=-115.0, noise_min=-118.0, noise_max=-100.0)])
        sn = homehub.stats_node(st, KEY_A, 1, now=now + 60)
        self.assertEqual(sn["adverts"], 6)          # not 12: both homes heard the same ADVERTs
        a = sn["observers"]["home-a"]
        hour = [r for r in a if r["adverts"]][0]
        self.assertEqual(hour["noise"], -115.0)
        self.assertAlmostEqual(hour["margin"], hour["rssi"] + 115.0, places=1)
        self.assertIsNone(sn["observers"]["home-b"][0]["noise"])
        look = homehub.noise_lookup(st, "home-a", now, now + 3600)
        self.assertEqual(look(now + 3500), -115.0)
        self.assertEqual(look(now + 100), -115.0)   # no raw row then: hourly average
        self.assertIsNone(look(now - 7200))

    def test_rates_use_observed_span(self):
        # Rates divide by the time the observing home node reported stats,
        # not by the window (7 days) or the time since the node was first
        # seen, and are withheld under an hour.
        st = homehub.Store(os.path.join(self.tmp.name, "rates.db"))
        cfg = type("C", (), {"chatty_per_hour": 2.0, "radio_mhz": 869.618})()
        now = int(time.time()) // 3600 * 3600
        st.ingest("home-a", [node_event(KEY_A, adv_ts=now - 3000 + i * 500) for i in range(6)])
        st.ingest("home-b", [node_event(KEY_B, adv_ts=now - 100 + i, node="home-b") for i in range(2)])
        # home-a: six 5-minute stats intervals = 30 minutes observed.
        st.ingest("home-a", [stats_event(up=300 * (i + 1), ts=now + 300 * (i + 1)) for i in range(6)])
        ch = homehub.chattiness(st, cfg, 7, now=now + 3600)
        by = {r["key"]: r for r in ch["nodes"]}
        self.assertEqual(by[KEY_A]["span_s"], 1800)
        self.assertIsNone(by[KEY_A]["per_hour"])
        self.assertFalse(by[KEY_A]["chatty"])
        # home-b never sent stats: its span runs from its first report.
        self.assertEqual(by[KEY_B]["span_s"], 3600)
        self.assertEqual(by[KEY_B]["per_hour"], 2.0)
        # Another 30 minutes of stats from home-a: a full hour observed.
        st.ingest("home-a", [stats_event(up=2100 + 300 * i, ts=now + 1800 + 300 * (i + 1)) for i in range(6)])
        ch = homehub.chattiness(st, cfg, 7, now=now + 3600)
        by = {r["key"]: r for r in ch["nodes"]}
        self.assertEqual((by[KEY_A]["span_s"], by[KEY_A]["per_hour"]), (3600, 6.0))
        self.assertTrue(by[KEY_A]["chatty"])
        self.assertEqual(ch["nodes"][0]["key"], KEY_A)
        sn = homehub.stats_node(st, KEY_A, 7, now=now + 3600)
        self.assertEqual((sn["adverts"], sn["span_s"], sn["per_hour"]), (6, 3600, 6.0))

    def test_stats_api(self):
        self.login()
        now = int(time.time())
        self.log("home-a", [stats_event(up=99000 + i, ts=now - 600 + i, tx_air_ms=30000 * (i + 1)) for i in range(2)])
        self.log("home-a", [event(id="5ca1ab1e", channel="#stats", text="x")])
        code, j = self.ui("GET", "/api/stats?days=7")
        self.assertEqual(code, 200)
        self.assertEqual(j["limit"]["duty_pct"], 10.0)
        self.assertIn("g3", j["limit"]["band"])
        home = [h for h in j["homes"] if h["node"] == "home-a"][0]
        self.assertEqual(len(home["days"]), 7)
        self.assertGreater(home["duty_24h"], 0)
        self.assertTrue(any(c["channel"] == "#stats" and sum(c["days"]) >= 1 for c in j["channels"]))
        self.assertEqual(len(j["msg_heat"]), 7)
        self.assertEqual(len(j["msg_heat"][0]), 24)
        self.assertTrue(any(t["type"] == "ADVERT" for t in j["types"]))
        code, j = self.ui("GET", "/api/stats/home?node=home-a&hours=24")
        self.assertEqual((code, j["step"]), (200, 300))
        self.assertTrue(any(r["noise_avg"] == -117.0 for r in j["rows"]))
        code, j = self.ui("GET", "/api/stats/home?node=home-a&hours=720")
        self.assertEqual((code, j["step"]), (200, 3600))
        code, _ = self.ui("GET", "/api/stats/home?node=nope")
        self.assertEqual(code, 404)
        code, j = self.ui("GET", "/api/stats/node?key=" + KEY_C)
        self.assertEqual((code, j["adverts"]), (200, 0))

    def test_traffic_attribution(self):
        st = homehub.Store(os.path.join(self.tmp.name, "traffic.db"))
        now = int(time.time()) // 3600 * 3600 + 1800
        # Known nodes: 0xaa = one repeater, 0xbb = a companion and a repeater.
        st.ingest("home-a", [node_event(KEY_A, name="rpt-a", role=2),
                             node_event("bb" + "01" * 31, name="bob", role=1, id="0000bb01"),
                             node_event("bb" + "02" * 31, name="rpt-b", role=2, id="0000bb02")])
        rows = [[0x12, 0xaa, 3], [0x12, 0xcc, 1], [0x10, 0xbb, 2], [0x11, 0xbb, 5],
                [0x25, 0x3c, 7], [0x25, 0x99, 1], [0x32, 0xaa, 3], [0x35, 0xaa, 7],
                [0x40, 0xaa, 10], [0x40, 0xbb, 4], [0x50, 0xbb, 6], [0x74, 0xaa, 2], [0x62, 0xaa, 1]]
        ev = [stats_event(up=300 * (i + 1), ts=now - 3600 + 300 * (i + 1)) for i in range(12)]
        ev.append(traffic_event(up=3600, ts=now, rows=rows, chans={"3c": "#ops"}, seq=1, boot=2))
        self.assertEqual(st.ingest("home-a", ev)[2], 0)
        # Same part again (retry): dropped. Same packets seen by home-b: max, not sum.
        self.assertEqual(st.ingest("home-a", [traffic_event(up=3600, ts=now, rows=rows, boot=2)])[1], 1)
        st.ingest("home-b", [traffic_event(up=10, ts=now, rows=[[0x12, 0xaa, 2]], boot=1)])
        bad = [traffic_event(rows=[[0x92, 1, 1]]), traffic_event(rows=[[0x12, 1]]),
               traffic_event(part=2, parts=1), traffic_event(rows="x")]
        self.assertEqual(st.ingest("home-a", bad)[2], 4)
        t = homehub.traffic_stats(st, self.cfg, 24, now=now + 60)
        self.assertEqual(len(t["dms"][0]["spark"]), 24)
        dm = {r["hash"]: r for r in t["dms"]}
        self.assertEqual(dm["aa"]["n"], 3)
        self.assertEqual(dm["aa"]["name"], "rpt-a")
        self.assertEqual(dm["aa"]["by_node"], {"home-a": 3, "home-b": 2})
        self.assertIsNone(dm["cc"]["name"])
        self.assertEqual(dm["aa"]["per_hour"], None)         # one 5-minute traffic interval
        # Eleven more intervals of traffic: a full hour observed.
        st.ingest("home-a", [traffic_event(up=3600 + 300 * (i + 1), ts=now - 3300 + 300 * i, boot=3)
                             for i in range(11)])
        t = homehub.traffic_stats(st, self.cfg, 24, now=now + 60)
        self.assertEqual(t["span_s"], 3600)
        self.assertEqual({r["hash"]: r for r in t["dms"]}["aa"]["per_hour"], 3.0)
        self.assertEqual(t["reqs"][0]["n_cands"], 2)         # 0xbb: bob or rpt-b
        self.assertIsNone(t["reqs"][0]["name"])
        self.assertEqual(t["resps"][0]["n"], 5)
        ch = {c["hash"]: c for c in t["channels"]}
        self.assertEqual(ch["3c"]["names"], ["#ops"])
        self.assertEqual(ch["99"]["names"], [])
        ent = t["entry"][0]
        self.assertEqual((ent["hash"], ent["n"], ent["types"]), ("aa", 10, {"TXT_MSG": 3, "GRP_TXT": 7}))
        rel = {r["hash"]: r for r in t["relays"]}
        self.assertEqual(rel["bb"]["name"], "rpt-b")         # repeater preferred over bob
        tx = {r["hash"]: r for r in t["tx"]}
        self.assertEqual(tx["aa"]["parts"], {"adverts": 2, "last_hop": 0, "zero_hop": 1})
        self.assertEqual(tx["bb"]["parts"]["last_hop"], 6)
        self.assertTrue(any(o["type"] == "ADVERT" for o in t["other"]) is False)
        # Retention.
        st.prune(365, 30, traffic_days=0)
        self.assertEqual(st.q("SELECT * FROM traffic_hourly"), [])

    def test_anon_requests(self):
        st = homehub.Store(os.path.join(self.tmp.name, "anon.db"))
        now = int(time.time()) // 3600 * 3600 + 1800
        st.ingest("home-a", [node_event(KEY_A, name="rpt-a", role=2),
                             node_event("aa" + "01" * 31, name="cli-a", role=1, id="0000aa02"),
                             node_event(KEY_B, name="alice", role=1, id="0000bb01")])
        ev = [traffic_event(up=300 * (i + 1), ts=now - 3600 + 300 * (i + 1), boot=1) for i in range(12)]
        ev.append({"type": "anon", "dur": 300, "up": 3600, "part": 0, "parts": 1, "overflow": 0, "boot": 1,
                   "ts": now, "rows": [[KEY_B[:16], "aa", 14], ["1234567890abcdef", "aa", 2],
                                       [KEY_B[:16], "cc", 1]]})
        self.assertEqual(st.ingest("home-a", ev)[2], 0)
        self.assertEqual(st.ingest("home-a", [dict(ev[-1])])[1], 1)          # retry dropped
        st.ingest("home-b", [dict(ev[-1], boot=7)])                           # max, not sum
        bad = [{"type": "anon", "dur": 300, "up": 1, "part": 0, "parts": 1, "rows": [["xyz", "aa", 1]]}]
        self.assertEqual(st.ingest("home-a", bad)[2], 1)
        a = homehub.traffic_stats(st, self.cfg, 24, now=now + 60)["anon"]
        s = {x["pub"]: x for x in a["senders"]}
        self.assertEqual(s[KEY_B[:16]]["name"], "alice")
        self.assertEqual(s[KEY_B[:16]]["n"], 15)
        self.assertEqual(s[KEY_B[:16]]["retrying"], ["aa"])
        self.assertEqual(s[KEY_B[:16]]["by_node"], {"home-a": 15, "home-b": 15})
        self.assertIsNone(s["1234567890abcdef"]["name"])
        tg = {x["hash"]: x for x in a["targets"]}
        self.assertEqual((tg["aa"]["name"], tg["aa"]["n_senders"], tg["aa"]["n"]), ("rpt-a", 2, 16))

    def test_homes_stats_api(self):
        code, j = self.ui("GET", "/api/homes/stats?days=7")
        self.assertEqual(code, 200)
        self.assertEqual((j["days"], j["step"], j["homes"]), (7, 3600, ["home-a", "home-b"]))
        code, j = self.ui("GET", "/api/homes/stats?days=5&homes=home-b")
        self.assertEqual((j["days"], j["homes"], list(j["per_home"])), (3, ["home-b"], ["home-b"]))
        code, j = self.ui("GET", "/api/homes?homes=home-b")
        self.assertEqual([h["name"] for h in j], ["home-b"])

    def test_traffic_api(self):
        self.login()
        now = int(time.time())
        self.log("home-a", [traffic_event(up=5, ts=now, rows=[[0x22, 0x10, 4]])])
        code, j = self.ui("GET", "/api/stats/traffic?hours=72")
        self.assertEqual((code, j["hours"], j["channels"][0]["n"]), (200, 72, 4))
        code, j = self.ui("GET", "/api/stats/traffic?hours=5")
        self.assertEqual(j["hours"], 24)

    def test_eu_band(self):
        self.assertEqual(homehub.eu_band(869.618)["duty_pct"], 10.0)
        self.assertEqual(homehub.eu_band(868.1)["duty_pct"], 1.0)
        self.assertEqual(homehub.eu_band(869.0)["duty_pct"], 0.1)
        self.assertIsNone(homehub.eu_band(915.0))

    def test_stats_retention(self):
        st = homehub.Store(os.path.join(self.tmp.name, "stats3.db"))
        old = int(time.time()) - 40 * 86400
        st.ingest("home-a", [stats_event(up=1, ts=old)])
        st.prune(365, 30, stats_days=365, stats_raw_days=30)
        self.assertEqual(st.q("SELECT * FROM home_stats"), [])
        self.assertEqual(len(st.q("SELECT * FROM home_hourly")), 1)   # downsampled copy stays
        st.prune(365, 30, stats_days=30, stats_raw_days=30)
        self.assertEqual(st.q("SELECT * FROM home_hourly"), [])

    def test_migrate_v2_db_backfills(self):
        import sqlite3
        path = os.path.join(self.tmp.name, "v2.db")
        db = sqlite3.connect(path)
        db.executescript(homehub.SCHEMA.split("-- Statistics (schema 3)")[0])
        db.execute("INSERT INTO events (eid,type,channel,sender,text,received) VALUES"
                   " ('c0ffee01','chan','#old','amy','kept',1700000000)")
        db.execute("INSERT INTO node_obs (key,observer,adv_ts,rssi,snr,source,received) VALUES"
                   " (?,?,?,?,?,?,?)", (KEY_A, "home-a", 1, -90, 3.0, "push", 1700000000))
        db.execute("PRAGMA user_version=2")
        db.commit()
        db.close()
        st = homehub.Store(path)
        self.assertTrue(st.backup_path and os.path.exists(st.backup_path))
        self.assertEqual(os.stat(st.backup_path).st_mode & 0o077, 0)
        bk = sqlite3.connect(st.backup_path)
        self.assertEqual(bk.execute("SELECT text FROM events").fetchone()[0], "kept")
        self.assertEqual(bk.execute("PRAGMA user_version").fetchone()[0], 2)
        bk.close()
        self.assertEqual(st.q("PRAGMA user_version")[0]["user_version"], homehub.SCHEMA_VERSION)
        self.assertEqual(st.q("SELECT n FROM msg_hourly WHERE channel='#old'")[0]["n"], 1)
        self.assertEqual(st.q("SELECT n FROM sender_hourly WHERE sender='amy'")[0]["n"], 1)
        mh = st.q("SELECT * FROM mesh_hourly")[0]
        self.assertEqual((mh["adverts"], mh["rssi_sum"]), (1, -90))
        self.assertEqual(len(st.q("SELECT * FROM node_day")), 1)
        # Opening it again does not back up or backfill twice.
        st2 = homehub.Store(path)
        self.assertIsNone(st2.backup_path)
        self.assertEqual(st2.q("SELECT n FROM msg_hourly WHERE channel='#old'")[0]["n"], 1)

    def test_scope_tags_stored(self):
        st = homehub.Store(os.path.join(self.tmp.name, "scope.db"))
        st.ingest("home-a", [node_event(KEY_A, route="transport_flood", tcode=11270, scope="nl", hops=1),
                             event(id="5c0be001", route="flood", tcode=0, scope="none"),
                             node_event(KEY_B, route="weird", tcode=1, scope="x"),       # bad tag -> untagged
                             node_event(KEY_C, route="transport_flood", tcode=5, scope="a b"),
                             stats_event(fl_none=7, fl_known=2, fl_unknown=1)])
        o = st.q("SELECT key, route, tcode, scope FROM node_obs ORDER BY key")
        self.assertEqual((o[0]["route"], o[0]["tcode"], o[0]["scope"]), ("transport_flood", 11270, "nl"))
        self.assertIsNone(o[1]["scope"])
        self.assertIsNone(o[2]["scope"])
        self.assertEqual(st.q("SELECT scope FROM node_seen WHERE key=?", (KEY_A,))[0]["scope"], "nl")
        self.assertEqual(st.q("SELECT scope FROM sightings")[0]["scope"], "none")
        h = st.q("SELECT fl_none, fl_known, fl_unknown FROM home_hourly")[0]
        self.assertEqual((h["fl_none"], h["fl_known"], h["fl_unknown"]), (7, 2, 1))
        # A snapshot pull has no scope and keeps the last pushed one.
        st.ingest_snapshot("home-a", [{"key": KEY_A, "has_key": True, "name": "rpt-1", "role": 2,
                                       "adv_ts": 1700000999, "age_s": 0, "rssi": -90, "snr": 1.0, "hops": 1}])
        self.assertEqual(st.q("SELECT scope FROM node_seen WHERE key=?", (KEY_A,))[0]["scope"], "nl")

    def test_scope_stats_far(self):
        st = homehub.Store(os.path.join(self.tmp.name, "far.db"))
        now = int(time.time())
        # home-a advertises its own position; KEY_B is ~100 km away, KEY_C near but 4 hops.
        st.ingest("home-a", [node_event("ab" * 32, name="home-a", lat=52.0, lon=4.0, adv_ts=now - 10),
                             node_event(KEY_B, lat=52.9, lon=4.0, adv_ts=now - 9, scope="none", route="flood", tcode=0),
                             node_event(KEY_B, lat=52.9, lon=4.0, adv_ts=now - 8, scope="nl", route="transport_flood", tcode=3),
                             node_event(KEY_C, lat=52.01, lon=4.0, hops=4, adv_ts=now - 7, scope="unknown",
                                        route="transport_flood", tcode=9)])
        s = homehub.scope_stats(st, self.cfg, 7, now)
        self.assertIn("home-a", s["homes"])
        g = s["groups"]
        self.assertEqual((g["far_km"]["none"], g["far_km"]["known"]), (1, 1))
        self.assertEqual(g["far_km"]["regions"], {"nl": 1})
        self.assertEqual(g["far_hops"]["unknown"], 1)
        self.assertEqual(g["near"]["untagged"], 1)              # home-a's own advert
        keys = [n["key"] for n in s["nodes"]]
        self.assertEqual(keys, [KEY_B, KEY_C])
        self.assertEqual(s["nodes"][0]["last_scope"], "nl")
        self.assertEqual(homehub.validate_scope({"route": "flood", "tcode": 0, "scope": "none"})["scope"], "none")

    def test_migrate_v3_adds_scope_columns(self):
        import sqlite3
        path = os.path.join(self.tmp.name, "v3.db")
        db = sqlite3.connect(path)
        db.executescript(homehub.SCHEMA)
        for table, cols in homehub.SCOPE_COLUMNS.items():
            for col in cols:
                db.execute("ALTER TABLE %s DROP COLUMN %s" % (table, col.split()[0]))
        db.execute("INSERT INTO events (eid,type,text,received) VALUES ('c0ffee00','chan','kept',1)")
        db.execute("PRAGMA user_version=3")
        db.commit()
        db.close()
        st = homehub.Store(path)
        self.assertTrue(st.backup_path and os.path.exists(st.backup_path))
        self.assertEqual(st.q("PRAGMA user_version")[0]["user_version"], homehub.SCHEMA_VERSION)
        st.ingest("home-a", [node_event(route="flood", tcode=0, scope="none")])
        self.assertEqual(st.q("SELECT scope FROM node_obs")[0]["scope"], "none")
        self.assertEqual(st.q("SELECT text FROM events")[0]["text"], "kept")

    def test_spam_rule_parse_and_match(self):
        v, m = homehub.validate_spam_rule, homehub.spam_rule_matches
        for bad in ["", " x", "x ", "#", "a#b#", "x" * 25, "caf\u00e9", "a\tb", None]:
            self.assertRaises(ValueError, v, bad)
        self.assertEqual(v("ExampleSpam#"), "ExampleSpam#")
        self.assertEqual(self.cfg.spam_names, ["ExampleSpam#", "SpamBot#"])
        self.assertEqual(homehub.parse_spam_rules("A#, a#, b"), ["A#", "b"])
        self.assertTrue(m("ExampleSpam#", "ExampleSpam984"))
        self.assertTrue(m("ExampleSpam#", "examplespam9  "))
        self.assertTrue(m("SpamBot#", "SpamBot238 "))
        self.assertFalse(m("ExampleSpam#", "ExampleSpam"))
        self.assertFalse(m("ExampleSpam#", "ExampleSpam9x"))
        self.assertFalse(m("Robin#", "Robin"))
        self.assertFalse(m("Robin#", "Robinson1"))
        self.assertTrue(m("Robin#", "ROBIN629"))
        self.assertTrue(m("Example75", " example75\t"))
        self.assertFalse(m("Example75", "Example750"))
        # SQL twin agrees with the Python matcher.
        import sqlite3
        db = sqlite3.connect(":memory:")
        db.execute("CREATE TABLE events (type TEXT, sender TEXT)")
        names = ["ExampleSpam984", "examplespam9  ", "ExampleSpam", "ExampleSpam9x", "Robin", "Robinson1",
                 "ROBIN629", " example75\t", "Example750", "SpamBot238 ", None, "Robin%1", "Robin_"]
        for rules in (["ExampleSpam#"], ["Robin#", "Example75"], ["SpamBot#"], ["Robin_"]):
            expr, args = homehub.spam_sql(rules)
            for n in names:
                got = db.execute("SELECT %s FROM (SELECT 'chan' type, ? sender) e" % expr, args + [n]).fetchone()[0]
                self.assertEqual(bool(got), any(m(r, n) for r in rules), (rules, n))

    def test_spam_hide_and_api(self):
        self.log("home-a", [event(id="0000a001", channel="#spam", text="buy", **{"from": "ExampleSpam984"}),
                            event(id="0000a002", channel="#spam", text="ok", **{"from": "ExampleSpam"}),
                            event(id="0000a003", channel="#spam", text="hi", **{"from": "Robin629"}),
                            event(id="0000a004", channel="#spam", text="ok2", **{"from": "Robinson1"}),
                            event(type="dm", id="0000a005", to="bot", from_key="0a0b0c0d0e0f",
                                  text="dm-kept", **{"from": "ExampleSpam7"})])
        self.login()
        _, r = self.ui("GET", "/api/messages?channel=%23spam&meta=1")
        self.assertEqual(sorted(x["eid"] for x in r["messages"]), ["0000a002", "0000a003", "0000a004"])
        self.assertEqual(r["hidden"], 1)
        code, r = self.ui("POST", "/api/spam_names/add", {"rule": "robin#"})
        self.assertEqual(code, 200)
        self.assertEqual([(x["rule"], x["source"]) for x in r["rules"] if x["kind"] == "name"],
                         [("ExampleSpam#", "config"), ("SpamBot#", "config"), ("robin#", "ui")])
        self.assertEqual(self.ui("POST", "/api/spam_names/add", {"rule": "ROBIN#"})[1]["rules"], r["rules"])
        self.assertEqual(self.ui("POST", "/api/spam_names/add", {"rule": "x#y#"})[0], 400)
        self.assertEqual(self.ui("POST", "/api/spam_names/add", {"rule": "ok"}, csrf=False)[0], 403)
        _, r = self.ui("GET", "/api/messages?channel=%23spam&meta=1&limit=2")
        self.assertEqual([x["eid"] for x in r["messages"]], ["0000a004", "0000a002"])   # no short page
        self.assertEqual(r["hidden"], 2)
        _, rows = self.ui("GET", "/api/messages?channel=%23spam&hidden=1")
        self.assertEqual({x["eid"]: x["hidden"] for x in rows},
                         {"0000a001": True, "0000a002": False, "0000a003": True, "0000a004": False})
        _, hits = self.ui("GET", "/api/messages?q=buy")
        self.assertEqual(hits, [])
        _, hits = self.ui("GET", "/api/messages?q=dm-kept")          # DMs are never hidden
        self.assertEqual([h["eid"] for h in hits], ["0000a005"])
        self.assertEqual(self.ui("POST", "/api/spam_names/remove", {"rule": "examplespam#"})[0], 400)
        self.assertEqual(self.ui("POST", "/api/spam_names/remove", {"rule": "Robin#"})[0], 200)
        self.assertEqual(self.ui("POST", "/api/spam_names/remove", {"rule": "Robin#"})[0], 404)
        _, r = self.ui("GET", "/api/spam_names")
        self.assertEqual(len([x for x in r["rules"] if x["kind"] == "name"]), 2)
        # Outgoing messages are never hidden.
        self.store.add_outgoing("home-a", "0000a0ff", "ExampleSpam1", "#spam", None, "mine")
        _, rows = self.ui("GET", "/api/messages?channel=%23spam")
        self.assertIn("0000a0ff", [x["eid"] for x in rows])

    def test_text_rule_fold_and_match(self):
        f, v, m = homehub.fold_text, homehub.validate_text_rule, homehub.text_rule_matches
        self.assertEqual(f("b\U0001F600uy"), "buy")
        self.assertEqual(f("\u00c0\u00e7\u00c9\u00ef\u00d1\u00f8\u00dc\u00fd\u00ff\u00df\u00e6"), "aceinouyysa")
        self.assertEqual(f("A\u00d7B\u00f7\u20acC"), "abc")
        for bad in ["", " ab", "ab ", "x" * 33, "a*b*c*d", "*a*", "* *", '""', '"a"b"', 'a"b', '"ab', "\u00e9t\u00e9", None]:
            self.assertRaises(ValueError, v, bad)
        for ok in ["ab", "a*b*c", '"buy now"', "x" * 32, "a b"]:
            self.assertEqual(v(ok), ok)
        self.assertEqual(self.cfg.spam_text, ['"cheap pills"'])
        self.assertTrue(m("BUY", "please b\U0001F600uy this"))
        self.assertTrue(m("cafe", "Caf\u00e9 open"))
        self.assertTrue(m("free*coins", "get FREE shiny coins"))
        self.assertTrue(m("free*coins", "freecoins"))
        self.assertFalse(m("free*coins", "coins free"))
        self.assertTrue(m("a*b*c", "xaxbxc"))
        self.assertTrue(m('"buy"', "Buy now!"))
        self.assertTrue(m('"buy"', "now, buy"))
        self.assertFalse(m('"buy"', "buyer"))
        self.assertFalse(m('"buy"', "rebuy"))
        self.assertTrue(m('"buy"', "rebuy and buy_x or buy"))
        self.assertTrue(m('"buy"', "b\U0001F600uy!"))
        self.assertTrue(m('"bu*now"', "buy it now."))
        self.assertFalse(m('"bu*now"', "buy it nowhere"))
        self.assertTrue(m("buy", "rebuyer"))

    def test_text_rules_api_and_preview(self):
        self.log("home-a", [event(id="0000b001", channel="#txt", text="Cheap  pills", **{"from": "x1"}),
                            event(id="0000b002", channel="#txt", text="CHEAP PILLS here", **{"from": "x2"}),
                            event(id="0000b003", channel="#txt", text="g\u00e9t fr\U0001F600ee coins", **{"from": "x3"}),
                            event(id="0000b004", channel="#txt", text="nothing", **{"from": "x4"}),
                            event(type="dm", id="0000b005", to="bot", from_key="0a0b0c0d0e0f",
                                  text="free coins dm", **{"from": "x5"})])
        self.login()
        _, r = self.ui("GET", "/api/messages?channel=%23txt&meta=1")
        self.assertEqual(sorted(x["eid"] for x in r["messages"]), ["0000b001", "0000b003", "0000b004"])
        self.assertEqual(r["hidden"], 1)
        code, pv = self.ui("POST", "/api/spam_names/preview", {"kind": "text", "rule": "get free"})
        self.assertEqual((code, pv), (200, {"count": 1, "senders": ["x3"]}))
        _, pv = self.ui("POST", "/api/spam_names/preview", {"kind": "name", "rule": "x#"})
        self.assertEqual(pv["count"], 4)
        self.assertEqual(len(pv["senders"]), 4)
        self.assertEqual(self.ui("POST", "/api/spam_names/preview", {"kind": "text", "rule": "*"})[0], 400)
        self.assertEqual(self.ui("POST", "/api/spam_names/preview", {"kind": "bad", "rule": "ab"})[0], 400)
        _, rows = self.ui("GET", "/api/messages?channel=%23txt")
        self.assertEqual(len(rows), 3)                                   # preview saved nothing
        code, r = self.ui("POST", "/api/spam_names/add", {"kind": "text", "rule": "fr*coins"})
        self.assertEqual(code, 200)
        self.assertIn(("fr*coins", "text", "ui"), [(x["rule"], x["kind"], x["source"]) for x in r["rules"]])
        _, r = self.ui("GET", "/api/messages?channel=%23txt&meta=1&limit=1")
        self.assertEqual([x["eid"] for x in r["messages"]], ["0000b004"])
        self.assertEqual(r["hidden"], 2)                # "Cheap  pills" (two spaces) does not match
        _, rows = self.ui("GET", "/api/messages?channel=%23txt&hidden=1")
        self.assertEqual({x["eid"]: x["hidden"] for x in rows},
                         {"0000b001": False, "0000b002": True, "0000b003": True, "0000b004": False})
        # New events after the rule are matched too (incremental scan).
        self.log("home-a", [event(id="0000b006", channel="#txt", text="FREE COINS", **{"from": "x6"})])
        _, rows = self.ui("GET", "/api/messages?channel=%23txt")
        self.assertNotIn("0000b006", [x["eid"] for x in rows])
        _, hits = self.ui("GET", "/api/messages?q=dm")
        self.assertIn("0000b005", [h["eid"] for h in hits])               # DMs never hidden
        self.assertEqual(self.ui("POST", "/api/spam_names/remove", {"kind": "text", "rule": '"cheap pills"'})[0], 400)
        self.assertEqual(self.ui("POST", "/api/spam_names/remove", {"kind": "text", "rule": "FR*COINS"})[0], 200)
        _, rows = self.ui("GET", "/api/messages?channel=%23txt")
        self.assertIn("0000b006", [x["eid"] for x in rows])

    # -- coverage logs ---------------------------------------------------

    COV_NEW = ("time,target,target_name,mode,ok,lat,lon,fix_age,sats,rssi,snr,hops,path,"
               "up_rssi,up_snr,up_hops,up_path,rtt_ms\n"
               "1700000000,ab12,Home A,direct,1,52.100000,5.100000,300,7,-90,5.5,0,,-92,4.0,0,,800\n"
               "1700000020,ab12,Home A,dm,1,52.110000,5.110000,300,7,-100,-2.0,2,A1.3F,-101,-3.0,2,3F.A1,4000\n"
               "1700000040,ab12,Home A,flood,0,52.120000,5.120000,300,7,,,,,,,,,\n"
               "1700000060,ab12,Home A,dm,0,,,,,,,,,,,,,\n")
    COV_OLD = ("time,mode,ok,lat,lon,fix_age,sats,rssi,snr,hops,up_rssi,up_snr,up_hops,rtt_ms\n"
               "1700000000,direct,1,52.2,5.2,100,6,-80,7.0,0,-81,6.5,0,500\n"
               "1700000020,dm,0,52.21,5.21,100,6,,,,,,,\n")

    def cov(self, name, body, token=None):
        tok = homehub.read_secret(self.cfg.coverage_token_file) if token is None else token
        h = {"Content-Type": "text/csv"}
        if tok:
            h["Authorization"] = "Bearer " + tok
        code, b, _ = self.req("POST", "/api/coverage/upload?name=" + name, raw=body.encode(), headers=h)
        return code, json.loads(b)

    def test_coverage_token_created(self):
        f = self.cfg.coverage_token_file
        self.assertTrue(len(homehub.read_secret(f)) >= 16)
        self.assertEqual(os.stat(f).st_mode & 0o777, 0o600)

    def test_coverage_upload_auth_and_name(self):
        self.assertEqual(self.cov("a.csv", self.COV_NEW, token="")[0], 401)
        self.assertEqual(self.cov("a.csv", self.COV_NEW, token="wrong")[0], 401)
        # The session cookie is not a substitute for the token.
        self.login()
        code, _, _ = self.req("POST", "/api/coverage/upload?name=a.csv", raw=self.COV_NEW.encode(),
                              headers={"Cookie": self.cookie, "X-CSRF": self.csrf})
        self.assertEqual(code, 401)
        for bad in ("", "a.txt", "../a.csv", "a b.csv", "x" * 65 + ".csv", ".csv", "a.csv.csv"):
            self.assertEqual(self.cov(urllib.parse.quote(bad), self.COV_NEW)[0], 400, bad)
        self.assertEqual(self.cov("bad.csv", "hello,world\n1,2\n")[0], 400)
        self.assertEqual(self.cov("bad.csv", "")[0], 400)
        big = self.COV_OLD + "x" * homehub.MAX_COVERAGE_BODY
        # The hub answers 413 from the headers and closes without reading
        # the body, so the client may see the reset before the answer.
        try:
            code, _ = self.cov("big.csv", big)
        except (urllib.error.URLError, ConnectionError) as e:
            reason = getattr(e, "reason", e)
            self.assertIsInstance(reason, (BrokenPipeError, ConnectionResetError))
            code = 413
        self.assertEqual(code, 413)

    def test_coverage_headers_replace_and_api(self):
        code, j = self.cov("walk_new-1.csv", self.COV_NEW)
        self.assertEqual((code, j), (200, {"ok": True, "rows": 4, "stripped": 0}))
        code, j = self.cov("walk_old.csv", self.COV_OLD)
        self.assertEqual((code, j["rows"]), (200, 2))
        self.login()
        _, j = self.ui("GET", "/api/coverage")
        logs = {x["name"]: x for x in j["logs"]}
        self.assertEqual((logs["walk_new-1.csv"]["ok"], logs["walk_new-1.csv"]["lost"]), (2, 2))
        self.assertEqual(logs["walk_new-1.csv"]["target_name"], "Home A")
        self.assertIsNone(logs["walk_old.csv"]["target_name"])
        _, j = self.ui("GET", "/api/coverage/points?name=walk_new-1.csv")
        pts = sorted(j["points"], key=lambda p: p["time"])
        self.assertEqual(len(pts), 3)      # the row without a fix is not drawn
        self.assertEqual((pts[1]["mode"], pts[1]["hops"], pts[1]["path"], pts[1]["up_path"]), ("dm", 2, "A1.3F", "3F.A1"))
        self.assertIsNone(pts[2]["rssi"])
        # Re-upload under the same name replaces the log.
        code, j = self.cov("walk_old.csv", self.COV_OLD.splitlines()[0] + "\n" + self.COV_OLD.splitlines()[1] + "\n")
        self.assertEqual(j["rows"], 1)
        _, j = self.ui("GET", "/api/coverage/points?name=walk_old.csv")
        self.assertEqual(len(j["points"]), 1)
        # Session API needs a login; delete needs CSRF.
        self.assertEqual(self.req("GET", "/api/coverage")[0], 401)
        self.assertEqual(self.ui("POST", "/api/coverage/delete", {"name": "walk_old.csv"}, csrf=False)[0], 403)
        self.assertEqual(self.ui("POST", "/api/coverage/delete", {"name": "walk_old.csv"})[0], 200)
        self.assertEqual(self.ui("POST", "/api/coverage/delete", {"name": "walk_old.csv"})[0], 404)
        self.assertEqual(self.store.q("SELECT COUNT(*) n FROM coverage_points WHERE log='walk_old.csv'")[0]["n"], 0)

    def test_coverage_strips_near_home(self):
        nb = self.cfg.nodes["home-b"]
        nb.lat, nb.lon = 52.2, 5.2        # first COV_OLD row sits on it
        try:
            code, j = self.cov("near.csv", self.COV_OLD)
            # Second row is ~1.3 km away: kept.
            self.assertEqual((code, j["rows"], j["stripped"]), (200, 2, 1))
            rows = self.store.q("SELECT lat, lon, ok FROM coverage_points WHERE log='near.csv' ORDER BY time")
            self.assertEqual((rows[0]["lat"], rows[0]["lon"], rows[0]["ok"]), (None, None, 1))
            self.assertIsNotNone(rows[1]["lat"])
            old = self.cfg.coverage_home_radius_m
            self.cfg.coverage_home_radius_m = 0
            try:
                self.assertEqual(self.cov("near.csv", self.COV_OLD)[1]["stripped"], 0)
            finally:
                self.cfg.coverage_home_radius_m = old
            self.cfg.coverage_home_radius_m = 2000
            try:
                self.assertEqual(self.cov("near.csv", self.COV_OLD)[1]["stripped"], 2)
            finally:
                self.cfg.coverage_home_radius_m = old
        finally:
            nb.lat = nb.lon = None


    # -- transfer: gzip, ETag / 304, response cache, indexes

    def get_raw(self, path, **headers):
        h = {"Cookie": self.cookie}
        h.update(headers)
        return self.req("GET", path, headers=h)

    def test_api_gzip_and_etag(self):
        self.login()
        for i in range(30):
            self.assertEqual(self.log("home-a", [event(id="%08x" % (0xa0000 + i), text="gzip test message %d" % i)])[0], 200)
        path = "/api/messages?limit=200&meta=1&channel=%23t"
        code, plain, h = self.get_raw(path)
        self.assertEqual(code, 200)
        self.assertIsNone(h.get("Content-Encoding"))
        etag = h["ETag"]
        self.assertEqual(h["Cache-Control"], "no-store")   # API bodies never go to the browser cache
        code, packed, h = self.get_raw(path, **{"Accept-Encoding": "gzip"})
        self.assertEqual((code, h["Content-Encoding"], h["ETag"]), (200, "gzip", etag))
        self.assertLess(len(packed), len(plain))
        self.assertEqual(int(h["Content-Length"]), len(packed))
        self.assertEqual(gzip.decompress(packed), plain)
        # Unchanged: 304 without a body.
        code, body, h = self.get_raw(path, **{"If-None-Match": etag})
        self.assertEqual((code, body, h["ETag"]), (304, b"", etag))
        # A new message changes the body, so the old ETag gets a 200.
        self.assertEqual(self.log("home-a", [event(id="0b0b0b0b", text="after the etag")])[0], 200)
        code, body, h = self.get_raw(path, **{"If-None-Match": etag})
        self.assertEqual(code, 200)
        self.assertNotEqual(h["ETag"], etag)
        self.assertIn("after the etag", [m["text"] for m in json.loads(body)["messages"]])

    def test_response_cache_follows_writes(self):
        self.login()
        hub = type(self).hub
        hub.rcache.clear()
        path = "/api/messages?limit=5&channel=%23t"
        self.get_raw(path)
        self.assertEqual(len(hub.rcache.items), 1)
        code, b1, h1 = self.get_raw(path)
        self.assertEqual(code, 200)
        # A write invalidates the entry even before max age.
        self.assertEqual(self.log("home-a", [event(id="0c0c0c0c", text="cache buster")])[0], 200)
        code, b2, h2 = self.get_raw(path)
        self.assertNotEqual(h1["ETag"], h2["ETag"])
        self.assertEqual(json.loads(b2)[0]["text"], "cache buster")
        # Another session's csrf token is never served from the cache.
        self.assertNotIn("/api/me", homehub.CACHED_GETS)
        # A UI action clears even the ttl entries.
        self.get_raw("/api/stats?days=7")
        self.assertTrue(any(k.startswith("/api/stats?") for k in hub.rcache.items))
        self.ui("POST", "/api/changes/save", {"home": "home-a", "t": int(time.time()) - 60, "text": "rc"})
        self.assertFalse(any(k.startswith("/api/stats?") for k in hub.rcache.items))

    def test_response_cache_rules(self):
        c = homehub.ResponseCache(size=2)
        c.put("a", 1, b"x")
        self.assertIsNotNone(c.get("a", 1, 60))
        self.assertIsNone(c.get("a", 2, 60))          # written since
        c.put("b", 1, b"y")
        self.assertIsNotNone(c.get("b", 2, 60, ttl=30))   # ttl entry ignores writes
        c.items["b"]["t"] -= 31
        self.assertIsNone(c.get("b", 2, 60, ttl=30))
        c.put("c", 1, b"1")
        c.put("d", 1, b"2")
        c.put("e", 1, b"3")
        self.assertEqual(list(c.items), ["d", "e"])   # bounded, oldest out
        c.items["e"]["t"] -= 61
        self.assertIsNone(c.get("e", 1, 60))          # max age

    def test_stale_entry_served_while_recomputing(self):
        """An expired ttl entry is answered at once (X-Stale) and replaced
        by one background recomputation; a UI action still drops it."""
        self.login()
        hub = type(self).hub
        hub.rcache.clear()
        path = "/api/stats?days=7"
        code, b1, h1 = self.get_raw(path)
        self.assertEqual(code, 200)
        self.assertNotIn("X-Stale", h1)
        self.assertIn("desc=miss", h1["Server-Timing"])
        self.assertIn("desc=hit", self.get_raw(path)[2]["Server-Timing"])
        e1 = hub.rcache.items[path]
        e1["t"] -= 31                                  # past the 30 s ttl
        e1["v"] = -1                                   # and written since
        code, b2, h2 = self.get_raw(path)
        self.assertEqual((code, b2, h2.get("X-Stale")), (200, b1, "1"))
        self.assertIn("desc=stale", h2["Server-Timing"])
        for _ in range(100):                           # the background thread stores a new entry
            if hub.rcache.items.get(path) is not e1 and path not in hub.rcache.busy:
                break
            time.sleep(0.05)
        self.assertIsNot(hub.rcache.items[path], e1)
        code, _, h3 = self.get_raw(path)
        self.assertNotIn("X-Stale", h3)
        # Too old to serve: computed inline again.
        hub.rcache.items[path]["t"] -= homehub.CACHE_STALE_MAX + 1
        hub.rcache.items[path]["v"] = -1
        self.assertIn("desc=miss", self.get_raw(path)[2]["Server-Timing"])
        # Endpoints without a ttl are never served stale.
        mp = "/api/messages?limit=5&channel=%23t"
        self.get_raw(mp)
        hub.rcache.items[mp]["v"] = -1
        self.assertNotIn("X-Stale", self.get_raw(mp)[2])
        hub.rcache.clear()                             # the ttl entry would outlive this test

    def test_cache_warmer(self):
        """A warmed rollup path is answered from the cache on its first
        request, and paths a browser asked for recently are warmed too."""
        self.login()
        hub = type(self).hub
        hub.rcache.clear()
        w = homehub.CacheWarmer(hub)
        self.assertEqual(w.warm_once(), len(homehub.WARM_PATHS))
        for path in homehub.WARM_PATHS:
            code, body, h = self.get_raw(path)
            self.assertEqual(code, 200)
            self.assertIn("desc=hit", h["Server-Timing"])
            # Same shape as the answer computed for a request.
            fresh = self.get_raw(path + "&nocache=1")
            self.assertIn("desc=miss", fresh[2]["Server-Timing"])
            self.assertEqual(sorted(json.loads(body)), sorted(json.loads(fresh[1])))
        # Another window: warmed while it was asked for within WARM_KEEP.
        other = "/api/stats?days=7&homes=home-a"
        self.get_raw(other)
        self.assertIn(other, w.paths())
        e1 = hub.rcache.items[other]
        w.warm_once()
        e2 = hub.rcache.items[other]
        self.assertIsNot(e2, e1)
        self.assertEqual(e2["used"], e1["used"])       # warming is not a request
        e2["used"] -= homehub.WARM_KEEP + 1
        self.assertNotIn(other, w.paths())
        # Non-rollup entries are left to their own rules.
        self.get_raw("/api/channels")
        self.assertNotIn("/api/channels", w.paths())
        # An unknown window falls back like the handler does.
        self.assertEqual(homehub.rollup(self.store, self.cfg, "/api/stats/traffic", {"hours": ["5"]})["hours"], 24)
        hub.rcache.clear()

    def test_rollups_do_not_change_with_the_clock(self):
        """The same data a minute later gives the same answer (and so the
        same ETag): the UI rebuilds a page only for new data."""
        now = int(time.time()) // 3600 * 3600 + 600        # mid-bucket: both times fall in the same one
        for fn in (lambda t: homehub.homes_combined(self.store, self.cfg, 3, t),
                   lambda t: homehub.homes_combined(self.store, self.cfg, 30, t),
                   lambda t: homehub.traffic_stats(self.store, self.cfg, 24, t)):
            self.assertEqual(json.dumps(fn(now), sort_keys=True), json.dumps(fn(now + 60), sort_keys=True))
        # /api/stats: only the observed span of a home node that sends no
        # stats events may move (it runs up to the present).
        a, b = (homehub.stats_overview(self.store, self.cfg, 30, t) for t in (now, now + 60))
        for o in (a, b):
            self.assertNotIn("now", o)
            for n in o["adverts"]["nodes"]:
                n.pop("span_s"), n.pop("per_hour"), n.pop("chatty")
        self.assertEqual(json.dumps(a, sort_keys=True), json.dumps(b, sort_keys=True))
        # The change report's "after" window moves in 5-minute steps.
        self.login()
        code, j = self.ui("POST", "/api/changes/save", {"home": "home-a", "t": int(time.time()) - 3600, "text": "clock"})
        self.assertEqual(code, 200)
        code, body, _ = self.get_raw("/api/changes/report?id=%d&hours=24" % j["id"])
        self.assertEqual(code, 200)
        rep = json.loads(body)
        self.assertEqual(rep["now"] % 300, 0)
        self.assertEqual(rep["after"]["t1"], rep["now"])
        self.ui("POST", "/api/changes/delete", {"id": j["id"]})

    def test_stale_cache_rules(self):
        c = homehub.ResponseCache()
        c.put("a", 1, b"x")
        self.assertEqual(c.lookup("a", 1, 60, 30, 900)[1], True)
        c.items["a"]["t"] -= 31
        e, fresh = c.lookup("a", 2, 60, 30, 900)
        self.assertEqual((e["body"], fresh), (b"x", False))
        self.assertIsNone(c.get("a", 2, 60, 30))        # get() only returns fresh entries
        self.assertTrue(c.claim("a"))
        self.assertFalse(c.claim("a"))                  # one recomputation per key
        c.release("a")
        self.assertTrue(c.claim("a"))
        # A body computed before clear() is not stored.
        gen = c.gen
        c.clear()
        c.put("a", 3, b"old", gen)
        self.assertNotIn("a", c.items)
        c.put("a", 3, b"new", c.gen)
        self.assertEqual(c.items["a"]["body"], b"new")
        c.items["a"]["t"] -= 901
        self.assertEqual(c.lookup("a", 9, 60, 30, 900), (None, False))

    def test_node_list_is_served_stale_while_recomputed(self):
        """/api/mesh has no ttl: unchanged data is a plain hit. After a
        write it answers from the old entry at once, marked X-Stale, and
        the recomputed answer follows."""
        self.login()
        path = "/api/mesh?days=7&stale_test=1"
        self.get_raw(path)
        code, _, h = self.get_raw(path)
        self.assertIn("desc=hit", h.get("Server-Timing", ""))
        self.assertIsNone(h.get("X-Stale"))
        self.assertEqual(self.log("home-a", [event(id="000b7a1e", text="a write between two requests")])[0], 200)
        code, _, h = self.get_raw(path)
        self.assertEqual((code, h.get("X-Stale")), (200, "1"))
        self.assertIn("desc=stale", h.get("Server-Timing", ""))
        deadline = time.time() + 5
        while time.time() < deadline:
            time.sleep(homehub.REFRESH_DELAY)
            code, _, h = self.get_raw(path)
            if not h.get("X-Stale"):
                break
        self.assertIsNone(h.get("X-Stale"))
        # Other endpoints without a ttl still compute on the request.
        self.get_raw("/api/channels")
        self.log("home-a", [event(id="000b7a1f", text="another write")])
        self.assertIsNone(self.get_raw("/api/channels")[2].get("X-Stale"))

    def test_static_cached_and_compressed(self):
        code, body, h = self.req("GET", "/static/app.js", headers={"Accept-Encoding": "gzip"})
        self.assertEqual((code, h["Content-Encoding"], h["Cache-Control"]), (200, "gzip", "no-cache"))
        with open(os.path.join(homehub.STATIC, "app.js"), "rb") as f:
            self.assertEqual(gzip.decompress(body), f.read())
        code, body, _ = self.req("GET", "/static/app.js", headers={"If-None-Match": h["ETag"]})
        self.assertEqual((code, body), (304, b""))
        # Small files and binary images go out as they are.
        code, body, h = self.req("GET", "/ezos-icon-32.png", headers={"Accept-Encoding": "gzip"})
        self.assertEqual(code, 200)
        self.assertIsNone(h.get("Content-Encoding"))

    def test_message_fold_index(self):
        plan = " ".join(r[-1] for r in self.store.db.execute(
            "EXPLAIN QUERY PLAN SELECT rowid FROM events WHERE channel=? AND type='chan'"
            " AND received BETWEEN ? AND ? ORDER BY rowid", ("#t", 0, 1)))
        self.assertIn("ev_chan_recv", plan)


class GraphTest(unittest.TestCase):
    """Network graph (Nodes > Graph): links from ADVERT paths, with a hop
    whose hash several repeaters share spread over all of them."""

    NOW = 1800000000

    @staticmethod
    def key(prefix, fill="0"):
        return prefix + fill * (64 - len(prefix))

    def known(self, *nodes):
        return [{"key": k, "name": name, "role": role, "lat": None, "lon": None, "last_seen": self.NOW - age}
                for k, name, role, age in nodes]

    def obs(self, key, path="", hops=0, observer="home-a", adv_ts=1, snr=None):
        return {"key": key, "observer": observer, "adv_ts": adv_ts, "hops": hops, "path": path, "snr": snr,
                "received": self.NOW - 10}

    def graph(self, obs, known, homes=None):
        g = homehub.build_graph(obs, known, homes or {"home-a": None}, self.NOW - 86400)
        ids = [n["id"] for n in g["nodes"]]
        links = {(ids[l["a"]], ids[l["b"]]): l for l in g["links"]}
        return g, {n["id"]: n for n in g["nodes"]}, links

    def test_hash_paths(self):
        obs = [{"observer": "home-a", "path": "a1b2c3", "hops": 3}, {"observer": "home-a", "path": "A1B2C3", "hops": 3},
               {"observer": "home-b", "path": "a1ffb2eec3dd", "hops": 3}, {"observer": "home-a", "path": "", "hops": 0},
               {"observer": "home-a", "path": "a1b", "hops": 1}]
        known = [{"key": "c3" + "0" * 62, "name": "cli", "role": 1, "last_seen": 9},
                 {"key": "c3" + "1" * 62, "name": "rep", "role": 2, "last_seen": 1},
                 {"key": "77" + "0" * 62, "name": "unused", "role": 2, "last_seen": 1}]
        r = homehub.hash_paths(obs, known)
        self.assertEqual(r["hpaths"], [{"h": "home-a", "p": "c3b2a1", "n": 2}, {"h": "home-b", "p": "c3b2a1", "n": 1}])
        self.assertEqual(r["hnames"], {"c3": [["rep", 2], ["cli", 1]]})

    def test_path_hops(self):
        self.assertEqual(homehub.path_hops("a1b2c3", 3), ["a1", "b2", "c3"])
        self.assertEqual(homehub.path_hops("a1b2c3d4", 2), ["a1b2", "c3d4"])
        self.assertEqual(homehub.path_hops("a1b2c3a1b2c3", 2), ["a1b2c3", "a1b2c3"])
        self.assertIsNone(homehub.path_hops("a1b2c3", 2))        # does not divide
        self.assertIsNone(homehub.path_hops("a1b2c3d4" * 2, 2))  # 4-byte hashes are reserved
        self.assertIsNone(homehub.path_hops("", 2))
        self.assertIsNone(homehub.path_hops("a1b", 1))

    def test_certain_path_and_direct_snr(self):
        O, R1, R2 = self.key("0f"), self.key("a1"), self.key("b2")
        known = self.known((O, "origin", 1, 60), (R1, "r1", 2, 60), (R2, "r2", 3, 60))
        g, nodes, links = self.graph([self.obs(O, "a1b2", 2, snr=4.0), self.obs(R2, snr=-6.0, adv_ts=5)], known)
        home = "home:home-a"
        self.assertEqual(set(links), {(O, R1), (R1, R2), (R2, home)})
        for l in links.values():
            self.assertEqual(l["weight"], l["packets"])
        # Both the relayed ADVERT and r2's own one used the last hop; its SNR is their mean.
        self.assertEqual(links[(R2, home)]["packets"], 2)
        self.assertEqual(links[(R2, home)]["snr"], -1.0)
        self.assertIsNone(links[(O, R1)]["snr"])
        self.assertEqual(nodes[home]["kind"], "home")
        self.assertEqual(nodes[home]["heard"], 2)
        self.assertEqual(nodes[O]["adverts"], 1)
        self.assertEqual(nodes[R1]["relayed"], 1)
        self.assertEqual(g["meta"]["hops"], 2)
        self.assertEqual(g["meta"]["ambiguous"], 0)

    def test_ambiguous_hop_spreads_one_over_n(self):
        O = self.key("0f")
        cands = [self.key("a1", f) for f in "123"]
        known = self.known((O, "origin", 1, 60), *[(k, "r%d" % i, 2, 60) for i, k in enumerate(cands)],
                           (self.key("a1", "9"), "client", 1, 60))      # a client never relays
        g, nodes, links = self.graph([self.obs(O, "a1", 1, adv_ts=t) for t in (1, 2)], known)
        home = "home:home-a"
        self.assertEqual(len(links), 6)
        for k in cands:
            for pair in ((O, k), (k, home)):
                self.assertEqual(links[pair]["packets"], 2)
                self.assertAlmostEqual(links[pair]["weight"], 2 / 3, places=2)
            self.assertAlmostEqual(nodes[k]["relayed"], 2 / 3, places=1)
        self.assertNotIn(self.key("a1", "9"), nodes)
        self.assertEqual(g["meta"]["ambiguous"], 2)

    def test_two_ambiguous_hops_multiply(self):
        O = self.key("0f")
        A = [self.key("a1", f) for f in "12"]
        B = [self.key("b2", f) for f in "123"]
        known = self.known((O, "origin", 1, 60), *[(k, "", 2, 60) for k in A + B])
        g, nodes, links = self.graph([self.obs(O, "a1b2", 2)], known)
        home = "home:home-a"
        self.assertEqual(len(links), 2 + 6 + 3)
        for a in A:
            self.assertAlmostEqual(links[(O, a)]["weight"], 1 / 2, places=3)
            for b in B:
                self.assertAlmostEqual(links[(a, b)]["weight"], 1 / 6, places=3)
        for b in B:
            self.assertAlmostEqual(links[(b, home)]["weight"], 1 / 3, places=3)
        # Every cut through the path carries the whole packet.
        self.assertAlmostEqual(sum(links[(a, b)]["weight"] for a in A for b in B), 1, places=2)
        self.assertEqual(g["meta"]["truncated"], 0)

    def test_combination_cap(self):
        O = self.key("0f")
        A = [self.key("a1", "%x" % f) for f in range(1, 6)]     # 5 candidates
        B = [self.key("b2", "%x" % f) for f in range(1, 6)]     # 5 candidates: 25 pairs
        # Lower age = heard more recently = kept first.
        known = self.known((O, "origin", 1, 60), *[(k, "", 2, 100 + i) for i, k in enumerate(A + B)])
        g, nodes, links = self.graph([self.obs(O, "a1b2", 2)], known)
        mid = [k for k in links if k[0] in A and k[1] in B]
        self.assertEqual(len(mid), homehub.GRAPH_MAX_COMBOS)
        self.assertEqual(g["meta"]["truncated"], 1)
        for k in mid:       # the kept pairs keep their true share
            self.assertAlmostEqual(links[k]["weight"], 1 / 25, places=3)
        self.assertNotIn(A[4], [k[0] for k in mid])      # least recently heard left out
        self.assertEqual(len([k for k in links if k[0] == O]), 5)   # 1 x 5 pairs fit

    def test_unknown_hop_is_a_placeholder(self):
        O, R = self.key("0f"), self.key("a1")
        known = self.known((O, "origin", 1, 60), (R, "r", 2, 60))
        g, nodes, links = self.graph([self.obs(O, "a1ee", 2)], known)
        self.assertEqual(nodes["?ee"]["kind"], "unknown")
        self.assertEqual(set(links), {(O, R), ("?ee", R), ("?ee", "home:home-a")})
        self.assertEqual(links[("?ee", R)]["weight"], 1)
        self.assertEqual(g["meta"]["unknown"], 1)

    def test_recent_candidates_win_and_origin_is_excluded(self):
        O, R_new, R_old = self.key("a1", "1"), self.key("a1", "2"), self.key("a1", "3")
        known = self.known((O, "origin", 2, 60), (R_new, "new", 2, 60), (R_old, "old", 2, 40 * 86400))
        g, nodes, links = self.graph([self.obs(O, "a1", 1)], known)
        # The origin shares the hash but cannot be its own first hop; the
        # repeater last heard before the window loses to the current one.
        self.assertEqual(set(links), {(O, R_new), (R_new, "home:home-a")})
        # With nothing heard in the window the old one is still a candidate.
        g, nodes, links = self.graph([self.obs(O, "a1", 1)], self.known((O, "origin", 2, 60), (R_old, "old", 2, 40 * 86400)))
        self.assertEqual(set(links), {(O, R_old), (R_old, "home:home-a")})

    def test_packet_heard_by_two_homes_counts_once(self):
        O, R = self.key("0f"), self.key("a1")
        HB = self.key("cc")
        known = self.known((O, "origin", 1, 60), (R, "r", 2, 60), (HB, "home-b", 2, 60))
        homes = {"home-a": None, "home-b": HB}
        g, nodes, links = self.graph([self.obs(O, "a1", 1), self.obs(O, "a1", 1, observer="home-b"),
                                      self.obs(O, "a1cc", 2, adv_ts=2)], known, homes)
        self.assertEqual(links[(O, R)]["packets"], 2)
        self.assertEqual(links[(R, "home:home-a")]["packets"], 1)
        # home-b's own key in a path is the home node, not a second node.
        self.assertNotIn(HB, nodes)
        self.assertEqual(links[(R, "home:home-b")]["packets"], 2)
        self.assertEqual(links[("home:home-a", "home:home-b")]["packets"], 1)
        self.assertEqual(nodes["home:home-b"]["key"], HB)
        self.assertEqual(g["meta"]["packets"], 2)
        self.assertEqual(g["meta"]["observations"], 3)

    def test_api_graph(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        ini = os.path.join(tmp.name, "hub.ini")
        with open(ini, "w") as f:
            f.write("[server]\nbind=127.0.0.1\nport=0\ndb=hub.db\nsecrets_dir=sec\n"
                    "[node:home-a]\nlat=52.1234567\nlon=5.1234567\n[node:home-b]\n")
        homehub.cmd_init(ini, type("A", (), {"rotate_ui": False})())
        cfg = homehub.Config(ini)
        st = homehub.Store(cfg.db)
        now = int(time.time())
        O, R = self.key("0f"), self.key("a1")
        st.ingest("home-a", [node_event(R, name="rpt", role=2, path="", hops=0, adv_ts=now - 50, ts=now - 50, id="00000001"),
                             node_event(O, name="cli", role=1, path="a1", hops=1, adv_ts=now - 40, ts=now - 40, id="00000002"),
                             # A LAN copy says nothing about home-a's radio links.
                             node_event(O, name="cli", role=1, path="a1", hops=1, adv_ts=now - 30, ts=now - 30, id="00000003",
                                        via_lan=True)])
        st.ingest("home-b", [node_event(O, name="cli", role=1, path="", hops=0, adv_ts=now - 30, ts=now - 30, id="00000003",
                                        node="home-b")])
        g = homehub.rollup(st, cfg, "/api/graph", {"days": ["7"]})
        ids = [n["id"] for n in g["nodes"]]
        pairs = {(ids[l["a"]], ids[l["b"]]): l["packets"] for l in g["links"]}
        self.assertEqual(pairs, {(O, R): 1, (R, "home:home-a"): 2, (O, "home:home-b"): 1})
        self.assertEqual(g["homes"], ["home-a", "home-b"])
        # The position from homehub.ini stays on the hub.
        self.assertNotIn("52.12", json.dumps(g))
        only = homehub.rollup(st, cfg, "/api/graph", {"days": ["7"], "homes": ["home-b"]})
        self.assertEqual([n["id"] for n in only["nodes"]], [O, "home:home-b"])
        self.assertEqual(homehub.rollup(st, cfg, "/api/graph", {"days": ["9"]})["days"], 7)
        self.assertIn("/api/graph?days=7", homehub.WARM_PATHS)
        self.assertIn("/api/graph", homehub.CACHED_GETS)


class FakeDiscord(BaseHTTPRequestHandler):
    """Stands in for a Discord webhook: records bodies, can answer 429."""
    posts = []
    replies = []          # queued (code, body) answers; empty = 204

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        FakeDiscord.posts.append(json.loads(self.rfile.read(n)))
        code, body = FakeDiscord.replies.pop(0) if FakeDiscord.replies else (204, None)
        data = json.dumps(body).encode() if body is not None else b""
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *a):
        pass


class AlertTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = self.tmp.name
        self.dsrv = ThreadingHTTPServer(("127.0.0.1", 0), FakeDiscord)
        threading.Thread(target=self.dsrv.serve_forever, daemon=True).start()
        FakeDiscord.posts, FakeDiscord.replies = [], []
        ini = os.path.join(d, "hub.ini")
        with open(ini, "w") as f:
            f.write("[server]\ndb=hub.db\nsecrets_dir=sec\nbase_url=http://hub.lan:8080/\nmy_names=Base Camp\n"
                    "spam_names=Spammer#\n[alerts]\nmax_posts=5\nwindow_minutes=10\n"
                    "[node:home-a]\nidentities=bot\n")
        homehub.cmd_init(ini, type("A", (), {"rotate_ui": False})())
        self.cfg = homehub.Config(ini)
        self.store = homehub.Store(self.cfg.db)
        self.al = homehub.Alerter(self.cfg, self.store)
        self.al.disk_usage = lambda p: type("U", (), {"total": 100, "free": 90})()
        self.url = "http://127.0.0.1:%d/api/webhooks/1/x" % self.dsrv.server_address[1]
        self.now = int(time.time())

    def tearDown(self):
        self.dsrv.shutdown()
        self.tmp.cleanup()

    def hook(self):
        homehub.write_secret(os.path.join(self.cfg.secrets, "discord_webhook"), self.url)

    def titles(self):
        return [p["embeds"][0]["title"] for p in FakeDiscord.posts]

    def test_no_webhook_and_secret_not_exposed(self):
        self.assertEqual(self.al.send_test()[0], "no_webhook")
        self.hook()
        self.assertEqual(self.al.send_test()[0], "sent")
        ov = json.dumps(self.al.overview())
        self.assertTrue(self.al.overview()["webhook"])
        self.assertNotIn("/api/webhooks/", ov)
        p = FakeDiscord.posts[0]
        self.assertEqual(p["allowed_mentions"], {"parse": []})
        self.assertEqual(p["embeds"][0]["color"], 0x7FE3C4)
        self.assertEqual(p["embeds"][0]["url"], "http://hub.lan:8080/")

    def test_condition_fire_resolve_cooldown(self):
        self.hook()
        now = self.now
        self.al.cond("offline", "home-a", True, "home-a offline", resolved_title="back", now=now)
        self.al.cond("offline", "home-a", True, "home-a offline", resolved_title="back", now=now + 60)
        self.assertEqual(self.titles(), ["home-a offline"])          # no repeat while active
        self.al.cond("offline", "home-a", False, "", resolved_title="home-a back online", now=now + 120)
        self.assertEqual(self.titles()[-1], "Resolved: home-a back online")
        # Comes back within the 30 min cooldown: held back, not sent.
        self.al.cond("offline", "home-a", True, "home-a offline", resolved_title="back", now=now + 180)
        self.assertEqual(len(FakeDiscord.posts), 2)
        # Clears again while held back: no resolve for an unsent alert.
        self.al.cond("offline", "home-a", False, "", resolved_title="back", now=now + 240)
        self.assertEqual(len(FakeDiscord.posts), 2)
        # After the cooldown it fires again.
        self.al.cond("offline", "home-a", True, "home-a offline", resolved_title="back", now=now + 240 + 1900)
        self.assertEqual(len(FakeDiscord.posts), 3)

    def test_planned_wifi_off_is_not_offline(self):
        self.hook()
        now = self.now
        self.store.q("INSERT INTO node_stats (node, last_post) VALUES ('home-a', ?)", (now,))
        # Night window with one hour left, announced now.
        self.al.set_kv("wifi:home-a", {"state": "off", "reason": "night", "max_s": 3600, "at": now})
        self.al.evaluate(now + 40 * 60)
        self.al.evaluate(now + 3600 + 29 * 60)
        self.assertEqual(self.titles(), [])                 # silent on purpose
        self.al.evaluate(now + 3600 + 31 * 60)
        self.assertEqual(self.titles(), ["home-a offline"])   # window + 30 min passed
        # Battery and manual policies have no end time: 24 h, then the alert.
        FakeDiscord.posts.clear()
        self.store.q("INSERT INTO node_stats (node, last_post) VALUES ('home-b', ?)", (now,))
        self.assertIsNotNone(homehub.planned_silence({"state": "off", "reason": "auto", "max_s": 0, "at": now},
                                                     now + 24 * 3600))
        self.assertIsNone(homehub.planned_silence({"state": "off", "reason": "auto", "max_s": 0, "at": now},
                                                  now + 24 * 3600 + 31 * 60))
        # Heard again after the announcement: WiFi is back, whatever was said.
        self.assertIsNone(homehub.planned_silence({"state": "off", "reason": "auto", "max_s": 0, "at": now},
                                                  now + 600, last=now + 300))
        self.assertIsNone(homehub.planned_silence({"state": "on", "reason": "auto", "max_s": 0, "at": now}, now + 5))
        self.assertIsNone(homehub.planned_silence(None, now))

    def test_offline_from_node_stats(self):
        self.hook()
        self.store.q("INSERT INTO node_stats (node, last_post) VALUES ('home-a', ?)", (self.now - 3600,))
        self.al.evaluate(self.now)
        self.assertIn("home-a offline", self.titles())
        self.store.q("UPDATE node_stats SET last_post=?", (self.now + 50,))
        self.al.evaluate(self.now + 60)
        self.assertIn("Resolved: home-a back online", self.titles())

    def test_rate_limit_and_429(self):
        self.hook()
        for i in range(7):
            self.al.event("reboot", "n%d" % i, "reboot %d" % i, now=self.now)
        self.assertEqual(len(FakeDiscord.posts), 5)                  # max_posts=5
        log = self.store.q("SELECT status FROM alert_log ORDER BY id")
        self.assertEqual([r["status"] for r in log][-2:], ["ratelimited", "ratelimited"])
        # Discord 429 with a short retry_after: retried once and sent.
        al = homehub.Alerter(self.cfg, self.store)
        FakeDiscord.replies = [(429, {"retry_after": 0.2})]
        self.assertEqual(al.event("reboot", "x", "x", now=self.now), "sent")
        # A long retry_after blocks further sends until it passes.
        FakeDiscord.replies = [(429, {"retry_after": 120})]
        self.assertEqual(al.event("reboot", "y", "y", now=self.now), "ratelimited")
        n = len(FakeDiscord.posts)
        self.assertEqual(al.event("reboot", "z", "z", now=self.now), "ratelimited")
        self.assertEqual(len(FakeDiscord.posts), n)

    def test_quiet_hours_defer_condition(self):
        self.hook()
        lt = time.localtime(self.now)
        start = "%02d:%02d" % (lt.tm_hour, lt.tm_min)
        end = time.strftime("%H:%M", time.localtime(self.now + 600))
        self.al.update_settings({"global": {"quiet_start": start, "quiet_end": end}})
        self.al.cond("disk", "hub", True, "disk low", now=self.now)
        self.assertEqual(FakeDiscord.posts, [])
        self.al.cond("disk", "hub", True, "disk low", now=self.now + 700)   # still true after quiet hours
        self.assertEqual(self.titles(), ["disk low"])

    def test_settings_validation(self):
        with self.assertRaises(ValueError):
            self.al.update_settings({"types": {"busy": {"params": {"pct": 500}}}})
        with self.assertRaises(ValueError):
            self.al.update_settings({"types": {"nope": {}}})
        with self.assertRaises(ValueError):
            self.al.update_settings({"global": {"quiet_start": "25:00"}})
        s = self.al.update_settings({"types": {"busy": {"enabled": False, "params": {"pct": 40}}}})
        self.assertEqual((s["types"]["busy"]["enabled"], s["types"]["busy"]["params"]["pct"]), (False, 40))
        self.assertFalse(s["types"]["spam"]["enabled"])
        self.assertEqual(s["types"]["spam"]["params"]["count"], 30)

    def stat(self, t, chg, mv, pct=79, node="home-a"):
        self.store.q("INSERT INTO home_stats (node, boot, up, t, dur, received, batt_pct, batt_mv, batt_chg)"
                     " VALUES (?,1,?,?,300,?,?,?,?)", (node, t, t, t, pct, mv, chg))

    def on_batt_run(self, seq, start):
        """Feeds (charge, mV) reports 5 min apart, evaluating after each;
        returns the on_batt titles posted."""
        t = start
        for chg, mv in seq:
            self.stat(t, chg, mv)
            self.al._battery(t, self.al.settings()["global"], self.al.settings()["types"])
            t += 300
        return [x for x in self.titles() if "battery" in x or "power" in x]

    def test_on_batt_flapping_full_cell_is_quiet(self):
        # home-b, 2026-12-28 03:00-06:30: a powerbank holds the cell near
        # 4.0 V and the firmware's trend flips discharging/unknown.
        self.hook()
        start = self.now - 86400
        self.stat(start - 600, "charging", 4150)
        seq = ([("unknown", 4018)] * 3 + [("discharging", 4008)] * 4 + [("discharging", 4003)]
               + [("unknown", 4003), ("unknown", 4008), ("discharging", 4003)] + [("unknown", 4008)] * 5
               + [("discharging", 4003), ("unknown", 4008)] * 3 + [("discharging", 4008)] * 2)
        self.assertEqual(self.on_batt_run(seq, start), [])

    def test_on_batt_needs_consecutive_reports_and_rearms(self):
        self.hook()
        self.al.update_settings({"types": {"on_batt": {"params": {"hold_mv": 0}}}})
        start = self.now - 86400
        self.stat(start - 600, "charging", 4150)
        # Two discharging reports with a blip between: nothing.
        self.assertEqual(self.on_batt_run([("discharging", 3950), ("unknown", 3950), ("discharging", 3940),
                                           ("discharging", 3930)], start), [])
        # Third in a row fires; one "unknown" in between does not resolve.
        t = start + 4 * 300
        got = self.on_batt_run([("discharging", 3920), ("unknown", 3920), ("discharging", 3910)], t)
        self.assertEqual(got, ["home-a is on battery (external power lost)"])
        t += 3 * 300
        got = self.on_batt_run([("charging", 4000)] * 3, t)
        self.assertEqual(got[-1], "Resolved: home-a has external power again")
        # Back on battery 30 min later: held back by the 2 h re-arm...
        t += 3 * 300 + 1800
        self.assertEqual(len(self.on_batt_run([("discharging", 3900)] * 6, t)), 2)
        # ...and sent once the re-arm is over while still on battery.
        t += 6 * 300
        got = self.on_batt_run([("discharging", 3800)] * 20, t)
        self.assertEqual(len(got), 3)
        self.assertEqual(got[-1], "home-a is on battery (external power lost)")

    def test_on_batt_real_loss_above_hold_still_fires_when_dropping(self):
        self.hook()
        start = self.now - 86400
        self.stat(start - 600, "full", 4180)
        got = self.on_batt_run([("discharging", 4120), ("discharging", 4090), ("discharging", 4060)], start)
        self.assertEqual(got, ["home-a is on battery (external power lost)"])

    def test_spam_wave_calm(self):
        self.hook()
        self.al.update_settings({"types": {"spam": {"enabled": True}}})
        rows = [event(id="%08x" % (0x5000 + i), text="buy", **{"from": "Spammer%d" % i}) for i in range(31)]
        self.store.ingest("home-a", rows)
        self.al.evaluate(self.now)
        self.assertEqual(len([t for t in self.titles() if t.startswith("Spam wave")]), 1)
        self.assertIn("Spammer#", FakeDiscord.posts[-1]["embeds"][0]["fields"][0]["value"])
        # Clears: no resolved message for this type; a new wave the same
        # day is not sent again.
        self.al.evaluate(self.now + 700)
        self.store.ingest("home-a", [event(id="%08x" % (0x6000 + i), text="buy", **{"from": "Spammer%d" % i})
                                     for i in range(31)])
        self.store.q("UPDATE events SET received=? WHERE eid LIKE '00006%'", (self.now + 7 * 3600,))
        self.al.evaluate(self.now + 7 * 3600 + 60)
        self.assertEqual(len([t for t in self.titles() if "Spam" in t]), 1)
        self.assertEqual(self.store.q("SELECT status FROM alert_log WHERE type='spam' ORDER BY id DESC")[0]["status"],
                         "cooldown")

    def test_mention_and_dm_without_text(self):
        self.hook()
        self.al.update_settings({"types": {"mention": {"enabled": True}}})
        self.al.evaluate(self.now)                                   # sets the high-water mark
        self.store.ingest("home-a", [event(id="0000c001", text="hi @[Base Camp] secret"),
                                     event(id="0000c002", text="nothing"),
                                     event(id="0000c003", type="dm", to="bot", from_key="ab" * 32, text="psst")])
        self.al.evaluate(self.now + 1)
        self.assertEqual(self.titles(), ["Mention in #t by bob", "DM to bot from bob"])
        body = json.dumps(FakeDiscord.posts)
        self.assertNotIn("secret", body)
        self.assertNotIn("psst", body)
        self.assertNotIn("ab" * 32, body)

    def test_mention_resend_alerts_once(self):
        self.hook()
        self.al.update_settings({"types": {"mention": {"enabled": True}}})
        self.al.evaluate(self.now)
        self.store.ingest("home-a", [event(id="0000c101", text="yo @[Base Camp]"),
                                     event(id="0000c102", text="yo @[Base Camp]", **{"from": "bob "}),
                                     event(id="0000c103", text="yo @[Base Camp] ", **{"from": "bob  "})])
        self.al.evaluate(self.now + 1)
        self.assertEqual(self.titles(), ["Mention in #t by bob"])

    def test_reboot_and_firmware(self):
        self.hook()
        poll = type("P", (), {"results": {"home-a": {"code": 200, "at": self.now, "body": {"boot": 5, "fw": "v1"}}}})()
        self.al.poller = poll
        self.al.evaluate(self.now)
        self.assertEqual(FakeDiscord.posts, [])                      # first sight: nothing
        poll.results["home-a"]["body"] = {"boot": 6, "fw": "v1"}
        self.al.evaluate(self.now + 60)
        self.assertEqual(self.titles(), ["home-a rebooted"])
        poll.results["home-a"]["body"] = {"boot": 7, "fw": "v2"}
        self.al.evaluate(self.now + 120)
        self.assertEqual(self.titles()[-1], "home-a updated to v2")

    def test_battery_and_disk(self):
        self.hook()
        self.store.ingest("home-a", [stats_event(up=300, ts=self.now - 600, batt_mv=3700, batt_pct=50, batt_chg="charging"),
                                     stats_event(up=600, ts=self.now - 300, batt_mv=3500, batt_pct=8, batt_chg="discharging")])
        self.al.disk_usage = lambda p: type("U", (), {"total": 100, "free": 5})()
        self.al.update_settings({"types": {"on_batt": {"params": {"reports": 1}}}})
        self.al.evaluate(self.now)
        t = self.titles()
        self.assertIn("home-a battery low: 8%", t)
        self.assertIn("home-a battery critical: 8%", t)
        self.assertIn("home-a is on battery (external power lost)", t)
        self.assertIn("Hub disk space low: 5% free", t)


class ThreeHomesTest(unittest.TestCase):
    """The home node filter and the overlap view with three home nodes,
    so nothing silently assumes exactly two."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        ini = os.path.join(cls.tmp.name, "hub.ini")
        with open(ini, "w") as f:
            f.write("[server]\nbind=127.0.0.1\nport=0\ndb=hub.db\nsecrets_dir=sec\n"
                    "[node:home-a]\nchannels=#t\n[node:home-b]\nchannels=#b\n[node:home-c]\n")
        homehub.cmd_init(ini, type("A", (), {"rotate_ui": False})())
        cls.cfg = homehub.Config(ini)
        cls.st = homehub.Store(cls.cfg.db)
        st, now = cls.st, int(time.time())
        cls.now = now
        k = lambda i: ("%02x" % i) * 32
        # Node 1: all three homes; 2: a and b; 3: only c; 4: only a.
        heard = {1: "abc", 2: "ab", 3: "c", 4: "a"}
        for i, homes in heard.items():
            for h in homes:
                st.ingest("home-" + h, [node_event(k(i), name="n%d" % i, id="%08x" % (0x7000 + i * 16 + ord(h)),
                                                   adv_ts=now - 100 + i, ts=now - 100 + i,
                                                   rssi=-60 - ord(h) + ord("a") - i, node="home-" + h)])
        st.ingest("home-a", [event(id="0000d001", text="from a", ts=now)])
        st.ingest("home-c", [event(id="0000d002", channel="#c", text="from c", ts=now, node="home-c")])
        for h, rx in (("a", 10), ("b", 20), ("c", 40)):
            st.ingest("home-" + h, [stats_event(up=300, ts=now - 300, rx=rx, node="home-" + h)])

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def test_unique_packets_hourly_memo(self):
        """homes_combined keeps the unique-packet sums of closed hours
        (traffic_unique); a part that arrives late for such an hour, and
        pruning, drop what was kept."""
        st = homehub.Store(os.path.join(self.tmp.name, "memo.db"))
        now = int(time.time()) // 3600 * 3600 + 900
        old = now - 5 * 3600                             # a closed hour
        names = ["home-a", "home-c"]

        def brute():
            best, per = {}, {n: 0 for n in names}
            for r in st.q("SELECT node, hour, kind, ptype, hash, n FROM traffic_hourly"):
                if r["node"] in per and r["hour"] >= now - 86400:
                    per[r["node"]] += r["n"]
                    k = (r["hour"], r["kind"], r["ptype"], r["hash"])
                    best[k] = max(best.get(k, 0), r["n"])
            return sum(best.values()), per

        def got():
            u = homehub.homes_combined(st, self.cfg, 1, now=now, homes=names)["unique"]
            return sum(u["total"]), {n: sum(v) for n, v in u["per_home"].items()}

        st.ingest("home-a", [traffic_event(up=3600, ts=old, rows=[[0x12, 0xaa, 3], [0x40, 0xbb, 4]], boot=1, node="home-a")])
        st.ingest("home-c", [traffic_event(up=3600, ts=old, rows=[[0x12, 0xaa, 5]], boot=1, node="home-c")])
        st.ingest("home-b", [traffic_event(up=3600, ts=old, rows=[[0x12, 0xaa, 50]], boot=1, node="home-b")])   # not selected
        st.ingest("home-a", [traffic_event(up=7200, ts=now, rows=[[0x12, 0xaa, 2]], boot=1, node="home-a")])     # current hour
        self.assertEqual(got(), (5 + 4 + 2, {"home-a": 9, "home-c": 5}))
        self.assertEqual(got(), brute())
        memo = st.uniq_memo[tuple(names)]
        hour = (old - 150) // 3600 * 3600
        self.assertEqual(memo[hour], (9, {"home-a": 7, "home-c": 5}))
        self.assertNotIn(now // 3600 * 3600, memo)       # the running hour is always read
        # A late part for the closed hour and more traffic in the current one.
        st.ingest("home-c", [traffic_event(up=3900, ts=old + 60, rows=[[0x12, 0xaa, 4], [0x25, 0x3c, 1]], boot=1, node="home-c")])
        self.assertNotIn(hour, memo)
        st.ingest("home-a", [traffic_event(up=7500, ts=now + 60, rows=[[0x12, 0xaa, 1]], boot=1, node="home-a")])
        self.assertEqual(got(), brute())
        self.assertEqual(got()[0], 9 + 1 + 4 + 3)
        # Other selections have their own sums.
        u = homehub.homes_combined(st, self.cfg, 1, now=now, homes=["home-b"])["unique"]
        self.assertEqual(sum(u["total"]), 50)
        st.prune(30, traffic_days=0)
        self.assertEqual(st.uniq_memo, {})
        self.assertEqual(got()[0], 0)

    def test_parse_homes(self):
        names = ["home-a", "home-b", "home-c"]
        self.assertIsNone(homehub.parse_homes(None, names))
        self.assertIsNone(homehub.parse_homes("", names))
        self.assertIsNone(homehub.parse_homes("home-a,home-b,home-c", names))   # all = no filter
        self.assertIsNone(homehub.parse_homes("nope", names))
        self.assertEqual(homehub.parse_homes("home-c, home-a,nope", names), ["home-a", "home-c"])

    def test_overlap_n_homes(self):
        o = homehub.mesh_overlap(self.st.mesh_nodes(7), list(self.cfg.nodes))
        self.assertEqual(o["n"], 3)
        self.assertEqual({b["k"]: b["n"] for b in o["buckets"]}, {1: 2, 2: 1, 3: 1})
        homes = {h["name"]: h for h in o["homes"]}
        self.assertEqual({n: (h["heard"], h["only"]) for n, h in homes.items()},
                         {"home-a": (3, 1), "home-b": (2, 0), "home-c": (2, 1)})
        row = {r["name"]: r for r in o["nodes"]}
        self.assertEqual(row["n1"]["by"], ["home-a", "home-b", "home-c"])
        self.assertEqual(row["n1"]["best"], "home-a")
        self.assertEqual(row["n3"]["k"], 1)

    def test_filter_mesh_and_overlap_subset(self):
        sel = ["home-b", "home-c"]
        nodes = self.st.mesh_nodes(7, sel)
        self.assertEqual(sorted(n["name"] for n in nodes), ["n1", "n2", "n3"])     # n4 only a
        self.assertTrue(all(s["observer"] in sel for n in nodes for s in n["seen"]))
        o = homehub.mesh_overlap(nodes, sel)
        self.assertEqual({b["k"]: b["n"] for b in o["buckets"]}, {1: 2, 2: 1})

    def test_filter_stats(self):
        all_ = homehub.stats_overview(self.st, self.cfg, 7, now=self.now)
        self.assertEqual(sorted(h["node"] for h in all_["homes"]), ["home-a", "home-b", "home-c"])
        one = homehub.stats_overview(self.st, self.cfg, 7, now=self.now, homes=["home-c"])
        self.assertEqual([h["node"] for h in one["homes"]], ["home-c"])
        self.assertEqual({c["channel"] for c in one["channels"]}, {"#c"})
        self.assertEqual(one["nodes"][-1]["active"], 2)                      # n1, n3
        self.assertEqual(sum(d["new"] for d in one["nodes"]), 2)
        self.assertEqual(all_["nodes"][-1]["active"], 4)
        adv = {r["key"][:2] for r in one["adverts"]["nodes"]}
        self.assertEqual(adv, {"01", "03"})
        tr = homehub.traffic_stats(self.st, self.cfg, 24, now=self.now, homes=["home-b"])
        self.assertEqual(tr["other"], [])

    def test_homes_combined(self):
        st, now = self.st, self.now
        # The same packet hash heard by a (3x) and c (5x): unique counts 5.
        for h, n in (("a", 3), ("c", 5)):
            st.ingest("home-" + h, [traffic_event(up=600, ts=now - 300, rows=[[0x12, 0x5e, n]],
                                                  node="home-" + h, boot=9)])
        st.q("INSERT INTO alert_log (t, type, subject, kind, title, status) VALUES"
             " (?, 'mailbox', 'home-c:2', 'fire', 'x', 'sent'), (?, 'offline', 'home-a', 'fire', 'y', 'sent'),"
             " (?, 'disk', 'disk', 'fire', 'z', 'sent')", (now - 60, now - 60, now - 60))
        rx = {"home-a": 10, "home-b": 20, "home-c": 40}
        for sel, want in ((None, ["home-a", "home-b", "home-c"]), (["home-a", "home-c"], ["home-a", "home-c"]),
                          (["home-b"], ["home-b"])):
            j = homehub.homes_combined(st, self.cfg, 1, now=now, homes=sel)
            self.assertEqual(j["homes"], want)
            self.assertEqual(sorted(j["per_home"]), want)
            self.assertEqual(j["step"], 300)
            for n in want:
                self.assertEqual(len(j["per_home"][n]["rx"]), len(j["x"]))
                self.assertEqual(sum(v or 0 for v in j["per_home"][n]["rx"]), rx[n])
                self.assertEqual([v for v in j["per_home"][n]["noise_avg"] if v is not None], [-117.0])
            self.assertEqual(sum(v or 0 for v in j["total"]["rx"]), sum(rx[n] for n in want))
            adv = {t["type"]: t for t in j["types"]}["ADVERT"]
            self.assertEqual(adv["n"], 6 * len(want))
            self.assertEqual(set(adv["per_home"]), set(want))
            uniq = sum(j["unique"]["total"])
            self.assertEqual(uniq, {3: 5, 2: 5, 1: 0}[len(want)])
            self.assertEqual(sum(sum(v) for v in j["unique"]["per_home"].values()),
                             {3: 8, 2: 8, 1: 0}[len(want)])
            self.assertEqual(sum(j["mailbox"].get("home-c", [0])), 1 if "home-c" in want else 0)
            self.assertEqual(sum(j["alerts"].get("home-a", [0])), 1 if "home-a" in want else 0)
            self.assertTrue(all(r["home"] in want for r in j["alert_log"]))
        self.assertEqual(homehub.homes_combined(st, self.cfg, 30, now=now)["step"], 3600)
        self.assertEqual(homehub.homes_combined(st, self.cfg, 90, now=now)["step"], 86400)
        d = homehub.homes_combined(st, self.cfg, 30, now=now, homes=["home-c"])
        self.assertEqual(sum(v or 0 for v in d["per_home"]["home-c"]["rx"]), 40)
        st.q("DELETE FROM alert_log")

    def test_home_overview(self):
        res = {"home-a": {"code": 200, "at": self.now, "body": {
            "fw": "v1.2.3-test", "reset": "ota", "ota": "ok", "boot": 7, "mbox": {"n": 2, "away": True}}}}
        ov = {h["name"]: h for h in homehub.home_overview(self.st, self.cfg, None, res, now=self.now)}
        self.assertEqual(len(ov), 3)
        self.assertEqual((ov["home-a"]["fw"], ov["home-a"]["reset"], ov["home-a"]["mbox"]["n"]),
                         ("v1.2.3-test", "ota", 2))
        self.assertTrue(ov["home-a"]["online"])
        self.assertIsNone(ov["home-b"]["fw"])          # older firmware: field absent
        self.assertEqual(homehub.alert_subject_home("home-a:fallback", ov), "home-a")
        self.assertIsNone(homehub.alert_subject_home("disk", ov))


class ChangeReportTest(unittest.TestCase):
    """Before / after report of an antenna change on home-a, with home-b
    and home-c as the control, on synthetic node_obs and home_stats."""

    T = 1760000000

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        ini = os.path.join(self.tmp.name, "hub.ini")
        with open(ini, "w") as f:
            f.write("[server]\nbind=127.0.0.1\nport=0\ndb=hub.db\nsecrets_dir=sec\n"
                    "[node:home-a]\n[node:home-b]\n[node:home-c]\n")
        homehub.cmd_init(ini, type("A", (), {"rotate_ui": False})())
        self.cfg = homehub.Config(ini)
        self.st = homehub.Store(self.cfg.db)
        self.n = 0

    def tearDown(self):
        self.st.db.close()
        self.tmp.cleanup()

    def obs(self, observer, key, t, rssi, snr=None, hops=0, via_lan=0):
        self.n += 1
        self.st.db.execute("INSERT INTO node_obs (key, observer, adv_ts, rssi, snr, hops, via_lan, source, received)"
                           " VALUES (?,?,?,?,?,?,?,?,?)",
                           (key, observer, self.n, rssi, rssi / 10.0 if snr is None else snr, hops, via_lan,
                            "push", t))

    def heard(self, observer, key, base, shift, samples=6, hours=24):
        """`samples` observations per window, before at `base` dBm and
        after at base + shift."""
        for i in range(samples):
            off = (i + 1) * hours * 3600 // (samples + 1)
            self.obs(observer, key, self.T - off, base + (i % 3) - 1)
            self.obs(observer, key, self.T + off, base + shift + (i % 3) - 1)

    def stats(self, node, t0, t1, noise, rx=60):
        for t in range(t0 + 300, t1 + 1, 300):
            self.st.db.execute("INSERT INTO home_stats (node, boot, up, t, dur, rx, noise_n, noise_avg, received)"
                               " VALUES (?,?,?,?,?,?,?,?,?)", (node, 1, t, t, 300, rx, 100, noise, t))

    def report(self, hours=24, now=None):
        ch = {"id": 1, "home": "home-a", "t": self.T, "text": "dipole"}
        return homehub.change_report(self.st, self.cfg, ch, hours, now=now or self.T + 2 * 86400)

    def test_percentiles(self):
        self.assertIsNone(homehub._pct([], 50))
        self.assertEqual(homehub._pct([4.0], 90), 4.0)
        v = list(range(11))
        self.assertEqual((homehub._pct(v, 10), homehub._pct(v, 50), homehub._pct(v, 90)), (1, 5, 9))
        self.assertEqual(homehub._pct([1, 2], 50), 1.5)

    def test_signal_series(self):
        now = self.T + 3600
        b = (now - 1800) // 300 * 300 + 60        # inside one 5-minute bucket
        for r in (-100, -90, -80, -70, -60):
            self.obs("home-a", "aa" * 32, b, r, snr=r / 10.0)
        # Relayed and LAN copies are not direct: excluded.
        self.obs("home-a", "bb" * 32, b, -20, hops=1)
        self.obs("home-a", "cc" * 32, b, -20, via_lan=1)
        # Two samples in the next bucket: below SIGNAL_MIN_N.
        self.obs("home-a", "aa" * 32, b + 300, -95)
        self.obs("home-a", "dd" * 32, b + 300, -85)
        self.obs("home-b", "aa" * 32, b, -50)
        self.stats("home-a", b - 60 - 300, b - 60 + 300, -110)
        sg = homehub.homes_signal(self.st, ["home-a", "home-b"], 1, now, 300)
        x = sg["x"].index((b // 300 + 1) * 300)
        a = sg["per_home"]["home-a"]
        self.assertEqual(a["rssi"][x], {"p10": -96.0, "med": -80.0, "p90": -64.0, "n": 5})
        self.assertEqual(a["snr"][x]["med"], -8.0)
        self.assertEqual(a["margin"][x]["med"], 30.0)                   # -80 over -110
        self.assertEqual(a["rssi"][x + 1]["n"], 2)
        self.assertLess(a["rssi"][x + 1]["n"], sg["min_n"])
        self.assertIsNone(a["margin"][x + 1])                           # no noise there
        self.assertEqual(sum(1 for v in a["rssi"] if v), 2)
        self.assertEqual(sg["per_home"]["home-b"]["rssi"][x]["med"], -50.0)
        self.assertIsNone(sg["per_home"]["home-b"]["margin"][x])
        # Home filter: only the selected home node is returned.
        sg = homehub.homes_combined(self.st, self.cfg, 1, now=now, homes=["home-b"])["signal"]
        self.assertEqual(list(sg["per_home"]), ["home-b"])
        # Most 5-minute buckets below SIGNAL_MIN_N: the day is drawn hourly.
        self.assertEqual(homehub.homes_signal(self.st, ["home-a", "home-b"], 1, now)["step"], 3600)
        self.assertEqual(homehub.homes_signal(self.st, ["home-a"], 1, now)["step"], 300)
        # Hourly buckets beyond a day.
        self.assertEqual(homehub.homes_signal(self.st, ["home-a"], 3, now)["step"], 3600)

    def test_paired_deltas_and_control(self):
        k = lambda i: ("%02x" % i) * 32
        # Eight nodes home-a hears directly in both windows, each 6 dB
        # stronger after; their levels differ so only pairing gives 6.
        for i in range(8):
            self.heard("home-a", k(i), -110 + 5 * i, 6)
        # The mesh got 2 dB louder overall: the control homes see +2.
        for i in range(4):
            self.heard("home-b", k(i), -100, 2)
            self.heard("home-c", k(i + 4), -95, 2)
        # Lost / gained, and copies that must not count (relayed, LAN).
        self.heard("home-a", k(40), -112, 0)
        self.obs("home-a", k(41), self.T - 600, -100)
        self.obs("home-a", k(42), self.T + 600, -101)
        self.obs("home-a", k(43), self.T + 700, -50, hops=2)
        self.obs("home-a", k(44), self.T + 800, -50, via_lan=1)
        # A loud stranger only after the change: a pooled median would
        # move, the paired one does not.
        for i in range(30):
            self.obs("home-a", k(45), self.T + 100 + i, -40)
        self.stats("home-a", self.T - 86400, self.T, -117.0, rx=60)
        self.stats("home-a", self.T, self.T + 86400, -114.5, rx=90)
        r = self.report()
        self.assertTrue(r["complete"])
        s = r["signal"]
        self.assertEqual(s["pairs"], 9)
        self.assertEqual(s["rssi_delta"], 6)
        self.assertEqual(r["control"]["pairs"], 8)
        self.assertEqual(r["control"]["rssi_delta"], 2)
        self.assertEqual(r["relative"]["rssi_delta"], 4)
        self.assertEqual({h["home"]: h["pairs"] for h in r["control"]["homes"]}, {"home-b": 4, "home-c": 4})
        self.assertEqual([g["key"] for g in r["direct"]["gained"]], [k(42), k(45)])
        self.assertEqual([g["key"] for g in r["direct"]["lost"]], [k(41)])
        self.assertEqual((r["direct"]["before"], r["direct"]["after"]), (10, 11))
        self.assertEqual((r["noise"]["before"], r["noise"]["after"], r["noise"]["delta"]), (-117.0, -114.5, 2.5))
        p = r["packets"]
        self.assertEqual((p["before"]["rx_per_h"], p["after"]["rx_per_h"]), (720.0, 1080.0))
        self.assertEqual(r["confidence"], "ok")

    def test_insufficient_data(self):
        k = lambda i: ("%02x" % i) * 32
        self.heard("home-a", k(1), -100, 3, samples=2)
        # Six hours after the change of a 24-hour window.
        r = self.report(now=self.T + 6 * 3600)
        self.assertFalse(r["complete"])
        self.assertEqual(r["collected_h"], 6)
        self.assertEqual(r["confidence"], "low")
        self.assertIsNone(r["control"]["rssi_delta"])
        self.assertIsNone(r["relative"]["rssi_delta"])
        self.assertIsNone(r["noise"]["delta"])
        self.assertTrue(any("collecting: 6 h of 24 h" in n for n in r["notes"]))
        self.assertTrue(any("no control" in n for n in r["notes"]))
        empty = homehub.change_report(self.st, self.cfg, {"id": 2, "home": "home-b", "t": self.T, "text": "x"},
                                      6, now=self.T - 10)
        self.assertEqual((empty["signal"]["pairs"], empty["collected_h"]), (0, 0))
        self.assertIsNone(empty["packets"]["after"]["rx_per_h"])

    def test_schema_upgrade_adds_changes(self):
        self.st.db.execute("DROP TABLE changes")
        self.st.db.execute("PRAGMA user_version=7")
        self.st.db.close()
        st = homehub.Store(self.cfg.db)
        self.assertIsNotNone(st.backup_path)
        self.assertTrue(os.path.exists(st.backup_path))
        self.assertEqual(st.q("SELECT COUNT(*) n FROM changes")[0]["n"], 0)
        self.st = st


class SignalModelTest(unittest.TestCase):
    """signal_model(): node-relative reception index, bootstrap band,
    smoothing and home-vs-home differences on synthetic node_obs."""

    T = 1760000000          # whole hour

    def setUp(self):
        import random
        self.rnd = random.Random(7)
        self.tmp = tempfile.TemporaryDirectory()
        ini = os.path.join(self.tmp.name, "hub.ini")
        with open(ini, "w") as f:
            f.write("[server]\nbind=127.0.0.1\nport=0\ndb=hub.db\nsecrets_dir=sec\n"
                    "[node:home-a]\n[node:home-b]\n")
        homehub.cmd_init(ini, type("A", (), {"rotate_ui": False})())
        self.st = homehub.Store(homehub.Config(ini).db)
        self.n = 0

    def tearDown(self):
        self.st.db.close()
        self.tmp.cleanup()

    def obs(self, observer, key, t, snr, adv_ts=None):
        self.n += 1
        self.st.db.execute("INSERT INTO node_obs (key, observer, adv_ts, rssi, snr, hops, via_lan, source, received)"
                           " VALUES (?,?,?,?,?,0,0,'push',?)",
                           (key, observer, adv_ts or self.n, round(snr - 100), snr, t))

    def model(self, days=3, now=None, homes=("home-a",)):
        return homehub.signal_model(self.st, list(homes), days, now or self.T, 3600)

    def at(self, m, t):
        """Index of the hourly bucket containing t."""
        return (t - (self.T - 3 * 86400) // 3600 * 3600) // 3600

    def steady(self, nodes, hours, step_at=None, shift=0.0, home="home-a", jitter=1.0):
        """Every node heard twice an hour at its own level (-10..+8 dB),
        plus `shift` dB from step_at on."""
        for h in range(hours):
            t0 = self.T - hours * 3600 + h * 3600
            for k in range(nodes):
                for j in range(2):
                    t = t0 + 600 + j * 1200 + k
                    v = -10 + 3 * k + self.rnd.uniform(-jitter, jitter)
                    if step_at is not None and t >= step_at:
                        v += shift
                    self.obs(home, ("%02x" % k) * 32, t, v)

    def test_composition_change_does_not_move_index(self):
        self.steady(6, 10 * 24)
        # A weak node heard only on alternate days: when it is there the
        # raw median drops, the node-relative index should not.
        weak = "ee" * 32
        for d in range(10):
            if d % 2:
                continue
            for h in range(24):
                for j in range(3):
                    self.obs("home-a", weak, self.T - (10 - d) * 86400 + h * 3600 + 100 + j * 900,
                             -18 + self.rnd.uniform(-1, 1))
        m = self.model()["per_home"]["home-a"]["snr"]
        got = [v for v in m["est"] if v is not None]
        self.assertGreater(len(got), 60)
        self.assertLess(max(abs(v) for v in got), 1.0)
        raw = homehub.homes_signal(self.st, ["home-a"], 3, self.T, 3600)["per_home"]["home-a"]["snr"]
        meds = [v["med"] for v in raw if v]
        self.assertGreater(max(meds) - min(meds), 2.0)   # the raw median does move

    def test_uniform_step_shows_as_step(self):
        step_at = self.T - 86400
        self.steady(8, 10 * 24, step_at=step_at, shift=3.0)
        m = self.model()["per_home"]["home-a"]["snr"]
        before = [v for i, v in enumerate(m["est"][:self.at(m, step_at)]) if v is not None]
        after = [v for v in m["est"][self.at(m, step_at):] if v is not None]
        self.assertAlmostEqual(sum(before) / len(before), 0, delta=0.5)
        self.assertAlmostEqual(sum(after) / len(after), 3, delta=0.5)
        self.assertAlmostEqual(m["smooth"][-2], 3, delta=0.6)

    def test_pair_difference_recovers_offset(self):
        for i in range(300):
            t = self.T - 3 * 86400 + i * 800
            key = ("%02x" % (i % 9)) * 32
            v = self.rnd.uniform(-12, 8)
            self.obs("home-a", key, t, v, adv_ts=i + 1)
            self.obs("home-b", key, t + 2, v - 2.5 + self.rnd.uniform(-1, 1), adv_ts=i + 1)
        # Heard by one home only: not matched.
        self.obs("home-a", "ff" * 32, self.T - 3600, 20, adv_ts=9999)
        p = self.model(homes=("home-a", "home-b"))["pairs"][0]
        self.assertEqual((p["a"], p["b"]), ("home-a", "home-b"))
        self.assertEqual(p["snr"]["all"]["n"], 300)
        self.assertAlmostEqual(p["snr"]["all"]["med"], 2.5, delta=0.3)
        self.assertLess(p["snr"]["all"]["lo"], p["snr"]["all"]["med"])
        self.assertLessEqual(p["snr"]["all"]["med"], p["snr"]["all"]["hi"])
        meds = [v for v in p["snr"]["med"] if v is not None]
        self.assertAlmostEqual(sum(meds) / len(meds), 2.5, delta=0.3)

    def test_band_narrows_with_more_nodes(self):
        widths = []
        for nodes in (4, 16):
            vals = [-3.0, -1.0, 1.0, 3.0] * (nodes // 4)    # same spread, more nodes
            lo, hi = homehub._boot_band("mean", vals, [1.0] * nodes)
            widths.append(hi - lo)
        self.assertLess(widths[1], widths[0] * 0.65)
        # Fewer than MODEL_MIN_NODES nodes: estimate without a band.
        self.steady(2, 10 * 24)
        m = self.model()["per_home"]["home-a"]["snr"]
        self.assertTrue(any(v is not None for v in m["est"]))
        self.assertTrue(all(v is None for v in m["lo"]))
        self.assertEqual(max(self.model()["per_home"]["home-a"]["nodes"]), 2)

    def test_sparse_buckets_are_smoothed(self):
        est = [0.0] * 20
        var = [0.1] * 20
        est[10], var[10] = 8.0, 16.0          # one sparse outlier
        sm = homehub.kalman_smooth(est, var, 0.25)
        self.assertLess(abs(sm[10]), 1.0)
        est[10], var[10] = 8.0, 0.05          # a dense one is believed
        self.assertGreater(homehub.kalman_smooth(est, var, 0.25)[10], 5.0)
        # Gaps are bridged, edges stay empty.
        sm = homehub.kalman_smooth([None, 1.0, None, None, 1.0, None], [0, 1, 0, 0, 1, 0], 0.25)
        self.assertEqual((sm[0], sm[5]), (None, None))
        self.assertAlmostEqual(sm[2], 1.0)


if __name__ == "__main__":
    unittest.main(verbosity=1)
