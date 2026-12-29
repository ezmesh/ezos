// Host test for server/homehub/static/map_logic.js (Nodes > Map view):
// position validation, the outlier split, Mercator round trip, fitting,
// clustering and label decluttering.
// Run: node tools/tests/homehub_map.cjs
"use strict";
const assert = require("assert");
const path = require("path");
const ML = require(path.join(__dirname, "..", "..", "server", "homehub", "static", "map_logic.js"));

let n = 0;
function t(name, fn) { fn(); n++; }

t("validPos rejects 0,0 area, NaN and out of range", () => {
  assert.ok(ML.validPos(52.1, 5.1));
  assert.ok(!ML.validPos(0, 0));
  assert.ok(!ML.validPos(0.2, -0.3));
  assert.ok(ML.validPos(0.2, 30));
  assert.ok(!ML.validPos(NaN, 5));
  assert.ok(!ML.validPos(null, 5));
  assert.ok(!ML.validPos(91, 5));
  assert.ok(!ML.validPos(52, 181));
});

// The user's case: a Dutch cluster, four nodes at 0,0, one far away.
const nl = [];
for (let i = 0; i < 40; i++) nl.push({ name: "n" + i, lat: 52 + (i % 7) * 0.08, lon: 4.6 + (i % 9) * 0.1 });
const zeros = [0, 1, 2, 3].map((i) => ({ name: "z" + i, lat: 0, lon: 0 }));
const far = { name: "far", lat: 40.4, lon: -3.7 };

t("splitOutliers drops 0,0 and the far node, keeps the cluster", () => {
  const sp = ML.splitOutliers(nl.concat(zeros, [far]), []);
  assert.strictEqual(sp.invalid.length, 4);
  assert.deepStrictEqual(sp.outliers.map((x) => x.name), ["far"]);
  assert.strictEqual(sp.inView.length, 40);
  assert.ok(Math.abs(sp.center.lat - 52.2) < 0.3);
});

t("splitOutliers centres on home nodes when they have a position", () => {
  const home = { name: "Home-A", lat: 52.37, lon: 4.9 };
  const sp = ML.splitOutliers(nl.concat([home, far]), ["home-a"]);
  assert.strictEqual(sp.center.lat, 52.37);
  assert.ok(sp.outliers.includes(far) && sp.inView.includes(home));
});

t("splitOutliers keeps a tight cluster whole (minKm floor)", () => {
  const tight = [0, 1, 2, 3, 4].map((i) => ({ lat: 52 + i * 0.001, lon: 5 }));
  tight.push({ lat: 52.08, lon: 5.05 }); // ~9 km out: inside the 25 km floor
  const sp = ML.splitOutliers(tight, []);
  assert.strictEqual(sp.outliers.length, 0);
});

t("splitOutliers with nothing valid", () => {
  const sp = ML.splitOutliers(zeros, []);
  assert.strictEqual(sp.center, null);
  assert.strictEqual(sp.inView.length, 0);
});

t("project / unproject round trip", () => {
  const p = ML.project(52.37, 4.9, 10), q = ML.unproject(p.x, p.y, 10);
  assert.ok(Math.abs(q.lat - 52.37) < 1e-9 && Math.abs(q.lon - 4.9) < 1e-9);
  assert.deepStrictEqual(ML.project(0, 0, 0), { x: 128, y: 128 });
});

t("fitView fits the cluster in the viewport", () => {
  const v = ML.fitView(nl, 640, 420, 32, 2, 15);
  const o = ML.project(v.lat, v.lon, v.z);
  for (const p of nl) {
    const s = ML.project(p.lat, p.lon, v.z);
    assert.ok(Math.abs(s.x - o.x) <= 320 - 31 && Math.abs(s.y - o.y) <= 210 - 31, p.name);
  }
  assert.ok(v.z >= 8 && v.z <= 11, "zoom " + v.z);
  assert.strictEqual(ML.fitView([{ lat: 52, lon: 5 }], 640, 420, 32, 2, 15).z, 15);
});

t("cluster merges close markers, keeps the highest priority as anchor", () => {
  const items = [{ x: 0, y: 0, prio: 1 }, { x: 5, y: 3, prio: 3 }, { x: 100, y: 100, prio: 1 }];
  const c = ML.cluster(items, 10);
  assert.strictEqual(c.length, 2);
  const big = c.find((g) => g.members.length === 2);
  assert.deepStrictEqual([big.x, big.y], [5, 3]);
});

t("declutter keeps higher priority labels and avoids other markers", () => {
  const a = { x: 0, y: 0, w: 50, h: 14, prio: 1, owner: "a" };
  const b = { x: 20, y: 5, w: 50, h: 14, prio: 3, owner: "b" };
  const c = { x: 200, y: 0, w: 50, h: 14, prio: 1, owner: "c" };
  const kept = ML.declutter([a, b, c], [{ x: 210, y: 5, w: 6, h: 6, owner: "d" }, { x: 10, y: 5, w: 6, h: 6, owner: "b" }]);
  assert.deepStrictEqual(kept.map((l) => l.owner), ["b"]);
});

t("tileUrl fills the template", () => {
  assert.strictEqual(ML.tileUrl("https://tile.openstreetmap.org/{z}/{x}/{y}.png", 7, 65, 42),
    "https://tile.openstreetmap.org/7/65/42.png");
});

console.log(`homehub_map: ${n} tests passed`);
