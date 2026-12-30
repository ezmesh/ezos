// Pure helpers for the Nodes > Graph view: filtering the server's graph,
// bridges (articulation points), hop distances, the force-directed and
// ring layouts and link styling. No DOM access, so the host test
// (tools/tests/homehub_graph.cjs) can run it under node.
"use strict";
(function (root) {
  // Deterministic PRNG (mulberry32) and string hash (FNV-1a): a node's
  // starting position depends on its id only, so the same graph always
  // settles into the same picture.
  function rng(seed) {
    let a = seed >>> 0;
    return () => {
      a = (a + 0x6D2B79F5) >>> 0;
      let t = a;
      t = Math.imul(t ^ (t >>> 15), t | 1);
      t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }
  function hashStr(s) {
    let h = 0x811C9DC5;
    for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 0x01000193); }
    return h >>> 0;
  }

  const RELAY_ROLES = [2, 3];

  // The graph to draw from the /api/graph answer.
  //   opts.relaysOnly   keep home nodes, repeaters, room servers and
  //                     unknown hops; drop the other nodes
  //   opts.hideUnknown  drop the "unknown <hash>" placeholders
  //   opts.minPackets   drop links seen in fewer packets
  // A node left without a link is dropped, home nodes excepted. Nodes
  // are sorted by id, so everything computed from the result does not
  // depend on the order the server sent. Returns { nodes, links, adj,
  // homes, maxWeight, maxAct }: links have node indexes a / b, cert
  // (weight / packets: 1 when every packet named both ends for
  // certain, 1/n for a hop with n candidates); adj[i] lists [j, link].
  function prepare(data, opts) {
    const o = opts || {}, min = o.minPackets || 1;
    const keep = data.nodes.map((n) => n.kind === "home"
      || (n.kind === "unknown" ? !o.hideUnknown : !o.relaysOnly || RELAY_ROLES.includes(n.role)));
    const used = new Set();
    const ls = data.links.filter((l) => keep[l.a] && keep[l.b] && l.packets >= min);
    for (const l of ls) { used.add(l.a); used.add(l.b); }
    const order = data.nodes.map((n, i) => i).filter((i) => data.nodes[i].kind === "home" || used.has(i))
      .sort((p, q) => (data.nodes[p].id < data.nodes[q].id ? -1 : data.nodes[p].id > data.nodes[q].id ? 1 : 0));
    const at = new Map(order.map((i, j) => [i, j]));
    const nodes = order.map((i) => Object.assign({}, data.nodes[i], { act: 0, deg: 0, bridge: 0 }));
    const adj = nodes.map(() => []);
    const links = ls.map((l) => {
      const p = at.get(l.a), q = at.get(l.b), a = Math.min(p, q), b = Math.max(p, q);
      return { a, b, packets: l.packets, weight: l.weight, cert: Math.min(1, l.weight / l.packets), snr: l.snr, last: l.last };
    }).sort((p, q) => p.a - q.a || p.b - q.b);
    for (const k of links) { adj[k.a].push([k.b, k]); adj[k.b].push([k.a, k]); nodes[k.a].deg++; nodes[k.b].deg++; }
    let maxWeight = 0, maxAct = 0;
    for (const l of links) maxWeight = Math.max(maxWeight, l.weight);
    for (const n of nodes) { n.act = (n.adverts || 0) + (n.relayed || 0) + (n.heard || 0); maxAct = Math.max(maxAct, n.act); }
    const homes = nodes.map((n, i) => (n.kind === "home" ? i : -1)).filter((i) => i >= 0);
    return { nodes, links, adj, homes, maxWeight, maxAct };
  }

  // Bridges: nodes whose removal cuts other nodes off from every home
  // node. Sets node.bridge to the number of nodes that would be cut off
  // (0 for the rest) and returns the indexes of the bridges. Home nodes
  // are the roots and never bridges themselves; nodes that reach no
  // home at all are left alone. Tarjan's articulation points on a tree
  // rooted at a virtual node joined to every home, without recursion.
  function bridges(g) {
    const n = g.nodes.length, disc = new Int32Array(n).fill(-1), low = new Int32Array(n), size = new Int32Array(n);
    const parent = new Int32Array(n).fill(-1), it = new Int32Array(n), cut = new Int32Array(n);
    let t = 0;
    for (const h of g.homes) {
      if (disc[h] >= 0) continue;
      // The virtual root has time -1, below every node, so a second
      // home reached through the graph is just one more way round.
      const stack = [h];
      disc[h] = low[h] = t++; size[h] = 1;
      while (stack.length) {
        const v = stack[stack.length - 1], a = g.adj[v];
        if (it[v] < a.length) {
          const w = a[it[v]++][0];
          if (disc[w] < 0) { parent[w] = v; disc[w] = low[w] = t++; size[w] = 1; stack.push(w); }
          else if (w !== parent[v]) low[v] = Math.min(low[v], disc[w]);
        } else {
          stack.pop();
          const p = parent[v];
          if (g.nodes[v].kind === "home") low[v] = -1;
          if (p >= 0) {
            size[p] += size[v];
            low[p] = Math.min(low[p], low[v]);
            if (low[v] >= disc[p] && g.nodes[p].kind !== "home") cut[p] += size[v];
          }
        }
      }
    }
    const out = [];
    for (let i = 0; i < n; i++) { g.nodes[i].bridge = cut[i]; if (cut[i]) out.push(i); }
    return out;
  }

  // Hop distance of every node from the nearest of `from` (indexes)
  // along the links; -1 for a node that is not connected.
  function hopsFrom(g, from) {
    const d = new Int32Array(g.nodes.length).fill(-1), q = [];
    for (const s of from) if (d[s] < 0) { d[s] = 0; q.push(s); }
    for (let i = 0; i < q.length; i++) for (const [w] of g.adj[q[i]]) if (d[w] < 0) { d[w] = d[q[i]] + 1; q.push(w); }
    return d;
  }

  // ---- force-directed layout

  const LINK_LEN = 60, REPEL = 3600, REPEL_R = 240, GRAVITY = 0.005, TICKS = 300, ALPHA_MIN = 0.005;
  // Grid key offsets of the cells to the east, south-west, south and south-east.
  const NEIGHBOUR = [0, 8192, -8192 + 1, 1, 8192 + 1];
  const ALPHA_DECAY = 1 - Math.pow(ALPHA_MIN, 1 / TICKS);
  const posKey = (id) => (id.length > 24 ? id.slice(0, 16) : id);

  // Fixed places of the home nodes: one in the middle, more on a circle.
  function homeAnchor(i, n) {
    if (n < 2) return [0, 0];
    const a = Math.PI + 2 * Math.PI * i / n, r = 110 + 30 * n;
    return [Math.round(r * Math.cos(a)), Math.round(r * Math.sin(a))];
  }

  // Starts a simulation for g. stored: { posKey(id): [x, y, pinned] }
  // from an earlier run. Home nodes and pinned nodes never move. When
  // most nodes have a stored position the others are placed next to
  // their neighbours and only they move, so a refresh with a few new
  // nodes leaves the picture as it was; otherwise every node moves.
  // opts.alpha, opts.ticks: go on with a layout that was still running
  // (every node keeps moving, from that temperature and tick count).
  // Returns the simulation: x / y (Float64Array), fixed, alpha, done.
  function layoutInit(g, stored, opts) {
    const n = g.nodes.length, st = stored || {}, go = opts && opts.alpha;
    const x = new Float64Array(n), y = new Float64Array(n), fixed = new Uint8Array(n), has = new Uint8Array(n);
    let known = 0, free = 0;
    g.homes.forEach((h, k) => {
      const s = st[posKey(g.nodes[h].id)], p = s && s[2] ? s : homeAnchor(k, g.homes.length);
      x[h] = p[0]; y[h] = p[1]; fixed[h] = 1; has[h] = 1;
    });
    for (let i = 0; i < n; i++) {
      if (has[i]) continue;
      free++;
      const s = st[posKey(g.nodes[i].id)];
      if (s && isFinite(s[0]) && isFinite(s[1])) { x[i] = s[0]; y[i] = s[1]; has[i] = 1; known++; if (s[2]) fixed[i] = 2; }
    }
    const partial = !go && free > 0 && known >= free * 0.6;
    const spread = 60 * Math.sqrt(n + 1);
    for (let i = 0; i < n; i++) {
      if (has[i]) { if (partial && !fixed[i]) fixed[i] = 3; continue; }
      const r = rng(hashStr(g.nodes[i].id));
      let sx = 0, sy = 0, k = 0;
      for (const [w] of g.adj[i]) if (has[w] === 1) { sx += x[w]; sy += y[w]; k++; }
      if (k) { x[i] = sx / k + (r() - 0.5) * 60; y[i] = sy / k + (r() - 0.5) * 60; }
      else { const a = r() * 2 * Math.PI, d = Math.sqrt(r()) * spread; x[i] = d * Math.cos(a); y[i] = d * Math.sin(a); }
      has[i] = 2;
    }
    const moving = fixed.some((f) => !f);
    return { g, x, y, vx: new Float64Array(n), vy: new Float64Array(n), fixed, alpha: moving ? go || (partial ? 0.4 : 1) : 0,
      done: !moving, ticks: (go && opts.ticks) || 0, partial };
  }

  // Runs up to `count` ticks; returns true once the layout has settled.
  // Springs along the links (weaker for uncertain ones, so a guess does
  // not pull as hard as a fact), repulsion between nodes closer than
  // REPEL_R, and a weak pull to the middle.
  function layoutStep(s, count) {
    const { g, x, y, vx, vy, fixed } = s, n = g.nodes.length;
    for (let c = 0; c < count && !s.done; c++) {
      const al = s.alpha;
      for (const l of g.links) {
        const a = l.a, b = l.b;
        let dx = x[b] - x[a], dy = y[b] - y[a];
        const d = Math.sqrt(dx * dx + dy * dy) || 1e-6;
        const str = al * (0.25 + 0.75 * l.cert) / Math.min(g.nodes[a].deg, g.nodes[b].deg);
        const f = (d - LINK_LEN) / d * str;
        dx *= f; dy *= f;
        const ka = g.nodes[a].deg / (g.nodes[a].deg + g.nodes[b].deg);
        vx[b] -= dx * ka; vy[b] -= dy * ka; vx[a] += dx * (1 - ka); vy[a] += dy * (1 - ka);
      }
      // Repulsion. Nodes are sorted into square cells of REPEL_R; each
      // pair in the same or in neighbouring cells is visited once
      // (a cell looks at itself and at four of its eight neighbours;
      // the other four look at it).
      const grid = new Map();
      for (let i = 0; i < n; i++) {
        const k = (Math.floor(x[i] / REPEL_R) + 4096) * 8192 + Math.floor(y[i] / REPEL_R) + 4096;
        const cell = grid.get(k);
        if (cell) cell.push(i); else grid.set(k, [i]);
      }
      for (const [k, cell] of grid) {
        for (let nb = 0; nb < 5; nb++) {
          const other = nb ? grid.get(k + NEIGHBOUR[nb]) : cell;
          if (!other) continue;
          for (let p = 0; p < cell.length; p++) {
            const i = cell[p];
            for (let q = nb ? 0 : p + 1; q < other.length; q++) {
              const j = other[q];
              let dx = x[i] - x[j], dy = y[i] - y[j], d2 = dx * dx + dy * dy;
              if (d2 > REPEL_R * REPEL_R) continue;
              // Two nodes on the same spot are pushed apart along a
              // direction fixed by their indexes.
              if (d2 < 1) { const lo = Math.min(i, j), hi = Math.max(i, j), sg = i < j ? 1 : -1; dx = sg * (((lo * 7 + hi * 13) % 11) - 5 || 1); dy = sg * (((lo * 3 + hi * 5) % 7) - 3); d2 = dx * dx + dy * dy; }
              const d = Math.sqrt(d2), f = REPEL * al / d2 * (1 - d / REPEL_R) / d;
              vx[i] += dx * f; vy[i] += dy * f; vx[j] -= dx * f; vy[j] -= dy * f;
            }
          }
        }
      }
      for (let i = 0; i < n; i++) { vx[i] -= x[i] * GRAVITY * al; vy[i] -= y[i] * GRAVITY * al; }
      for (let i = 0; i < n; i++) {
        if (fixed[i]) { vx[i] = vy[i] = 0; continue; }
        vx[i] *= 0.6; vy[i] *= 0.6;
        x[i] += vx[i]; y[i] += vy[i];
      }
      s.alpha -= s.alpha * ALPHA_DECAY; s.ticks++;
      if (s.alpha < ALPHA_MIN) s.done = true;
    }
    return s.done;
  }

  // Positions to remember: { posKey(id): [x, y] or [x, y, 1] (pinned) }.
  function layoutStore(s, into) {
    const out = into || {};
    s.g.nodes.forEach((nd, i) => {
      const p = [Math.round(s.x[i] * 10) / 10, Math.round(s.y[i] * 10) / 10];
      if (s.fixed[i] === 2 || (s.fixed[i] === 1 && out[posKey(nd.id)] && out[posKey(nd.id)][2])) p.push(1);
      out[posKey(nd.id)] = p;
    });
    return out;
  }

  // Ring layout: `home` (node index) in the middle, nodes n hops away
  // on ring n. Around a ring nodes follow the angle of their parents on
  // the ring inside, so links mostly run outwards instead of across.
  // Nodes further than maxRing share the last ring but one; nodes that
  // do not reach the home sit on the outermost. Returns { x, y, hops,
  // rings: [{ r, label }] }.
  function ringLayout(g, home, maxRing) {
    const n = g.nodes.length, max = maxRing || 3, STEP = 120;
    const hops = hopsFrom(g, [home]), x = new Float64Array(n), y = new Float64Array(n), ang = new Float64Array(n);
    const ringOf = (i) => (hops[i] < 0 ? max + 2 : Math.min(hops[i], max + 1));
    const by = [];
    for (let i = 0; i < n; i++) (by[ringOf(i)] = by[ringOf(i)] || []).push(i);
    const rings = [];
    for (let k = 1; k <= max + 2; k++) {
      const m = by[k];
      if (!m || !m.length) continue;
      const want = m.map((i) => {
        let sx = 0, sy = 0, c = 0;
        for (const [w] of g.adj[i]) if (hops[w] >= 0 && hops[w] === hops[i] - 1 && w !== home) { sx += Math.cos(ang[w]); sy += Math.sin(ang[w]); c++; }
        return c ? Math.atan2(sy, sx) : (hashStr(g.nodes[i].id) / 4294967296) * 2 * Math.PI - Math.PI;
      });
      const ord = m.map((i, j) => j).sort((p, q) => want[p] - want[q] || (g.nodes[m[p]].id < g.nodes[m[q]].id ? -1 : 1));
      // A ring is as wide as its nodes need: 22 px of arc each.
      const prev = rings.length ? rings[rings.length - 1].r : 0;
      const r = Math.max(prev + STEP, m.length * 22 / (2 * Math.PI));
      ord.forEach((j, pos) => {
        const i = m[j], a = -Math.PI + 2 * Math.PI * (pos + 0.5) / m.length;
        ang[i] = a; x[i] = r * Math.cos(a); y[i] = r * Math.sin(a);
      });
      rings.push({ r, n: m.length, label: k <= max ? `${k} hop${k > 1 ? "s" : ""}` : k === max + 1 ? `${max + 1}+ hops` : "not connected" });
    }
    return { x, y, hops, rings };
  }

  // How a link is drawn. Width follows its share of packets (count / n,
  // square-root scale up to maxWeight). An uncertain link (cert < 1) is
  // dashed; mode "opacity" also fades it to its certainty, mode
  // "thickness" keeps it opaque so the width alone carries the share.
  function linkStyle(l, maxWeight, mode) {
    const width = Math.round((0.6 + 4.9 * Math.sqrt(l.weight / (maxWeight || 1))) * 2) / 2;
    const unsure = l.cert < 0.999;
    const alpha = unsure && mode !== "thickness" ? Math.max(0.1, Math.round(l.cert * 10) / 10) : 1;
    return { width: Math.max(0.5, width), alpha, dash: unsure };
  }

  // SNR colour step 0 (-10 dB and below) .. 8 (+10 dB and above), -1 unknown.
  function snrStep(snr) {
    if (snr === null || snr === undefined) return -1;
    return Math.max(0, Math.min(8, Math.round((snr + 10) / 2.5)));
  }

  // Node marker half-size in pixels from its activity.
  function nodeRadius(n, maxAct) {
    if (n.kind === "home") return 7;
    if (n.kind === "unknown") return 2.5;
    return Math.round((3 + 4 * Math.sqrt(n.act / (maxAct || 1))) * 2) / 2;
  }

  const api = { rng, hashStr, prepare, bridges, hopsFrom, layoutInit, layoutStep, layoutStore, ringLayout, linkStyle, snrStep,
    nodeRadius, homeAnchor, posKey, TICKS, RELAY_ROLES };
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.GraphLogic = api;
})(typeof self !== "undefined" ? self : this);
