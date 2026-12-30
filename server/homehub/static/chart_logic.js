// Pure helpers for the charts and windowed tables in app.js: axis
// ticks, the log scale, searching a series by time, thinning a long
// series to what the pixels can show, and which rows of a long table
// to build. No DOM access, so the host test
// (tools/tests/homehub_chart.cjs) can run it under node.
"use strict";
(function (root) {
  // "Nice" linear ticks: about n steps of 1, 2 or 5 x 10^k covering [a, b].
  function niceTicks(a, b, n) {
    const raw = (b - a) / Math.max(1, n), mag = Math.pow(10, Math.floor(Math.log10(raw || 1)));
    const step = [1, 2, 5, 10].map((m) => m * mag).find((s) => s >= raw) || raw;
    const out = [];
    for (let v = Math.ceil(a / step - 1e-9) * step; v <= b + step * 1e-9; v += step) out.push(Math.abs(v) < step * 1e-9 ? 0 : v);
    return out;
  }

  // Log scale for counts: t(v) = log10(1 + v), so 0 stays on the axis
  // (as the bottom "0" tick) and values >= 10 read like a plain log axis.
  const LOG = { t: (v) => Math.log10(1 + Math.max(0, v)), inv: (t) => Math.pow(10, t) - 1 };

  // Decade ticks 0, 1, 10, 100, ... up to vmax; with fewer than three
  // decades also 2 and 5 times each decade, so short ranges get labels.
  function logTicks(vmax) {
    const out = [0];
    const few = vmax < 100;
    for (let d = 1; d <= vmax * 1.0001; d *= 10) {
      out.push(d);
      if (few) for (const m of [2, 5]) if (d * m <= vmax * 1.0001) out.push(d * m);
    }
    return out.sort((a, b) => a - b);
  }

  // True when the points ([x, ...] each) are in ascending x order, which
  // the searches below need.
  function sorted(pts) {
    for (let i = 1; i < pts.length; i++) if (pts[i][0] < pts[i - 1][0]) return false;
    return true;
  }

  // First index whose x is >= x (pts.length when there is none).
  function lowerBound(pts, x) {
    let lo = 0, hi = pts.length;
    while (lo < hi) { const m = (lo + hi) >> 1; if (pts[m][0] < x) lo = m + 1; else hi = m; }
    return lo;
  }

  // Index range [i0, i1) of the points a window [x0, x1] can show: the
  // points inside it plus one on each side, so a line runs to the edges.
  function visibleRange(pts, x0, x1) {
    return [Math.max(0, lowerBound(pts, x0) - 1), Math.min(pts.length, lowerBound(pts, x1) + 1)];
  }

  // Index of the point nearest to x, or -1 for an empty series.
  function nearest(pts, x) {
    if (!pts.length) return -1;
    const i = lowerBound(pts, x);
    if (i <= 0) return 0;
    if (i >= pts.length) return pts.length - 1;
    return x - pts[i - 1][0] <= pts[i][0] - x ? i - 1 : i;
  }

  // Indexes of the points of [i0, i1) worth drawing as a line on `width`
  // pixel columns, where px(x) is the column of x. With more than four
  // points per column, each column keeps its first, lowest, highest and
  // last point, so every peak and dip stays and the line looks the same;
  // a missing value (null y) is always kept, since it breaks the line.
  // Returns null when all points should be drawn.
  function thin(pts, i0, i1, px, width) {
    if (i1 - i0 <= width * 4) return null;
    const out = [];
    let col = null, first = -1, lo = -1, hi = -1, last = -1;
    const flush = () => {
      if (first < 0) return;
      const a = lo < hi ? lo : hi, b = lo < hi ? hi : lo;
      out.push(first);
      if (a > first && a < last) out.push(a);
      if (b > a && b < last) out.push(b);
      if (last > first) out.push(last);
      first = -1;
    };
    for (let i = i0; i < i1; i++) {
      const y = pts[i][1];
      if (y === null || y === undefined) { flush(); out.push(i); col = null; continue; }
      const c = Math.floor(px(pts[i][0]));
      if (c !== col || first < 0) { flush(); col = c; first = lo = hi = last = i; continue; }
      if (y < pts[lo][1]) lo = i;
      if (y > pts[hi][1]) hi = i;
      last = i;
    }
    flush();
    return out;
  }

  // Windowed tables (app.js vtable). Rows [first, last) of n rows of
  // height rowH that a viewport from `top` to `bottom` shows, both
  // measured from the top of the first row.
  function rowWindow(top, bottom, rowH, n) {
    const clamp = (v) => Math.max(0, Math.min(n, v));
    return [clamp(Math.floor(top / rowH)), clamp(Math.ceil(bottom / rowH))];
  }

  // True while the built rows [i0, i1) still cover the visible rows
  // [v0, v1) with `edge` rows to spare on each side (or reach the ends
  // of the table), so a small scroll does not rebuild the window.
  function windowCovers(i0, i1, v0, v1, n, edge) {
    return i0 <= Math.max(0, v0 - edge) && i1 >= Math.min(n, v1 + edge);
  }

  // The items whose rows a table needs to size its columns: per column
  // the `keep` items with the widest cell. texts(item) is the text of
  // each cell and width(text, column) its width in any unit.
  function widestItems(items, texts, width, keep) {
    const best = [];
    if (keep < 1) return new Set();
    for (const it of items) {
      texts(it).forEach((tx, c) => {
        const w = width(String(tx ?? ""), c), b = best[c] || (best[c] = []);
        if (b.length < keep || w > b[b.length - 1][0]) {
          b.push([w, it]); b.sort((x, y) => y[0] - x[0]);
          if (b.length > keep) b.length = keep;
        }
      });
    }
    const out = new Set();
    for (const b of best) for (const e of b || []) out.add(e[1]);
    return out;
  }

  // Rough width of a text in a proportional font, in units of one
  // average lower-case letter. Only used to rank texts by width, where
  // asking the browser (canvas measureText) cost 300 ms for 370 node
  // names on a phone: names with emoji made it load fallback fonts.
  // The classes are the glyph widths of a common sans-serif UI font.
  const GLYPH_W = [[0.47, "'ijl .,:;!J"], [0.65, "-Ift/r\"()[]"], [0.9, "zscvyFLxk?_"],
    [1.1, "oPbpdgqhKnuRCAB#"], [1.33, "UDGHNOQ&w"], [1.65, "MWm@"]];
  const GLYPH = new Map();
  for (const [w, chars] of GLYPH_W) for (const ch of chars) GLYPH.set(ch, w);
  function roughWidth(text) {
    let w = 0;
    for (const ch of text) {
      const c = ch.codePointAt(0);
      if (c > 0x2e7f || (c >= 0x2600 && c <= 0x27bf)) w += 2.3;      // emoji, CJK, pictographs
      else if (c > 0x7e) w += 1.6;
      else w += GLYPH.get(ch) || 1.03;
    }
    return w;
  }

  // Heatmap step 0..4 of a count against the busiest cell: 0 only for
  // an empty cell, 4 only near the maximum.
  function heatStep(v, max) {
    return v ? Math.min(4, 1 + Math.floor(3.999 * v / Math.max(1, max))) : 0;
  }

  const api = { niceTicks, LOG, logTicks, sorted, lowerBound, visibleRange, nearest, thin, rowWindow, windowCovers, widestItems, roughWidth, heatStep };
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.ChartLogic = api;
})(typeof self !== "undefined" ? self : this);
