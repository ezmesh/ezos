// Pure helpers for the Nodes > Map view: position checks, the outlier
// filter that picks what the initial view fits, Web Mercator maths, marker
// clustering and label decluttering. No DOM access, so the host test
// (tools/tests/homehub_map.cjs) can run it under node.
"use strict";
(function (root) {
  const R_KM = 6371;
  const TILE = 256;

  // A usable position: finite, in range, and not at or next to 0,0 (what
  // nodes without a GPS fix often advertise).
  function validPos(lat, lon) {
    if (typeof lat !== "number" || typeof lon !== "number" || !isFinite(lat) || !isFinite(lon)) return false;
    if (lat < -85 || lat > 85 || lon < -180 || lon > 180) return false;
    return !(Math.abs(lat) < 0.5 && Math.abs(lon) < 0.5);
  }

  function distKm(a, b) {
    const r = Math.PI / 180, dLat = (b.lat - a.lat) * r, dLon = (b.lon - a.lon) * r;
    const h = Math.sin(dLat / 2) ** 2 + Math.cos(a.lat * r) * Math.cos(b.lat * r) * Math.sin(dLon / 2) ** 2;
    return 2 * R_KM * Math.asin(Math.min(1, Math.sqrt(h)));
  }

  function median(xs) {
    const s = xs.slice().sort((a, b) => a - b), m = s.length >> 1;
    return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
  }

  function quantile(xs, q) {
    const s = xs.slice().sort((a, b) => a - b);
    return s[Math.min(s.length - 1, Math.floor(q * (s.length - 1) + 0.5))];
  }

  // Splits nodes into the main cluster and outliers.
  //   nodes: [{lat, lon, name, ...}]; homeNames: names of the user's own
  //   nodes (home nodes, identities). The centre is the median of the home
  //   nodes' positions when any has one, else the median of all positions.
  //   A node is an outlier when it is further from the centre than
  //   max(minKm, factor * the 75th percentile distance).
  // Returns { valid, invalid, inView, outliers, center, radiusKm }.
  function splitOutliers(nodes, homeNames, opts) {
    const o = Object.assign({ factor: 4, minKm: 25 }, opts || {});
    const valid = [], invalid = [];
    for (const n of nodes) (validPos(n.lat, n.lon) ? valid : invalid).push(n);
    if (!valid.length) return { valid, invalid, inView: [], outliers: [], center: null, radiusKm: 0 };
    const homes = new Set((homeNames || []).map((s) => String(s).toLowerCase()));
    const own = valid.filter((n) => n.name && homes.has(String(n.name).toLowerCase()));
    const base = own.length ? own : valid;
    const center = { lat: median(base.map((n) => n.lat)), lon: median(base.map((n) => n.lon)) };
    const d = valid.map((n) => distKm(center, n));
    const radiusKm = Math.max(o.minKm, o.factor * quantile(d, 0.75));
    const inView = [], outliers = [];
    valid.forEach((n, i) => (d[i] <= radiusKm ? inView : outliers).push(n));
    return { valid, invalid, inView, outliers, center, radiusKm };
  }

  // Web Mercator world pixels at zoom z (fractional z allowed).
  function project(lat, lon, z) {
    const s = TILE * Math.pow(2, z), r = lat * Math.PI / 180;
    return { x: (lon + 180) / 360 * s, y: (1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2 * s };
  }
  function unproject(x, y, z) {
    const s = TILE * Math.pow(2, z);
    const n = Math.PI - 2 * Math.PI * y / s;
    return { lat: 180 / Math.PI * Math.atan(Math.sinh(n)), lon: x / s * 360 - 180 };
  }

  // Centre and zoom that fit every point in a w x h viewport with `pad`
  // pixels to spare, clamped to [minZ, maxZ].
  function fitView(pts, w, h, pad, minZ, maxZ) {
    if (!pts.length) return { lat: 52.1, lon: 5.3, z: 7 };
    const lats = pts.map((p) => p.lat), lons = pts.map((p) => p.lon);
    const a = project(Math.max(...lats), Math.min(...lons), 0), b = project(Math.min(...lats), Math.max(...lons), 0);
    const dx = Math.max(b.x - a.x, 1e-9), dy = Math.max(b.y - a.y, 1e-9);
    let z = Math.log2(Math.min((w - 2 * pad) / dx, (h - 2 * pad) / dy));
    z = Math.max(minZ, Math.min(maxZ, Math.floor(z * 4) / 4));
    const c = unproject((a.x + b.x) / 2, (a.y + b.y) / 2, 0);
    return { lat: c.lat, lon: c.lon, z };
  }

  // Greedy clustering in screen space: items sorted by priority (high
  // first) each claim every unclaimed item within `radius` pixels.
  //   items: [{x, y, prio, ...}]. Returns [{x, y, members: [...]}], the
  //   cluster sits at its highest-priority member.
  function cluster(items, radius) {
    const order = items.slice().sort((a, b) => b.prio - a.prio);
    const used = new Set(), out = [];
    for (const it of order) {
      if (used.has(it)) continue;
      used.add(it);
      const c = { x: it.x, y: it.y, members: [it] };
      for (const o of order) {
        if (used.has(o)) continue;
        if (Math.abs(o.x - it.x) <= radius && Math.abs(o.y - it.y) <= radius) { used.add(o); c.members.push(o); }
      }
      out.push(c);
    }
    return out;
  }

  // Picks which labels to draw: highest priority first, a label is kept
  // only when its box overlaps no kept label and no marker box.
  //   labels: [{x, y, w, h, prio}] (box top-left + size); obstacles:
  //   [{x, y, w, h}]. Returns the kept labels.
  function declutter(labels, obstacles) {
    const hit = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
    const kept = [];
    for (const l of labels.slice().sort((a, b) => b.prio - a.prio)) {
      if (kept.some((k) => hit(k, l)) || (obstacles || []).some((o) => o.owner !== l.owner && hit(o, l))) continue;
      kept.push(l);
    }
    return kept;
  }

  // Tile URL from a template with {z} {x} {y} (and optional {s}).
  function tileUrl(tpl, z, x, y) {
    return tpl.replace("{z}", z).replace("{x}", x).replace("{y}", y).replace("{s}", "abc"[(x + y) % 3]);
  }

  const api = { validPos, distKm, median, quantile, splitOutliers, project, unproject, fitView, cluster, declutter, tileUrl, TILE };
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.MapLogic = api;
})(typeof self !== "undefined" ? self : this);
