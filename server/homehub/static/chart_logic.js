// Pure helpers for the charts in app.js: axis ticks, the log scale,
// searching a series by time, and thinning a long series to what the
// pixels can show. No DOM access, so the host test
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

  const api = { niceTicks, LOG, logTicks, sorted, lowerBound, visibleRange, nearest, thin };
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.ChartLogic = api;
})(typeof self !== "undefined" ? self : this);
