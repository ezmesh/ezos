// Host test for server/homehub/static/chart_logic.js (the chart helpers
// of the home hub UI): axis ticks, the log scale, binary search over a
// series, thinning a long line to what the pixels can show, and the row
// window, sizing rows and heatmap steps of the tables and small canvases.
// Run: node tools/tests/homehub_chart.cjs
"use strict";
const assert = require("assert");
const path = require("path");
const CL = require(path.join(__dirname, "..", "..", "server", "homehub", "static", "chart_logic.js"));

let n = 0;
function t(name, fn) { fn(); n++; }

t("nice ticks cover the range in 1-2-5 steps", () => {
  assert.deepStrictEqual(CL.niceTicks(0, 10, 5), [0, 2, 4, 6, 8, 10]);
  assert.deepStrictEqual(CL.niceTicks(-118, -104, 4), [-115, -110, -105]);
  assert.deepStrictEqual(CL.niceTicks(0, 1, 4), [0, 0.5, 1]);
  assert.ok(CL.niceTicks(-0.3, 0.3, 4).includes(0));       // no -0 or 1e-17
});

t("log scale keeps zero and its ticks", () => {
  assert.strictEqual(CL.LOG.t(0), 0);
  assert.ok(Math.abs(CL.LOG.inv(CL.LOG.t(999)) - 999) < 1e-6);
  assert.deepStrictEqual(CL.logTicks(50), [0, 1, 2, 5, 10, 20, 50]);
  assert.deepStrictEqual(CL.logTicks(5000), [0, 1, 10, 100, 1000]);
});

const pts = Array.from({ length: 100 }, (_, i) => [1000 + i * 10, i]);

t("binary search", () => {
  assert.ok(CL.sorted(pts));
  assert.ok(!CL.sorted([[2, 0], [1, 0]]));
  assert.strictEqual(CL.lowerBound(pts, 0), 0);
  assert.strictEqual(CL.lowerBound(pts, 1000), 0);
  assert.strictEqual(CL.lowerBound(pts, 1001), 1);
  assert.strictEqual(CL.lowerBound(pts, 99999), 100);
  assert.strictEqual(CL.nearest([], 5), -1);
  assert.strictEqual(CL.nearest(pts, -5), 0);
  assert.strictEqual(CL.nearest(pts, 1014), 1);
  assert.strictEqual(CL.nearest(pts, 1016), 2);
  assert.strictEqual(CL.nearest(pts, 1e9), 99);
  // Same answer as a linear scan for every position.
  for (let x = 990; x < 2010; x += 3) {
    let best = 0;
    pts.forEach((p, i) => { if (Math.abs(p[0] - x) < Math.abs(pts[best][0] - x)) best = i; });
    assert.strictEqual(CL.nearest(pts, x), best, "x=" + x);
  }
});

t("visible range keeps one point on each side", () => {
  assert.deepStrictEqual(CL.visibleRange(pts, 1205, 1295), [20, 31]);
  assert.deepStrictEqual(CL.visibleRange(pts, 0, 1e9), [0, 100]);
  const [a, b] = CL.visibleRange(pts, 1205, 1295);
  assert.ok(pts[a][0] <= 1205 && pts[b - 1][0] >= 1295);
});

t("thin leaves short series alone", () => {
  assert.strictEqual(CL.thin(pts, 0, 100, (x) => x - 1000, 1000), null);
});

t("thin keeps every pixel column's extremes, ends and gaps", () => {
  // 20000 points on 100 pixel columns, with a spike, a dip and a gap.
  const big = Array.from({ length: 20000 }, (_, i) => [i, Math.sin(i / 300) * 10]);
  big[4321][1] = 500; big[15000][1] = -400; big[9000][1] = null;
  const px = (x) => x / 200;
  const idx = CL.thin(big, 0, big.length, px, 100);
  assert.ok(idx.length <= 100 * 4 + 6, "at most four points per column: " + idx.length);
  for (let i = 1; i < idx.length; i++) assert.ok(idx[i] > idx[i - 1], "ascending, no duplicates");
  assert.ok(idx.includes(4321) && idx.includes(15000), "peak and dip kept");
  assert.ok(idx.includes(9000), "the gap still breaks the line");
  assert.strictEqual(idx[0], 0);
  assert.strictEqual(idx[idx.length - 1], big.length - 1);
  // Per column the kept points span the same min and max as the data.
  for (let c = 0; c < 100; c++) {
    const all = [], kept = [];
    for (let i = c * 200; i < (c + 1) * 200; i++) if (big[i][1] !== null) all.push(big[i][1]);
    for (const i of idx) if (Math.floor(px(big[i][0])) === c && big[i][1] !== null) kept.push(big[i][1]);
    assert.strictEqual(Math.min(...kept), Math.min(...all), "min of column " + c);
    assert.strictEqual(Math.max(...kept), Math.max(...all), "max of column " + c);
  }
});

t("row window of a long table", () => {
  // 367 rows of 36 px; the viewport shows 600 px starting 3600 px down.
  assert.deepStrictEqual(CL.rowWindow(3600, 4200, 36, 367), [100, 117]);
  assert.deepStrictEqual(CL.rowWindow(-200, 400, 36, 367), [0, 12]);          // table starts below the viewport top
  assert.deepStrictEqual(CL.rowWindow(13000, 13600, 36, 367), [361, 367]);    // clamped at the end
  assert.deepStrictEqual(CL.rowWindow(50000, 50600, 36, 367), [367, 367]);    // scrolled past it
  assert.deepStrictEqual(CL.rowWindow(0, 600, 36, 5), [0, 5]);
});

t("built rows are kept while they cover the view with rows to spare", () => {
  assert.ok(CL.windowCovers(88, 129, 100, 117, 367, 4));
  assert.ok(!CL.windowCovers(88, 129, 90, 107, 367, 4));      // within 4 rows of the top edge
  assert.ok(!CL.windowCovers(88, 129, 112, 129, 367, 4));     // and of the bottom edge
  assert.ok(CL.windowCovers(0, 29, 0, 17, 367, 4));           // nothing above row 0 to build
  assert.ok(CL.windowCovers(338, 367, 350, 367, 367, 4));     // nor below the last row
});

t("sizing rows: the widest cells of every column", () => {
  const items = [["a", "12"], ["WWWW", "1"], ["iiiiii", "123456"], ["bb", "1234"], ["x", "x"]];
  // Column 0 is proportional (W is wide, i narrow), column 1 counts characters.
  const width = (tx, c) => (c === 0 ? [...tx].reduce((a, ch) => a + (ch === "W" ? 3 : ch === "i" ? 0.5 : 1), 0) : tx.length);
  const got = CL.widestItems(items, (it) => it, width, 2);
  assert.ok(got.has(items[1]) && got.has(items[2]) && got.has(items[3]));
  assert.strictEqual(got.size, 3);
  assert.strictEqual(CL.widestItems([], (it) => it, width, 2).size, 0);
  assert.strictEqual(CL.widestItems([[null, undefined]], (it) => it, width, 2).size, 1);
});

t("estimated text width ranks names without asking the browser", () => {
  assert.ok(CL.roughWidth("WWWW") > CL.roughWidth("iiiiii"));
  assert.ok(CL.roughWidth("NL-AMS-RP") > CL.roughWidth("nl-ams-rp"));
  assert.ok(CL.roughWidth("ab\u{1F50B}") > CL.roughWidth("abc"));     // an emoji is about two letters wide
  assert.strictEqual(CL.roughWidth(""), 0);
});

t("heatmap steps", () => {
  assert.strictEqual(CL.heatStep(0, 100), 0);
  assert.strictEqual(CL.heatStep(1, 100), 1);
  assert.strictEqual(CL.heatStep(50, 100), 2);
  assert.strictEqual(CL.heatStep(100, 100), 4);
  assert.strictEqual(CL.heatStep(3, 0), 4);                   // a max of 0 does not divide by zero
});

console.log(`homehub_chart: ${n} tests passed`);
