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

t("prepare: hide unknown; thresholds hide links but keep each node's link towards a home", () => {
  let g = GL.prepare(D1, { hideUnknown: true });
  assert.ok(!g.nodes.some((x) => x.id === "?ee"));
  const name = (g, l) => g.nodes[l.a].id + "-" + g.nodes[l.b].id;
  // Everything is drawn without options.
  g = GL.prepare(D1, {});
  assert.strictEqual(g.shown.length, 9);
  // H - a - b - c - cl, b - ?ee (uncertain), a - d - e - H2, f - g apart.
  // Tree links: a-H, b-a, c-b, cl-c, ?ee-b, e-H2, d (2 hops either way).
  g = GL.prepare(D1, { minPackets: 2 });
  assert.strictEqual(g.nodes.length, 11, "no node is dropped");
  assert.strictEqual(g.links.length, 9, "hidden links stay in the graph");
  const hidden = g.links.filter((l) => !l.show).map((l) => name(g, l));
  assert.strictEqual(hidden.length, 1);
  assert.ok(hidden[0] === "a-d" || hidden[0] === "d-e", "one of d's two ways home is not needed");
  assert.ok(g.links.find((l) => name(g, l) === "f-g").show, "links that reach no home are drawn");
  assert.strictEqual(g.nodes.find((x) => x.id === "d").deg, 1, "deg counts drawn links");
  // top 1: the heaviest link (c - cl, 3 packets) plus the tree.
  g = GL.prepare(D1, { top: 1 });
  assert.ok(g.links.find((l) => name(g, l) === "c-cl").show);
  assert.strictEqual(g.shown.length, 8);
  // Uncertain links are hidden unless they are a node's only way home.
  g = GL.prepare(data(["H:home", "a", "b"], ["H-a", "H-b", "a-b:4:2"]), { hideUncertain: true });
  assert.deepStrictEqual(g.links.map((l) => l.show), [true, true, false]);
  g = GL.prepare(D1, { hideUncertain: true });
  assert.ok(g.links.find((l) => g.nodes[l.a].id === "?ee").show);
  // A certain link is preferred as the way home over a heavier uncertain one.
  g = GL.prepare(data(["H:home", "a", "b", "c"], ["H-a", "H-b", "a-c:2:2", "b-c:9:3"]), { hideUncertain: true });
  assert.deepStrictEqual(g.links.filter((l) => !l.show).map((l) => name(g, l)), ["b-c"]);
});

t("prepare folds chat nodes into a count on the node they were last heard through", () => {
  const d = data(["H:home", "r1", "r2", "c1:node:1", "c2:node:1", "c3:node:4", "c4:node:1"],
    ["H-r1", "r1-r2", "r1-c1", "r2-c1", "r2-c2", "H-c3", "r1-c4", "c4-c2"]);
  const last = { "r1-c1": 10, "r2-c1": 20, "r2-c2": 5, "H-c3": 7, "r1-c4": 3 };
  for (const l of d.links) l.last = last[d.nodes[l.a].id + "-" + d.nodes[l.b].id] || 0;
  const g = GL.prepare(d, { fold: true }), at = (id) => g.nodes.find((x) => x.id === id);
  assert.deepStrictEqual(g.nodes.map((x) => x.id), ["H", "r1", "r2"]);
  assert.strictEqual(g.links.length, 2);
  assert.strictEqual(g.folded, 4);
  assert.strictEqual(at("r2").folded, 2); assert.deepStrictEqual(at("r2").foldedNames, ["c1", "c2"], "most recent first");
  assert.strictEqual(at("r1").folded, 1); assert.strictEqual(at("H").folded, 1);
  // A repeater that only has chat nodes behind it stays.
  const g2 = GL.prepare(data(["H:home", "r", "c:node:1"], ["r-c"]), { fold: true });
  assert.deepStrictEqual(g2.nodes.map((x) => x.id), ["H", "r"]);
  assert.strictEqual(g2.nodes[1].folded, 1);
  // Not folding keeps them as nodes.
  assert.strictEqual(GL.prepare(d, {}).nodes.length, 7);
});

t("prepare leaves out weak nodes but keeps what the others need on their way home", () => {
  // H - a - b - c: only b - c is strong, a is needed to reach H; w is weak.
  const d = data(["H:home", "a", "b", "c", "w", "x:node:1"], ["H-a", "a-b", "b-c:3", "a-w", "w-x:5"]);
  let g = GL.prepare(d, { minNode: 2 });
  assert.deepStrictEqual(g.nodes.map((x) => x.id), ["H", "a", "b", "c", "w", "x"], "x - w is strong while x is a node");
  g = GL.prepare(d, { minNode: 2, fold: true });
  assert.deepStrictEqual(g.nodes.map((x) => x.id), ["H", "a", "b", "c"]);
  assert.strictEqual(g.hidden, 1); assert.strictEqual(g.minNode, 2); assert.strictEqual(g.folded, 0);
  assert.strictEqual(GL.prepare(d, { fold: true }).hidden, 0);
  // maxNodes picks the lowest threshold that fits, and none when everything fits.
  assert.strictEqual(GL.prepare(d, { maxNodes: 10 }).minNode, 1);
  const big = data(["H:home"].concat(Array.from({ length: 30 }, (_, i) => "n" + i)), Array.from({ length: 30 }, (_, i) => `H-n${i}:${i < 5 ? 4 : i < 12 ? 2 : 1}`));
  g = GL.prepare(big, { maxNodes: 20 });
  assert.strictEqual(g.minNode, 2); assert.strictEqual(g.nodes.length, 13); assert.strictEqual(g.hidden, 18);
  g = GL.prepare(big, { maxNodes: 8 });
  assert.strictEqual(g.minNode, 3); assert.strictEqual(g.nodes.length, 6);
});

t("focus set: neighbours over all links and a path to every home", () => {
  const g = GL.prepare(D1, { minPackets: 2 }), at = (id) => g.nodes.findIndex((x) => x.id === id);
  const dist = {};
  for (const h of g.homes) dist[h] = GL.hopsFrom(g, [h]);
  const f = GL.focusSet(g, at("b"), dist);
  assert.deepStrictEqual(ids(g, f.nodes), ["?ee", "H", "H2", "a", "b", "c", "d", "e"]);
  const name = (l) => g.nodes[l.a].id + "-" + g.nodes[l.b].id;
  assert.deepStrictEqual([...f.path].map(name).sort(), ["H-a", "H2-e", "a-b", "a-d", "d-e"]);
  assert.strictEqual(f.links.size, 7);
  const apart = GL.focusSet(g, at("f"), dist);
  assert.deepStrictEqual(ids(g, apart.nodes), ["f", "g"]); assert.strictEqual(apart.path.size, 0);
});

t("label set: homes, bridges and the busiest nodes", () => {
  const g = GL.prepare(D1, {}), at = (id) => g.nodes.findIndex((x) => x.id === id);
  GL.bridges(g);
  g.nodes[at("e")].act = 50; g.nodes[at("g")].act = 40; g.nodes[at("f")].act = 1;
  const m = GL.labelSet(g, 2);
  assert.deepStrictEqual(ids(g, m.keys()), ["H", "H2", "a", "b", "c", "e", "g"]);
  assert.ok(!m.has(at("?ee")), "unknown hops are never named");
  assert.ok(m.get(at("H")) > m.get(at("a")) && m.get(at("a")) > m.get(at("e")) && m.get(at("e")) > m.get(at("g")));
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

t("ring layout puts nodes on the ring of their hop count, branches together", () => {
  const g = GL.prepare(D1, {}), at = (id) => g.nodes.findIndex((x) => x.id === id);
  const r = GL.ringLayout(g, at("H"));
  const rad = (id) => Math.round(Math.hypot(r.x[at(id)], r.y[at(id)]));
  assert.strictEqual(rad("H"), 0);
  assert.deepStrictEqual(r.rings.map((x) => x.label), ["1 hop", "2 hops", "3 hops", "4 hops", "not connected"]);
  assert.deepStrictEqual(r.rings.map((x) => x.n), [1, 2, 3, 2, 2]);
  assert.strictEqual(rad("a"), r.rings[0].r);
  assert.strictEqual(rad("b"), r.rings[1].r); assert.strictEqual(rad("d"), r.rings[1].r);
  assert.strictEqual(rad("c"), r.rings[2].r);
  assert.strictEqual(rad("cl"), r.rings[3].r); assert.strictEqual(rad("H2"), r.rings[3].r);
  assert.strictEqual(rad("f"), r.rings[4].r);
  assert.ok(r.rings.every((x, i) => !i || x.r > r.rings[i - 1].r));
  assert.strictEqual(r.parent[at("c")], at("b")); assert.strictEqual(r.parent[at("H")], -1); assert.strictEqual(r.parent[at("f")], -1);
  // b's branch (c, ?ee, cl) and d's branch (e, H2) take separate sides.
  const ang = (id) => Math.atan2(r.y[at(id)], r.x[at(id)]);
  const side = (id) => Math.sign(ang(id) - (ang("b") + ang("d")) / 2);
  assert.ok(side("c") === side("b") && side("cl") === side("b") && side("?ee") === side("b"));
  assert.ok(side("e") === side("d") && side("H2") === side("d") && side("d") !== side("b"));
  // No two nodes on the same spot.
  for (let i = 0; i < g.nodes.length; i++) for (let j = i + 1; j < g.nodes.length; j++) assert.ok(Math.hypot(r.x[i] - r.x[j], r.y[i] - r.y[j]) > 10);
  const again = GL.ringLayout(GL.prepare(D1, {}), at("H"));
  assert.deepStrictEqual([...again.x], [...r.x]);
});

t("ring layout folds the leaves of a relay into one cluster until expanded", () => {
  // H - r, r has leaves l1..l4 (one also uncertainly linked to x), and x - y.
  const D = data(["H:home", "r", "l1", "l2", "l3", "l4", "x", "y"],
    ["H-r:9", "r-l1", "r-l2", "r-l3", "r-l4", "r-x", "x-y", "l4-x:4:2"]);
  const g = GL.prepare(D, { hideUncertain: true }), at = (id) => g.nodes.findIndex((n) => n.id === id);
  const r = GL.ringLayout(g, at("H"));
  assert.strictEqual(r.clusters.length, 1);
  assert.deepStrictEqual(r.clusters[0].members.map((i) => g.nodes[i].id), ["l1", "l2", "l3", "l4"]);
  assert.strictEqual(r.clusters[0].parent, at("r"));
  for (const id of ["l1", "l2", "l3", "l4"]) { assert.strictEqual(r.member[at(id)], 0); assert.strictEqual(r.x[at(id)], r.clusters[0].x); }
  assert.strictEqual(r.member[at("x")], -1);
  // The cluster counts as one node on its ring.
  assert.strictEqual(r.rings[1].n, 2);
  // A drawn certain link to another node keeps a leaf out of the cluster.
  const g2 = GL.prepare(data(["H:home", "r", "l1", "l2", "l3", "l4", "x"], ["H-r:9", "r-l1", "r-l2", "r-l3", "r-l4", "r-x", "l4-x"]), {});
  assert.deepStrictEqual(GL.ringLayout(g2, 0).clusters[0].members.map((i) => g2.nodes[i].id), ["l1", "l2", "l3"]);
  // Fewer than CLUSTER_MIN leaves: no cluster. Expanded: none either.
  assert.strictEqual(GL.ringLayout(GL.prepare(data(["H:home", "r", "l1", "l2"], ["H-r", "r-l1", "r-l2"]), {}), 0).clusters.length, 0);
  const e = GL.ringLayout(g, at("H"), new Set(["r"]));
  assert.strictEqual(e.clusters.length, 0);
  assert.ok(e.member.every((m) => m === -1));
});

t("ring gaps grow with the square root of the nodes on the ring", () => {
  // One node on ring 1, 36 on ring 2.
  const ns = ["H:home", "a"], ls = ["H-a"];
  for (let i = 0; i < 36; i++) { ns.push("b" + i); ls.push("a-b" + i); ls.push("b" + i + "-c" + i); ns.push("c" + i); }
  const g = GL.prepare(data(ns, ls), {}), r = GL.ringLayout(g, 0);
  const gap = r.rings.map((x, i) => x.r - (i ? r.rings[i - 1].r : 0));
  assert.deepStrictEqual(r.rings.map((x) => x.n), [1, 36, 36]);
  assert.ok(gap[1] > 1.8 * gap[0], `sparse ring 1 gap ${gap[0]} vs ring 2 gap ${gap[1]}`);
  assert.ok(r.rings[2].r * 2 * Math.PI >= 36 * 16);
});

t("signature follows nodes and links, not their numbers", () => {
  const a = GL.prepare(D1, {}), b = GL.prepare(D1, {});
  b.links[0].packets = 99;
  assert.strictEqual(GL.signature(a), GL.signature(b));
  assert.notStrictEqual(GL.signature(a), GL.signature(GL.prepare(D1, { hideUnknown: true })));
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

t("hashes: slot angles and positions", () => {
  const near = (a, b) => assert.ok(Math.abs(a - b) < 1e-9, `${a} != ${b}`);
  near(GL.hashAngle(0), -Math.PI / 2);          // 00 at the top
  near(GL.hashAngle(0x40), 0);                  // 40 at 3 o'clock
  near(GL.hashAngle(0x80), Math.PI / 2);        // 80 at the bottom
  near(GL.hashAngle(0xc0), Math.PI);
  const [x, y] = GL.hashSlotXY(2, 0x40, 50);
  near(x, 175); near(y, 0);
  near(GL.hashRadius(1, 10), 25);
});

t("hashes: paths merged, slots counted per ring", () => {
  const agg = GL.hashAggregate([{ h: "A", p: "c3b2a1", n: 2 }, { h: "B", p: "C3B2A1", n: 1 }, { h: "A", p: "c3", n: 5 },
    { h: "B", p: "10b2", n: 1 }, { h: "A", p: "abc", n: 9 }], null);
  assert.deepStrictEqual(agg.paths.map((p) => [p.b, p.n]), [[[0xc3], 5], [[0xc3, 0xb2, 0xa1], 3], [[0x10, 0xb2], 1]]);
  assert.strictEqual(agg.rings, 3);
  assert.strictEqual(agg.maxN, 5);
  assert.strictEqual(agg.slots.get("1:195").n, 8);
  assert.deepStrictEqual(agg.slots.get("1:195").paths, [0, 1]);
  assert.strictEqual(agg.slots.get("2:178").n, 4);   // b2 on ring 2, two paths
  assert.strictEqual(agg.slots.get("1:178"), undefined);
  assert.strictEqual(agg.maxSlot, 8);
  const onlyB = GL.hashAggregate([{ h: "A", p: "c3", n: 5 }, { h: "B", p: "10", n: 1 }], ["B"]);
  assert.deepStrictEqual(onlyB.paths.map((p) => p.b), [[0x10]]);
});

t("hashes: styles and slot hit test", () => {
  const top = GL.hashPathStyle(1, 1);
  assert.ok(top.width === 5 && Math.abs(top.alpha - 0.8) < 1e-9);
  const lo = GL.hashPathStyle(1, 100), mid = GL.hashPathStyle(10, 100), hi = GL.hashPathStyle(100, 100);
  assert.ok(lo.width < mid.width && mid.width < hi.width && Math.abs(mid.width - (0.6 + 2.2)) < 1e-9);
  const agg = GL.hashAggregate([{ h: "A", p: "4010", n: 1 }], null);
  assert.strictEqual(GL.hashSlotAt(agg, 125, 1, 50, 6).b, 0x40);
  assert.strictEqual(GL.hashSlotAt(agg, 0, -125, 50, 6), null);     // ring 1, slot 00 empty
  const [x, y] = GL.hashSlotXY(2, 0x10, 50);
  assert.strictEqual(GL.hashSlotAt(agg, x + 2, y, 50, 6).r, 2);
  assert.strictEqual(GL.hashSlotAt(agg, 0, 0, 50, 6), null);
});

console.log(`homehub_graph: ${n} tests passed`);
