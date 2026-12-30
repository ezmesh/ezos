// Host test for server/homehub/static/graph_logic.js (Nodes > Graph):
// filtering, bridges, hop distances, the deterministic force layout,
// stored positions, the ring layout and link styling.
// Run: node tools/tests/homehub_graph.cjs
"use strict";
const assert = require("assert");
const path = require("path");
const GL = require(path.join(__dirname, "..", "..", "server", "homehub", "static", "graph_logic.js"));

let n = 0;
function t(name, fn) { fn(); n++; }

// The /api/graph shape from short descriptions: nodes "id:kind:role",
// links "a-b" or "a-b:packets:weight".
function data(nodes, links) {
  const ns = nodes.map((s) => { const [id, kind, role] = s.split(":"); return { id, kind: kind || "node", role: role ? +role : 2, name: id, adverts: 1, relayed: 0, heard: 0 }; });
  const at = new Map(ns.map((x, i) => [x.id, i]));
  return { nodes: ns, links: links.map((s) => {
    const [ab, p, w] = s.split(":"), [a, b] = ab.split("-");
    return { a: at.get(a), b: at.get(b), packets: p ? +p : 1, weight: w ? +w : p ? +p : 1, snr: null, last: 0 };
  }) };
}
const ids = (g, idx) => [...idx].map((i) => g.nodes[i].id).sort();

// H - a - b - c, a - d, d - e, e - H2 (second home), f - g apart.
const D1 = data(["H:home", "H2:home", "a", "b", "c", "d", "e", "f", "g", "cl:node:1", "?ee:unknown"],
  ["H-a", "a-b", "b-c", "a-d", "d-e", "e-H2", "f-g", "c-cl:3:3", "b-?ee:2:1"]);

t("prepare sorts by id, drops unlinked nodes, keeps homes", () => {
  const g = GL.prepare(D1, {});
  assert.deepStrictEqual(g.nodes.map((x) => x.id), ["?ee", "H", "H2", "a", "b", "c", "cl", "d", "e", "f", "g"]);
  assert.strictEqual(g.links.length, 9);
  assert.strictEqual(g.homes.length, 2);
  const amb = g.links.find((l) => g.nodes[l.a].id === "?ee");
  assert.strictEqual(amb.cert, 0.5);
  assert.strictEqual(g.maxWeight, 3);
  const lone = GL.prepare(data(["H:home", "x"], []), {});
  assert.deepStrictEqual(lone.nodes.map((x) => x.id), ["H"]);
});

t("prepare filters: only repeaters, hide unknown, min packets", () => {
  let g = GL.prepare(D1, { relaysOnly: true });
  assert.ok(!g.nodes.some((x) => x.id === "cl"));
  assert.ok(g.nodes.some((x) => x.id === "?ee"));
  g = GL.prepare(D1, { hideUnknown: true });
  assert.ok(!g.nodes.some((x) => x.id === "?ee"));
  g = GL.prepare(D1, { minPackets: 2 });
  assert.deepStrictEqual(g.nodes.map((x) => x.id), ["?ee", "H", "H2", "b", "c", "cl"]);
  assert.strictEqual(g.links.length, 2);
});

t("bridges: nodes whose removal cuts others off from every home", () => {
  const g = GL.prepare(D1, {});
  const b = GL.bridges(g);
  // d and e sit between the two homes, so losing one cuts nothing
  // off; a, b and c carry what hangs off them.
  assert.deepStrictEqual(ids(g, b), ["a", "b", "c"]);
  const by = Object.fromEntries(g.nodes.map((x) => [x.id, x.bridge]));
  assert.strictEqual(by.a, 4);    // b, c, cl, ?ee
  assert.strictEqual(by.b, 3);    // c, cl, ?ee
  assert.strictEqual(by.c, 1);    // cl
  assert.strictEqual(by.f, 0);    // reaches no home anyway
  assert.strictEqual(by.H, 0);
});

t("bridges: one home, a chain and a cycle", () => {
  // H - a - b - c - a (cycle a b c), c - d.
  const g = GL.prepare(data(["H:home", "a", "b", "c", "d"], ["H-a", "a-b", "b-c", "c-a", "c-d"]), {});
  assert.deepStrictEqual(ids(g, GL.bridges(g)), ["a", "c"]);
  assert.strictEqual(g.nodes.find((x) => x.id === "a").bridge, 3);
  // Two homes at both ends of a chain: nothing is cut off by one loss.
  const g2 = GL.prepare(data(["H:home", "H2:home", "a", "b"], ["H-a", "a-b", "b-H2"]), {});
  assert.deepStrictEqual(GL.bridges(g2), []);
  // A home in the middle of the tree keeps what hangs off it connected.
  const g3 = GL.prepare(data(["H:home", "H2:home", "a", "b"], ["H-a", "a-H2", "H2-b"]), {});
  assert.deepStrictEqual(GL.bridges(g3), []);
});

t("bridges agree with removing each node and searching", () => {
  const r = GL.rng(7), names = ["H:home", "H2:home"], links = new Set();
  for (let i = 0; i < 60; i++) names.push("n" + i);
  for (let i = 0; i < 75; i++) {
    const a = names[Math.floor(r() * names.length)].split(":")[0], b = names[Math.floor(r() * names.length)].split(":")[0];
    if (a !== b && !links.has(b + "-" + a)) links.add(a + "-" + b);
  }
  const g = GL.prepare(data(names, [...links]), {});
  GL.bridges(g);
  const reach = (skip) => { const d = GL.hopsFrom({ nodes: g.nodes, adj: g.adj.map((a, i) => (i === skip ? [] : a.filter(([w]) => w !== skip))) }, g.homes); return d; };
  const base = reach(-1);
  g.nodes.forEach((nd, i) => {
    if (nd.kind === "home") return assert.strictEqual(nd.bridge, 0);
    const d = reach(i);
    let cut = 0;
    for (let j = 0; j < g.nodes.length; j++) if (j !== i && base[j] >= 0 && d[j] < 0) cut++;
    assert.strictEqual(nd.bridge, cut, nd.id);
  });
});

t("hopsFrom counts links from the nearest start", () => {
  const g = GL.prepare(D1, {});
  const at = (id) => g.nodes.findIndex((x) => x.id === id);
  const d = GL.hopsFrom(g, [at("H")]);
  assert.strictEqual(d[at("a")], 1); assert.strictEqual(d[at("c")], 3); assert.strictEqual(d[at("H2")], 4); assert.strictEqual(d[at("f")], -1);
  assert.strictEqual(GL.hopsFrom(g, g.homes)[at("e")], 1);
});

// A larger random graph for the layout.
function randomData(seed, count) {
  const r = GL.rng(seed), names = ["H:home", "H2:home"], links = new Set();
  for (let i = 0; i < count; i++) names.push("k" + GL.hashStr("n" + i).toString(16));
  const id = (i) => names[i].split(":")[0];
  for (let i = 2; i < names.length; i++) links.add(id(i) + "-" + id(Math.floor(r() * i)));
  for (let i = 0; i < count / 3; i++) { const a = Math.floor(r() * names.length), b = Math.floor(r() * names.length); if (a !== b) links.add(id(Math.max(a, b)) + "-" + id(Math.min(a, b))); }
  return data(names, [...links]);
}
function run(d, stored) {
  const g = GL.prepare(d, {}), s = GL.layoutInit(g, stored);
  let guard = 0;
  while (!GL.layoutStep(s, 10)) assert.ok(++guard < 100, "layout does not settle");
  return { g, s, pos: Object.fromEntries(g.nodes.map((x, i) => [x.id, [s.x[i], s.y[i]]])) };
}

t("force layout is deterministic, also for another input order", () => {
  const d = randomData(3, 120);
  const a = run(d), b = run(d);
  assert.deepStrictEqual(a.pos, b.pos);
  assert.strictEqual(a.s.ticks, GL.TICKS);
  // The same graph as the server might send it another time.
  const map = d.nodes.map((x, i) => i).reverse();
  const shuffled = { nodes: map.map((i) => d.nodes[i]), links: d.links.slice().reverse().map((l) => Object.assign({}, l, { a: map.indexOf(l.b), b: map.indexOf(l.a) })) };
  assert.deepStrictEqual(run(shuffled).pos, a.pos);
  for (const p of Object.values(a.pos)) assert.ok(isFinite(p[0]) && isFinite(p[1]) && Math.abs(p[0]) < 5000 && Math.abs(p[1]) < 5000);
});

t("home nodes are anchors and linked nodes end up near each other", () => {
  const { g, s } = run(randomData(5, 80));
  g.homes.forEach((h, k) => assert.deepStrictEqual([s.x[h], s.y[h]], GL.homeAnchor(k, g.homes.length)));
  const len = (l) => Math.hypot(s.x[l.a] - s.x[l.b], s.y[l.a] - s.y[l.b]);
  const linked = g.links.map(len).reduce((p, q) => p + q, 0) / g.links.length;
  let all = 0, c = 0;
  for (let i = 0; i < g.nodes.length; i++) for (let j = i + 1; j < g.nodes.length; j++) { all += Math.hypot(s.x[i] - s.x[j], s.y[i] - s.y[j]); c++; }
  assert.ok(linked < 0.6 * all / c, `links ${linked} vs any pair ${all / c}`);
  // No two nodes on top of each other.
  for (let i = 0; i < g.nodes.length; i++) for (let j = i + 1; j < g.nodes.length; j++) assert.ok(Math.hypot(s.x[i] - s.x[j], s.y[i] - s.y[j]) > 4);
});

t("stored positions are kept; only new nodes move; pins survive", () => {
  const d = randomData(9, 60);
  const first = run(d);
  const st = GL.layoutStore(first.s, {});
  // Same graph again: nothing to do.
  const again = GL.layoutInit(GL.prepare(d, {}), st);
  assert.ok(again.done);
  assert.strictEqual(again.ticks, 0);
  // Three more nodes: the old ones stay within the rounding of the store.
  const more = data(d.nodes.map((x) => x.id + ":" + x.kind).concat(["new1", "new2", "new3"]),
    d.links.map((l) => d.nodes[l.a].id + "-" + d.nodes[l.b].id).concat(["new1-" + d.nodes[5].id, "new2-new1", "new3-" + d.nodes[9].id]));
  const next = run(more, st);
  for (const [id, p] of Object.entries(first.pos)) assert.ok(Math.abs(next.pos[id][0] - p[0]) <= 0.05 && Math.abs(next.pos[id][1] - p[1]) <= 0.05, id);
  const near = Math.hypot(next.pos.new1[0] - first.pos[d.nodes[5].id][0], next.pos.new1[1] - first.pos[d.nodes[5].id][1]);
  assert.ok(near < 200, "a new node is placed next to its neighbour: " + near);
  // A pinned node keeps its place in a full layout.
  const pinId = d.nodes[7].id, pins = { [GL.posKey(pinId)]: [333, -222, 1] };
  const pinned = run(d, pins);
  assert.deepStrictEqual(pinned.pos[pinId], [333, -222]);
  assert.strictEqual(GL.layoutStore(pinned.s, {})[GL.posKey(pinId)][2], 1);
  assert.strictEqual(GL.posKey("ab".repeat(32)).length, 16);
});

t("a running layout goes on from where it was", () => {
  const g = GL.prepare(randomData(11, 40), {}), s = GL.layoutInit(g, {});
  GL.layoutStep(s, 50);
  const s2 = GL.layoutInit(g, GL.layoutStore(s, {}), { alpha: s.alpha });
  assert.ok(!s2.done && !s2.partial);
  assert.strictEqual(s2.alpha, s.alpha);
  assert.ok(s2.fixed.every((f, i) => (g.nodes[i].kind === "home" ? f === 1 : f === 0)));
});

t("ring layout puts nodes on the ring of their hop count", () => {
  const g = GL.prepare(D1, {}), at = (id) => g.nodes.findIndex((x) => x.id === id);
  const r = GL.ringLayout(g, at("H"), 3);
  const rad = (id) => Math.round(Math.hypot(r.x[at(id)], r.y[at(id)]));
  assert.strictEqual(rad("H"), 0);
  assert.deepStrictEqual(r.rings.map((x) => x.label), ["1 hop", "2 hops", "3 hops", "4+ hops", "not connected"]);
  assert.strictEqual(rad("a"), r.rings[0].r);
  assert.strictEqual(rad("b"), r.rings[1].r); assert.strictEqual(rad("d"), r.rings[1].r);
  assert.strictEqual(rad("c"), r.rings[2].r);
  assert.strictEqual(rad("cl"), r.rings[3].r); assert.strictEqual(rad("H2"), r.rings[3].r);
  assert.strictEqual(rad("f"), r.rings[4].r);
  assert.ok(r.rings.every((x, i) => !i || x.r > r.rings[i - 1].r));
  const again = GL.ringLayout(GL.prepare(D1, {}), at("H"), 3);
  assert.deepStrictEqual([...again.x], [...r.x]);
});

t("link style: opacity or thickness carries the 1/n share", () => {
  const sure = { weight: 8, cert: 1 }, half = { weight: 4, cert: 0.5 }, tenth = { weight: 0.02, cert: 0.02 };
  let s = GL.linkStyle(sure, 8, "opacity");
  assert.deepStrictEqual(s, { width: 5.5, alpha: 1, dash: false });
  s = GL.linkStyle(half, 8, "opacity");
  assert.strictEqual(s.alpha, 0.5); assert.ok(s.dash); assert.ok(s.width < 5.5 && s.width > 3);
  const th = GL.linkStyle(half, 8, "thickness");
  assert.strictEqual(th.alpha, 1); assert.ok(th.dash); assert.strictEqual(th.width, s.width);
  assert.strictEqual(GL.linkStyle(tenth, 8, "opacity").alpha, 0.1);   // never invisible
  assert.ok(GL.linkStyle(tenth, 8, "thickness").width >= 0.5);
});

t("snr steps and node sizes", () => {
  assert.strictEqual(GL.snrStep(null), -1);
  assert.strictEqual(GL.snrStep(-20), 0); assert.strictEqual(GL.snrStep(0), 4); assert.strictEqual(GL.snrStep(12), 8);
  assert.strictEqual(GL.nodeRadius({ kind: "home" }, 10), 7);
  assert.ok(GL.nodeRadius({ kind: "node", act: 10 }, 10) > GL.nodeRadius({ kind: "node", act: 1 }, 10));
});

console.log(`homehub_graph: ${n} tests passed`);
