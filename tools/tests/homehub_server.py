#!/usr/bin/env python3
"""Host tests for server/homehub/homehub.py: the /log receiver (auth,
dedupe across retries and nodes, malformed items), UI login + CSRF, the
message queries, and relaying node send API errors.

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


class FakeNode(BaseHTTPRequestHandler):
    """Stands in for a home node's send API (src/home/lan_api.cpp)."""
    reply = (200, {"id": "0badf00d", "queued": True})
    last = None

    def log_message(self, *a):
        pass

    def _send(self, code, j):
        b = json.dumps(j).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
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

    def test_retention(self):
        self.store.q("INSERT INTO events (eid,type,text,received) VALUES ('deadbeef','chan','old',1)")
        self.store.prune(30)
        self.assertEqual(self.store.q("SELECT * FROM events WHERE eid='deadbeef'"), [])


if __name__ == "__main__":
    unittest.main(verbosity=1)
