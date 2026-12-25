#!/usr/bin/env python3
"""Host tests for server/homehub/homehub.py: the /log receiver (auth,
dedupe across retries and nodes, malformed items), UI login + CSRF, the
message queries, relaying node send API errors, and heard-node tracking
(per-observer rows, seq gap detection and catch-up, snapshot merge, the
diff query, migrating a schema-1 database).

Run: python3 tools/tests/homehub_server.py
"""
import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.error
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
            f.write("[server]\nbind=127.0.0.1\nport=0\ndb=hub.db\nsecrets_dir=sec\n"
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

    def test_ui_auth(self):
        self.assertEqual(self.req("GET", "/api/channels")[0], 401)
        self.assertEqual(self.req("POST", "/login", {"password": "wrong"})[0], 401)
        code, b, _ = self.req("GET", "/")   # redirected to the login page
        self.assertIn(b"Log in", b)
        self.login()
        code, j = self.ui("POST", "/api/send", {"node": "home-a"}, csrf=False)
        self.assertEqual(code, 403)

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


if __name__ == "__main__":
    unittest.main(verbosity=1)
