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
  //   opts.fold           chat nodes (clients, sensors: every node that
  //                       is not a repeater or room server) are left
  //                       out; each is counted on the node it was last
  //                       heard through (node.folded, node.foldedNames)
  //   opts.hideUnknown    drop the "unknown <hash>" placeholders
  //   opts.top            draw only the `top` links with the most packets
  //   opts.minPackets     draw only links seen in at least this many packets
  //   opts.hideUncertain  do not draw links through a hop with several
  //                       candidates (when they are drawn, `top` does
  //                       not limit them)
  // The last three only decide link.show. Every link stays in the
  // graph (bridges, hop counts and the links of a hovered node use all
  // of them), and a link is always drawn when it is link.tree: each
  // node's link towards the nearest home node, the one with the most
  // packets, a certain one if there is one. Without those a node would
  // float loose once its weak links are hidden. Links between nodes
  // that reach no home node are always drawn too.
  //   opts.minNode        leave out nodes that have no link with at
  //                       least this many packets
  //   opts.maxNodes       pick minNode (2, 3, 5 or 10) so that about
  //                       this many nodes are left
  // A node that a kept node needs on its way to a home node (along the
  // tree links) is kept whatever its links. The result has minNode
  // (the threshold used) and hidden (how many nodes it left out).
  // A node without any link is dropped, home nodes and nodes with
  // folded chat nodes excepted. Nodes are sorted by id, so everything
  // computed from the result does not depend on the order the server
  // sent. Returns { nodes, links, shown, adj, homes, maxWeight, maxAct,
  // folded }: links have node indexes a / b and cert (weight / packets:
  // 1 when every packet named both ends for certain, 1/n for a hop
  // with n candidates); shown are the links to draw; adj[i] lists
  // [j, link] over all links; node.deg counts the drawn links.
  function prepare(data, opts) {
    const o = opts || {};
    const g = build(data, o, null);
    g.minNode = 1; g.hidden = 0;
    if (!o.maxNodes && !(o.minNode > 1)) return g;
    const n = g.nodes.length, mx = new Int32Array(n);
    for (const l of g.links) { mx[l.a] = Math.max(mx[l.a], l.packets); mx[l.b] = Math.max(mx[l.b], l.packets); }
    const strong = (t) => g.nodes.filter((nd, i) => nd.kind === "home" || mx[i] >= t).length;
    let t = o.minNode || 1;
    if (o.maxNodes && n > o.maxNodes) for (const c of [2, 3, 5, 10]) { t = Math.max(t, c); if (strong(c) <= o.maxNodes) break; }
    if (t <= 1) return g;
    const ids = new Set();
    for (let i = 0; i < n; i++) {
      if (g.nodes[i].kind !== "home" && mx[i] < t) continue;
      for (let v = i; v >= 0 && !ids.has(g.nodes[v].id); v = g.up[v]) ids.add(g.nodes[v].id);
    }
    const out = build(data, o, ids);
    out.minNode = t; out.hidden = n - out.nodes.length;
    return out;
  }
  // only: Set of node ids to keep (null: all).
  function build(data, o, only) {
    const chat = (n) => n.kind === "node" && !RELAY_ROLES.includes(n.role);
    const keep = data.nodes.map((n) => n.kind === "home"
      || ((!only || only.has(n.id)) && (n.kind === "unknown" ? !o.hideUnknown : !o.fold || !chat(n))));
    // Folding: a chat node goes to the other end of its most recent link.
    const via = new Map();
    if (o.fold) for (const l of data.links) for (const [c, t] of [[l.a, l.b], [l.b, l.a]]) {
      if (!chat(data.nodes[c]) || !keep[t]) continue;
      const cur = via.get(c);
      if (!cur || l.last > cur.last || (l.last === cur.last && (l.packets > cur.packets || (l.packets === cur.packets && data.nodes[t].id < data.nodes[cur.t].id)))) via.set(c, { t, last: l.last, packets: l.packets });
    }
    const used = new Set();
    for (const v of via.values()) used.add(v.t);
    const ls = data.links.filter((l) => keep[l.a] && keep[l.b]);
    for (const l of ls) { used.add(l.a); used.add(l.b); }
    const order = data.nodes.map((n, i) => i).filter((i) => data.nodes[i].kind === "home" || used.has(i))
      .sort((p, q) => (data.nodes[p].id < data.nodes[q].id ? -1 : data.nodes[p].id > data.nodes[q].id ? 1 : 0));
    const at = new Map(order.map((i, j) => [i, j]));
    const nodes = order.map((i) => Object.assign({}, data.nodes[i], { act: 0, deg: 0, bridge: 0, folded: 0, foldedNames: [] }));
    let folded = 0;
    for (const [c, v] of [...via].sort((p, q) => q[1].last - p[1].last || p[0] - q[0])) {
      const t = nodes[at.get(v.t)];
      t.folded++; folded++;
      t.foldedNames.push(data.nodes[c].name || data.nodes[c].id.slice(0, 8));
    }
    const adj = nodes.map(() => []);
    const links = ls.map((l) => {
      const p = at.get(l.a), q = at.get(l.b), a = Math.min(p, q), b = Math.max(p, q);
      return { a, b, packets: l.packets, weight: l.weight, cert: Math.min(1, l.weight / l.packets), snr: l.snr, last: l.last, tree: false, show: false };
    }).sort((p, q) => p.a - q.a || p.b - q.b);
    for (const k of links) { adj[k.a].push([k.b, k]); adj[k.b].push([k.a, k]); }
    const homes = nodes.map((n, i) => (n.kind === "home" ? i : -1)).filter((i) => i >= 0);
    const g = { nodes, links, adj, homes, folded };
    const d = hopsFrom(g, homes), sure = (l) => l.cert >= 0.999;
    // up[i]: the node at the other end of i's tree link (-1: none).
    g.up = new Int32Array(nodes.length).fill(-1);
    for (let i = 0; i < nodes.length; i++) {
      if (d[i] <= 0) continue;
      let best = null;
      for (const [w, l] of adj[i]) if (d[w] === d[i] - 1 && (!best || sure(l) > sure(best) || (sure(l) === sure(best) && l.weight > best.weight))) { best = l; g.up[i] = w; }
      best.tree = true;
    }
    const ok = links.filter((l) => !o.hideUncertain || sure(l));
    const pick = new Set(o.top ? ok.slice().sort((p, q) => q.weight - p.weight || p.a - q.a || p.b - q.b).slice(0, o.top)
      : ok.filter((l) => l.packets >= (o.minPackets || 1)));
    // Asked for, the uncertain links are all drawn: few of them are among the busiest.
    for (const l of links) l.show = l.tree || pick.has(l) || d[l.a] < 0 || (!!o.top && !o.hideUncertain && !sure(l));
    g.shown = links.filter((l) => l.show);
    for (const k of g.shown) { nodes[k.a].deg++; nodes[k.b].deg++; }
    g.maxWeight = 0; g.maxAct = 0;
    for (const l of g.shown) g.maxWeight = Math.max(g.maxWeight, l.weight);
    for (const n of nodes) { n.act = (n.adverts || 0) + (n.relayed || 0) + (n.heard || 0); g.maxAct = Math.max(g.maxAct, n.act); }
    return g;
  }

  // What a focused node lights up: itself, its direct neighbours (over
  // every link, drawn or not) and, per home node, one shortest path to
  // it (at each step the link with the most packets). dist: { home
  // index: hopsFrom(g, [home]) }. Returns { nodes: Set of indexes,
  // links: Set of links, path: Set of the links on the paths }.
  function focusSet(g, i, dist) {
    const ns = new Set([i]), ls = new Set(), path = new Set();
    for (const [w, l] of g.adj[i]) { ns.add(w); ls.add(l); }
    for (const h of g.homes) {
      const d = dist[h];
      if (!d || d[i] <= 0) continue;
      for (let v = i; d[v] > 0;) {
        let best = null, to = -1;
        for (const [w, l] of g.adj[v]) if (d[w] === d[v] - 1 && (!best || l.weight > best.weight)) { best = l; to = w; }
        ls.add(best); path.add(best); ns.add(to); v = to;
      }
    }
    return { nodes: ns, links: ls, path };
  }

  // The names that are always drawn: home nodes, bridges and the
  // `busiest` nodes with the most activity. Returns Map(index -> prio);
  // a higher prio wins when two names would overlap.
  function labelSet(g, busiest) {
    const out = new Map();
    const top = g.nodes.map((n, i) => i).filter((i) => g.nodes[i].kind === "node")
      .sort((p, q) => g.nodes[q].act - g.nodes[p].act || p - q).slice(0, busiest);
    top.forEach((i, k) => out.set(i, 1e3 - k));
    // An unknown hop has no name worth a tag.
    g.nodes.forEach((n, i) => { if (n.kind === "home") out.set(i, 1e6); else if (n.bridge && n.kind === "node") out.set(i, 1e4 + n.bridge); });
    return out;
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

  const LINK_LEN = 36, LINK_GROW = 22, LINK_MAX = 150, REPEL = 3600, REPEL_R = 240, GRAVITY = 0.005, TICKS = 300, ALPHA_MIN = 0.005;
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
      for (const l of g.shown || g.links) {
        const a = l.a, b = l.b;
        let dx = x[b] - x[a], dy = y[b] - y[a];
        const d = Math.sqrt(dx * dx + dy * dy) || 1e-6;
        // A leaf sits close to its one neighbour; links between
        // well-connected nodes are longer, which opens up the middle.
        const md = Math.min(g.nodes[a].deg, g.nodes[b].deg);
        const str = al * (0.25 + 0.75 * l.cert) / md;
        const f = (d - Math.min(LINK_MAX, LINK_LEN + LINK_GROW * Math.log2(md))) / d * str;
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

  // Identifies a graph's shape (nodes and drawn links, not their numbers).
  function signature(g) {
    return hashStr(g.nodes.map((n) => n.id).join("|")) + ":" + hashStr((g.shown || g.links).map((l) => l.a + "-" + l.b).join("|"));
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
  // on ring n, nodes that do not reach it on an outer ring. Every node
  // hangs under one parent on the ring inside (the neighbour it shares
  // the most packets with, a certain link before an uncertain one) and
  // gets a slice of its parent's angle in proportion to the leaves
  // below it, so a branch stays together and the tree links run
  // outwards instead of across the picture.
  // Leaves (nodes whose only drawn, certain link is the one to their
  // parent: they hang off it and nothing else) of a parent with
  // at least CLUSTER_MIN of them are drawn as one cluster dot, placed
  // like a single node, unless the parent's id is in `expanded` (a Set).
  // Ring k is further from ring k-1 the more nodes (a cluster counts as
  // one) it holds: RING_GAP + RING_GROW * sqrt(count), and at least
  // 16 px of arc per node, so a sparse inner ring takes little room.
  // Returns { x, y, hops, parent, member, clusters, rings: [{ r, n, label }] }:
  // member[i] is the index in clusters of the cluster node i is folded
  // into (-1: drawn itself); a cluster is { parent, members, x, y } and
  // its members sit on its spot.
  function ringLayout(g, home, expanded) {
    const n = g.nodes.length, hops = hopsFrom(g, [home]), sure = (l) => l.cert >= 0.999;
    const x = new Float64Array(n), y = new Float64Array(n), parent = new Int32Array(n).fill(-1), member = new Int32Array(n).fill(-1);
    const kids = g.nodes.map(() => []), leaves = new Float64Array(n), from = new Float64Array(n), span = new Float64Array(n);
    const order = [], count = [];
    let far = 0;
    for (let i = 0; i < n; i++) {
      if (hops[i] < 0) continue;
      order.push(i); far = Math.max(far, hops[i]);
      let best = -1, bl = null;
      for (const [w, l] of g.adj[i]) {
        if (hops[w] !== hops[i] - 1) continue;
        if (!bl || sure(l) > sure(bl) || (sure(l) === sure(bl) && (l.weight > bl.weight || (l.weight === bl.weight && w < best)))) { best = w; bl = l; }
      }
      parent[i] = best;
      if (best >= 0) kids[best].push(i);
    }
    order.sort((p, q) => hops[p] - hops[q] || p - q);
    // Clusters, in the order of their parents.
    const clusters = [];
    for (const p of order) {
      if (expanded && expanded.has(g.nodes[p].id)) continue;
      const ls = kids[p].filter((i) => !kids[i].length && g.nodes[i].kind !== "home"
        && g.adj[i].every(([w, l]) => w === p || !l.show || !sure(l))).sort((a, b) => a - b);
      if (ls.length < CLUSTER_MIN) continue;
      for (const i of ls) member[i] = clusters.length;
      clusters.push({ parent: p, members: ls, x: 0, y: 0 });
    }
    // The first member of a cluster stands in for all of them.
    const shown = (i) => member[i] < 0 || clusters[member[i]].members[0] === i;
    for (const i of order) if (shown(i)) count[hops[i]] = (count[hops[i]] || 0) + 1;
    for (let k = order.length - 1; k >= 0; k--) {
      const i = order[k];
      if (!shown(i)) continue;
      if (!kids[i].length) leaves[i] = 1;
      if (parent[i] >= 0) leaves[parent[i]] += leaves[i];
    }
    const radius = [0];
    for (let k = 1; k <= far; k++) {
      const c = count[k] || 0;
      radius[k] = Math.round(Math.max(radius[k - 1] + RING_GAP + RING_GROW * Math.sqrt(c), c * 16 / (2 * Math.PI)));
    }
    from[home] = -Math.PI; span[home] = 2 * Math.PI;
    for (const i of order) {
      if (!shown(i)) continue;
      if (i !== home) { const a = from[i] + span[i] / 2; x[i] = radius[hops[i]] * Math.cos(a); y[i] = radius[hops[i]] * Math.sin(a); }
      let at = from[i];
      for (const c of kids[i].sort((p, q) => p - q)) { if (!shown(c)) continue; from[c] = at; span[c] = span[i] * leaves[c] / leaves[i]; at += span[c]; }
    }
    for (const cl of clusters) {
      cl.x = x[cl.members[0]]; cl.y = y[cl.members[0]];
      for (const i of cl.members) { x[i] = cl.x; y[i] = cl.y; }
    }
    const rings = [];
    for (let k = 1; k <= far; k++) rings.push({ r: radius[k], n: count[k] || 0, label: `${k} hop${k > 1 ? "s" : ""}` });
    const out = [];
    for (let i = 0; i < n; i++) if (hops[i] < 0) out.push(i);
    if (out.length) {
      const r = Math.round(Math.max(radius[far] + RING_GAP + RING_GROW * Math.sqrt(out.length), out.length * 16 / (2 * Math.PI)));
      out.forEach((i, k) => { const a = -Math.PI / 2 + 2 * Math.PI * (k + 0.5) / out.length; x[i] = r * Math.cos(a); y[i] = r * Math.sin(a); });
      rings.push({ r, n: out.length, label: "not connected" });
    }
    return { x, y, hops, parent, member, clusters, rings };
  }
  const CLUSTER_MIN = 3, RING_GAP = 40, RING_GROW = 14;

  // How a link is drawn. Width follows its share of packets (count / n,
  // square-root scale up to maxWeight). An uncertain link (cert < 1) is
  // dashed; mode "opacity" also fades it to its certainty, mode
  // "thickness" keeps it opaque so the width alone carries the share.
  function linkStyle(l, maxWeight, mode) {
    const width = Math.round((0.6 + 4.9 * Math.sqrt(Math.min(1, l.weight / (maxWeight || 1)))) * 2) / 2;
    const unsure = l.cert < 0.999;
    const alpha = unsure && mode !== "thickness" ? Math.max(0.1, Math.round(l.cert * 10) / 10) : 1;
    return { width: Math.max(0.5, width), alpha, dash: unsure };
  }

  // SNR colour step 0 (-10 dB and below) .. 8 (+10 dB and above), -1 unknown.
  function snrStep(snr) {
    if (snr === null || snr === undefined) return -1;
    return Math.max(0, Math.min(8, Math.round((snr + 10) / 2.5)));
  }

  // Node marker half-size in pixels from its activity. zoom (the view
  // scale, optional): markers shrink to 60% when the graph is zoomed
  // far out, so a small screen does not show one solid blob.
  function nodeRadius(n, maxAct, zoom) {
    const k = zoom === undefined ? 1 : Math.max(0.6, Math.min(1, Math.sqrt(zoom) * 1.2));
    if (n.kind === "home") return Math.round(7 * k * 2) / 2;
    if (n.kind === "unknown") return 2.5;
    return Math.round((3 + 4 * Math.sqrt(n.act / (maxAct || 1))) * k * 2) / 2;
  }

  // Hashes layout: rings of path-hash slots around the home nodes.
  // Ring r (1 = the last repeater before a home node) has 256 slots,
  // one per first byte of a hop hash. Angle in radians, 0 at the top,
  // clockwise: byte / 256 of a full turn.
  function hashAngle(b) { return (b / 256) * 2 * Math.PI - Math.PI / 2; }
  // Radius of ring r, step = pixels between rings. Ring 1 sits
  // HASH_HOLE steps further out than one step, so the inner rings, where
  // most paths pass, have room for their 256 slots.
  const HASH_HOLE = 1.5;
  function hashRadius(r, step) { return (r + HASH_HOLE) * step; }
  // Screen offset of slot b on ring r from the centre.
  function hashSlotXY(r, b, step) { const a = hashAngle(b), R = hashRadius(r, step); return [Math.cos(a) * R, Math.sin(a) * R]; }
  // The server's hpaths ([{h, p, n}], p = hex of the first byte of every
  // hop, nearest the home first) merged into distinct paths and slots.
  //   homes: names of the home nodes to count (falsy: all)
  // Returns { paths: [{ b: [bytes], n }] busiest first, slots: Map of
  // "ring:byte" -> { r, b, n, paths: [path index] }, rings, maxN,
  // maxSlot }. A path counts for every slot on it; a path that passes
  // the same slot twice counts once there.
  function hashAggregate(hpaths, homes) {
    const keep = homes && homes.length ? new Set(homes) : null, by = new Map();
    for (const x of hpaths || []) {
      if (keep && !keep.has(x.h)) continue;
      if (!x.p || x.p.length % 2) continue;
      const k = x.p.toLowerCase();
      by.set(k, (by.get(k) || 0) + x.n);
    }
    const paths = [...by].map(([k, n]) => {
      const b = [];
      for (let i = 0; i < k.length; i += 2) b.push(parseInt(k.slice(i, i + 2), 16));
      return { b, n, k };
    }).sort((a, c) => c.n - a.n || (a.k < c.k ? -1 : 1));
    const slots = new Map();
    let rings = 0, maxN = 0, maxSlot = 0;
    paths.forEach((p, i) => {
      rings = Math.max(rings, p.b.length); maxN = Math.max(maxN, p.n);
      p.b.forEach((b, j) => {
        const key = (j + 1) + ":" + b;
        let s = slots.get(key);
        if (!s) slots.set(key, s = { r: j + 1, b, n: 0, paths: [] });
        s.n += p.n; s.paths.push(i);
        maxSlot = Math.max(maxSlot, s.n);
      });
    });
    return { paths, slots, rings, maxN, maxSlot };
  }
  // Line width and opacity of a path seen n times, log scale against
  // the busiest (maxN): 1 time = thin and faint, the busiest = 5 px at 80%.
  function hashPathStyle(n, maxN) {
    const k = maxN > 1 ? Math.log(n) / Math.log(maxN) : 1;
    return { width: 0.6 + 4.4 * k, alpha: 0.05 + 0.75 * k };
  }
  // Slot dot radius from its traffic, square-root scale.
  function hashSlotRadius(n, maxSlot) { return 2 + 5 * Math.sqrt(n / (maxSlot || 1)); }
  // The slot nearest to (x, y) (offsets from the centre), within tol
  // pixels, or null. step: pixels between rings.
  function hashSlotAt(agg, x, y, step, tol) {
    const d = Math.hypot(x, y), r = Math.round(d / step - HASH_HOLE);
    if (r < 1 || r > agg.rings || Math.abs(d - hashRadius(r, step)) > tol) return null;
    let a = Math.atan2(y, x) + Math.PI / 2;
    if (a < 0) a += 2 * Math.PI;
    const b0 = Math.round(a / (2 * Math.PI) * 256) & 255;
    let best = null, bd = tol;
    for (let db = -3; db <= 3; db++) {
      const s = agg.slots.get(r + ":" + ((b0 + db) & 255));
      if (!s) continue;
      const [sx, sy] = hashSlotXY(r, s.b, step), e = Math.hypot(sx - x, sy - y);
      if (e <= bd) { bd = e; best = s; }
    }
    return best;
  }

  const api = { rng, hashStr, prepare, focusSet, labelSet, bridges, hopsFrom, layoutInit, layoutStep, layoutStore, signature, ringLayout, linkStyle, snrStep,
    nodeRadius, homeAnchor, hashAngle, hashRadius, hashSlotXY, HASH_HOLE, hashAggregate, hashPathStyle, hashSlotRadius, hashSlotAt, posKey, TICKS, RELAY_ROLES, CLUSTER_MIN };
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.GraphLogic = api;
})(typeof self !== "undefined" ? self : this);
