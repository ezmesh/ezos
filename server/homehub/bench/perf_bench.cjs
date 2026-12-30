#!/usr/bin/env node
// Home hub UI performance benchmark. Drives a running hub in headless
// Chromium over CDP and reports, per view: time until the charts are
// drawn and painted, long tasks, main thread / layout / style time, JS
// heap, DOM size, and the cost of chart interaction (hover, wheel zoom,
// drag pan, legend toggle, window switch, scrolling, the periodic
// refresh), the Homes page taking a new status answer in place, the
// windowed Nodes table, the hover read-out of the heatmaps and
// sparklines, and the network graph (opening it, a first layout until it
// settles, hover, zoom and pan on its canvas). Also times the API endpoints: the warmed rollup paths as
// the first thing after login, then each endpoint cold and from the
// server's response cache.
//
//   NODE_PATH=<dir with playwright>/node_modules \
//   HUB_URL=http://hub:8080 HUB_PASSWORD=... \
//   node server/homehub/bench/perf_bench.cjs [options]
//
//   --throttle N    CPU throttling rates to run, comma separated (default 1,4)
//   --out FILE      write the full result as JSON
//   --check         exit 1 when a budget (BUDGETS below) is exceeded
//   --profile VIEW  print the hottest functions (self time) for one scenario
//   --trace         also record a trace per view for paint / raster time
//   --only A,B      run only these views
//   --no-api        skip the API endpoint timing
//
// The password is only read from the environment and typed into the
// login form; it is never printed. See "Performance" in ../README.md.
"use strict";

const fs = require("node:fs");

let chromium;
try { ({ chromium } = require("playwright")); } catch (e) {
  try { ({ chromium } = require("playwright-core")); } catch (e2) {
    console.error("playwright not found. Install it somewhere (npm i playwright) and set NODE_PATH to that node_modules.");
    process.exit(2);
  }
}

const args = process.argv.slice(2);
const flag = (n) => args.includes(n);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 && args[i + 1] ? args[i + 1] : d; };
const BASE = (process.env.HUB_URL || "http://127.0.0.1:8080").replace(/\/$/, "");
const PASSWORD = process.env.HUB_PASSWORD || "";
const RATES = opt("--throttle", "1,4").split(",").map(Number);
const ONLY = opt("--only", "") ? opt("--only", "").split(",") : null;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Budgets in milliseconds unless noted, checked with --check. "x1" is the
// unthrottled run, "x4" the run with 4x CPU throttling (a mid-range
// phone). Set at about twice the numbers measured against a Raspberry
// Pi 4 hub from a desktop on the LAN, so run-to-run noise passes and a
// regression that brings back a DOM node per data point, a rebuild per
// refresh or a 40 ms stall per small response does not.
//   open_warm      view switch until painted, API answers already in the client cache
//   nodes_open     the Nodes table until painted, nothing in the client cache
//   refresh_*      main thread time of one periodic refresh, without / with new data
//   refresh_status the same when only the Homes status answer changed (must not rebuild the page)
//   *_p95_frame    95th percentile frame time while hovering, zooming, panning, scrolling
//                  (scroll: charts already drawn; scroll_cold: straight after opening the page)
//   scroll_fps     least frames per second while scrolling a page whose charts are drawn
//   chart_nodes    DOM elements in one chart
//   view_nodes     DOM elements of a view, also after scrolling through it
//   graph_open     the network graph (30 days) until painted, nothing in the client cache
//   graph_settle   a first force layout of that graph, no stored positions, until it stops
//   graph_slice    longest main thread task while that layout runs (it works in slices)
//   api_cold       an API request the server's response cache has not seen
//   api_warm       the first request for a rollup path the server keeps warm
//   api_small      round trip minus handler time of a request with an answer under 4 kB
const BUDGETS = {
  x1: { open_warm: 300, nodes_open: 150, refresh_same: 100, refresh_changed: 200, refresh_status: 30, hover_p95_frame: 25, zoom_p95_frame: 25,
    pan_p95_frame: 25, scroll_p95_frame: 25, scroll_cold_p95_frame: 30, legend: 50, zoom_reset: 50, window_switch: 900, first_chart: 150,
    chart_nodes: 20, view_nodes: 2000, scroll_fps: 57, graph_open: 200, graph_settle: 3000, graph_slice: 50 },
  x4: { open_warm: 900, nodes_open: 150, refresh_same: 300, refresh_changed: 700, refresh_status: 100, hover_p95_frame: 40, zoom_p95_frame: 40,
    pan_p95_frame: 40, scroll_p95_frame: 40, scroll_cold_p95_frame: 60, legend: 120, zoom_reset: 120, window_switch: 1800, first_chart: 300,
    scroll_fps: 45, graph_open: 300, graph_settle: 8000, graph_slice: 100 },
  api_cold: 1500, api_warm: 150, api_small: 30,
};

// view: tab; sel: list selection; pre: state set before rendering.
// charts: false for views without charts (time to content instead).
const VIEWS = [
  { name: "overview", view: "stats", sel: { stats: "overview" }, pre: { statDays: 30 } },
  { name: "traffic", view: "stats", sel: { stats: "traffic" }, pre: { statDays: 30 }, pix: true },
  { name: "chattiness", view: "stats", sel: { stats: "talkers" }, pre: { statDays: 30, trafficTab: "dms" }, pix: true },
  { name: "homes-1d", view: "nodes", sel: null, pre: { homeDays: 1 } },
  { name: "homes-3d", view: "nodes", sel: null, pre: { homeDays: 3 }, interact: true, status: true },
  { name: "homes-7d", view: "nodes", sel: null, pre: { homeDays: 7 }, interact: true },
  { name: "homes-30d", view: "nodes", sel: null, pre: { homeDays: 30 } },
  { name: "nodes", view: "mesh", sel: { mesh: "all" }, pre: { days: 7 }, table: true },
  { name: "node-signal", view: "mesh", sel: "FIRST_NODE", pre: { days: 7, sigDays: 30 }, interact: true },
  { name: "coverage", view: "cov", sel: { cov: "*" }, pre: {} },
  // prefs: Nodes > Graph settings (localStorage), the widest window.
  { name: "graph", view: "mesh", sel: { mesh: "graph" }, pre: { days: 7 }, graph: true,
    prefs: { layout: "force", days: 30, chat: true, unknown: true, links: 1, uncshow: true, unc: "opacity" } },
];

// What the hub recomputes on its own (WARM_PATHS in homehub.py).
const WARM = ["/api/homes/stats?days=3", "/api/stats?days=30", "/api/stats/traffic?hours=24", "/api/mesh?days=7", "/api/graph?days=7"];
const API = ["/api/homes", "/api/homes/stats?days=1", "/api/homes/stats?days=3", "/api/homes/stats?days=7", "/api/homes/stats?days=30",
  "/api/stats?days=30", "/api/stats/traffic?hours=24", "/api/mesh?days=7", "/api/graph?days=7", "/api/graph?days=30", "/api/changes", "/api/coverage", "/api/coverage/points",
  "/api/nodes", "/static/app.js", "/static/app.css"];

function pctl(a, p) { if (!a.length) return 0; const s = [...a].sort((x, y) => x - y); return s[Math.min(s.length - 1, Math.floor(p * s.length))]; }
const r1 = (v) => Math.round(v * 10) / 10;

// Runs in the page before app.js: long task log and frame helpers.
function initScript() {
  window.__perf = { lt: [], intervals: [] };
  // The app starts its periodic refresh at the end of boot(); the
  // benchmark waits for that timer and stops it, to run refreshes itself.
  const si = window.setInterval;
  window.setInterval = (...a) => { const id = si(...a); window.__perf.intervals.push(id); return id; };
  try {
    new PerformanceObserver((l) => { for (const e of l.getEntries()) window.__perf.lt.push([e.startTime, e.duration]); })
      .observe({ entryTypes: ["longtask"] });
  } catch (e) { /* no long task API */ }
  // Resolves after the frame that follows the current work was presented.
  // Runs fn in a timer task: script run directly by a CDP evaluate call
  // is not counted in Performance.getMetrics' ScriptDuration.
  window.__perf.task = (fn) => new Promise((res, rej) => setTimeout(() => Promise.resolve().then(fn).then(res, rej), 0));
  window.__perf.painted = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(() => r(performance.now()))));
  // Records frame times until the returned function is called.
  window.__perf.rec = () => {
    const ts = []; let on = true;
    const f = () => { ts.push(performance.now()); if (on) requestAnimationFrame(f); };
    requestAnimationFrame(f);
    window.__perf.stop = () => { on = false; return ts; };
  };
}

async function main() {
  if (!PASSWORD) { console.error("HUB_PASSWORD is not set."); process.exit(2); }
  const launch = { headless: true };
  if (process.env.CHROMIUM) launch.executablePath = process.env.CHROMIUM;
  let browser;
  try { browser = await chromium.launch(launch); } catch (e) {
    browser = await chromium.launch({ headless: true, executablePath: "/usr/bin/chromium" });
  }
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 1 });
  await ctx.addInitScript(initScript);
  const page = await ctx.newPage();
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  const net = [];
  page.on("requestfinished", async (rq) => {
    try {
      const u = new URL(rq.url());
      if (!u.pathname.startsWith("/api/")) return;
      const t = rq.timing(), rs = await rq.response(), sz = await rq.sizes();
      net.push({ path: u.pathname + u.search.replace(/[?&]homes=[^&]*/, ""), status: rs.status(), ms: r1(t.responseEnd), ttfb: r1(t.responseStart), bytes: sz.responseBodySize });
    } catch (e) { /* page closed */ }
  });

  await page.goto(BASE + "/login");
  await page.fill("#pw", PASSWORD);
  const t0 = Date.now();
  await Promise.all([page.waitForURL(BASE + "/"), page.press("#pw", "Enter")]);
  await page.waitForFunction(() => typeof S === "object" && S.csrf && window.__perf.intervals.length > 0);
  const bootMs = Date.now() - t0;
  // First request of this session for the warmed rollups, before any
  // view asked for them; together, as a page asks for what it shows.
  const first = flag("--no-api") ? [] : await Promise.all(WARM.map(async (p) => {
    const t = Date.now(), r = await ctx.request.get(BASE + p, { headers: { "Accept-Encoding": "gzip" } });
    await r.body();
    return { path: p, ms: Date.now() - t, server: r.headers()["server-timing"] || "" };
  }));
  // Headless Chromium takes 60 ms (250 ms at 4x) to load its emoji font
  // the first time a page lays out an emoji. Node names contain them, so
  // without this the first view with names would be charged for it.
  await page.evaluate(() => {
    const e = document.body.appendChild(document.createElement("span"));
    e.textContent = "\u{1F50B}\u2600\u{1F5D1}"; e.getBoundingClientRect(); e.remove();
  });
  const cdp = await ctx.newCDPSession(page);
  await cdp.send("Performance.enable");
  const metrics = async () => Object.fromEntries((await cdp.send("Performance.getMetrics")).metrics.map((m) => [m.name, m.value]));

  // Also the follow-up refresh after a stale answer, which would land in the middle of a measurement.
  await page.evaluate(() => { window.__perf.intervals.forEach((i) => clearInterval(i)); if (typeof staleSoon === "function") window.staleSoon = () => {}; });
  // The node heard most often: a long history table and full signal charts.
  const firstNode = await page.evaluate(async () => {
    const j = await api("/api/mesh?days=7"), cnt = (n) => n.seen.reduce((a, s) => a + (s.count || 0), 0);
    const n = j.nodes.slice().sort((a, b) => cnt(b) - cnt(a) || (a.key < b.key ? -1 : 1))[0];
    return n ? n.key : null;
  });

  // Runs fn and returns what it cost the main thread.
  async function measure(fn) {
    const m0 = await metrics(), mark = await page.evaluate(() => performance.now()), n0 = net.length;
    const r = (await fn()) || {};
    await sleep(120);   // lets the long task observer deliver
    const m1 = await metrics();
    const lt = await page.evaluate((t) => window.__perf.lt.filter((e) => e[0] + e[1] >= t).map((e) => e[1]), mark);
    const d = (k) => r1((m1[k] - m0[k]) * 1000);
    // task: all main thread work (script, layout, style, paint set-up).
    // ScriptDuration is not reported: it misses script that runs in
    // promise continuations, which is most of this app's rendering.
    return Object.assign({ layout: d("LayoutDuration"), style: d("RecalcStyleDuration"), task: d("TaskDuration"),
      long_tasks: lt.length, longest_task: r1(Math.max(0, ...lt)), blocking: r1(lt.reduce((a, v) => a + Math.max(0, v - 50), 0)),
      api: net.slice(n0) }, r);
  }

  const frameStats = (ts) => {
    const gaps = ts.slice(1).map((t, i) => t - ts[i]);
    const dur = ts.length > 1 ? ts[ts.length - 1] - ts[0] : 0;
    return { frames: ts.length, fps: dur ? r1((ts.length - 1) * 1000 / dur) : 0, p95_frame: r1(pctl(gaps, 0.95)), max_frame: r1(Math.max(0, ...gaps)) };
  };
  // Runs input (node side) while the page records frames.
  async function withFrames(input) {
    return measure(async () => {
      await page.evaluate(() => window.__perf.rec());
      await input();
      await page.evaluate(() => window.__perf.painted());
      return frameStats(await page.evaluate(() => window.__perf.stop()));
    });
  }

  const open = (v, clear) => page.evaluate(({ v, clear }) => window.__perf.task(async () => {
    if (clear) API_CACHE.clear();
    const t0 = performance.now();
    S.view = v.view; S.sel = v.sel; S.mesh = null; Object.assign(S, v.pre);
    await renderList(); await renderMain();
    const built = performance.now() - t0;
    const painted = (await window.__perf.painted()) - t0;
    return { built: Math.round(built * 10) / 10, painted: Math.round(painted * 10) / 10 };
  }), { v, clear });
  const blank = () => page.evaluate(async () => { S.view = "search"; S.sel = null; await renderList(); await renderMain(); await window.__perf.painted(); });
  const refresh = (clear) => page.evaluate((clear) => window.__perf.task(async () => {
    if (clear) API_CACHE.clear();
    const t0 = performance.now();
    await renderList(true); await renderMain(true);
    return { ms: Math.round((performance.now() - t0) * 10) / 10 };
  }), clear);
  const dom = () => page.evaluate(() => {
    const charts = [...document.querySelectorAll("#main .chartwrap")];
    const per = charts.map((w) => w.querySelectorAll("*").length);
    return { main_nodes: document.querySelectorAll("#main *").length, charts: charts.length,
      charts_drawn: charts.filter((w) => !w._stale).length, chart_nodes_max: Math.max(0, ...per),
      chart_nodes_total: per.reduce((a, b) => a + b, 0), svg: document.querySelectorAll("#main svg:not(.ico)").length,
      canvas: document.querySelectorAll("#main canvas").length };
  });
  // The app paints the charts below the fold while idle; a measurement
  // that starts before it is done would be charged for it.
  const settle = () => page.evaluate(async () => {
    const pending = () => [...document.querySelectorAll("#main .chartwrap")].some((w) => w._stale && w.getBoundingClientRect().width);
    for (let i = 0; i < 80 && pending(); i++) await new Promise((r) => setTimeout(r, 50));
    await new Promise((r) => setTimeout(r, 350));   // the delay before the idle painting starts
    for (let i = 0; i < 80 && pending(); i++) await new Promise((r) => setTimeout(r, 50));
  });
  // What a poll of the home nodes does to /api/homes: later "last
  // seen" times and other poll numbers, the same homes and batteries.
  let pollBump = 0;
  await page.route("**/api/homes", async (route) => {
    if (!pollBump) return route.continue();
    const hd = Object.assign({}, route.request().headers());
    delete hd["if-none-match"];
    const r = await route.fetch({ headers: hd }), j = await r.json();
    for (const h of j) { h.last_seen = (h.last_seen || 0) + pollBump; if (h.poll) h.poll.at = (h.poll.at || 0) + pollBump; }
    await route.fulfill({ response: r, body: JSON.stringify(j), headers: Object.assign({}, r.headers(), { etag: `"bench-${pollBump}"`, "content-encoding": "identity" }) });
  });
  // Centre and plot box of the first chart that is fully on screen.
  const chartBox = () => page.evaluate(() => {
    for (const w of document.querySelectorAll("#main .chartwrap")) {
      const g = w.querySelector("svg.chart, canvas");
      if (!g || w._stale) continue;
      const r = g.getBoundingClientRect();
      if (r.top > 60 && r.bottom < innerHeight - 10 && r.width > 200) return { x: r.left, y: r.top, w: r.width, h: r.height };
    }
    return null;
  });

  const out = { hub: BASE.replace(/\/\/.*@/, "//"), date: new Date().toISOString(), boot_ms: bootMs, runs: {}, api: [], api_first: first };

  for (const rate of RATES) {
    await cdp.send("Emulation.setCPUThrottlingRate", { rate });
    const run = (out.runs["x" + rate] = {});
    for (const v0 of VIEWS) {
      if (ONLY && !ONLY.includes(v0.name)) continue;
      const v = Object.assign({}, v0, { sel: v0.sel === "FIRST_NODE" ? (firstNode ? { key: firstNode } : { mesh: "all" }) : v0.sel });
      const res = (run[v.name] = {});
      await blank();
      if (v.prefs) await page.evaluate((p) => { for (const [k, x] of Object.entries(p)) setGraphPref(k, x); }, v.prefs);
      if (v.graph) {
        // First ever layout: no stored positions, timed until it stops.
        // Opening it later (res.open below) starts from the stored ones.
        // The server may not have this window cached yet; that wait is
        // the API section's to report, not the layout's.
        await page.evaluate((d) => fetch("/api/graph?days=" + d).then((r) => r.text()), v.prefs.days);
        await page.evaluate(() => { storeMap(GRAPH_POS_KEY, {}); if (S.graphW) S.graphW.reset(); });
        res.settle = await measure(async () => {
          const o = await open(v, true);
          const run = await page.evaluate(async () => {
            const t0 = performance.now();
            while (S.graphW && !S.graphW.settled) await new Promise((r) => requestAnimationFrame(r));
            await new Promise((r) => setTimeout(r, 120));   // lets the long task observer deliver
            // Long tasks of the layout itself, after the view was opened.
            const lt = window.__perf.lt.filter((e) => e[0] >= t0).map((e) => e[1]);
            return { ms: Math.round(performance.now() - t0 - 120), slice: Math.round(Math.max(0, ...lt)) };
          });
          return { painted: o.painted, ms: Math.round(o.painted + run.ms), slice: run.slice, ticks: await page.evaluate(() => (S.graphW ? S.graphW.ticks : 0)) };
        });
        res.graph = await page.evaluate(() => { const g = S.graphW && S.graphW.graph; return g ? { nodes: g.nodes.length, links: g.links.length, bridges: g.nodes.filter((n) => n.bridge).length } : null; });
        await blank();
      }
      if (flag("--trace")) await browser.startTracing(page, { categories: ["devtools.timeline", "disabled-by-default-devtools.timeline"] });
      // Cold: nothing in the client's API cache. Warm: every call a 304.
      res.open = await measure(() => open(v, true));
      Object.assign(res, await dom());
      if (flag("--trace")) res.trace = traceTotals(JSON.parse((await browser.stopTracing()).toString()));
      await blank();
      res.open_warm = await measure(() => open(v, false));
      await cdp.send("HeapProfiler.collectGarbage");
      res.heap_mb = r1((await metrics()).JSHeapUsedSize / 1048576);
      await settle();
      // The 15 s refresh: nothing changed (304s), then with new data.
      res.refresh_same = await measure(() => refresh(false));
      res.refresh_changed = await measure(() => refresh(true));
      await settle();
      if (v.status) {
        // Only the status answer moved: the page must update in place.
        await page.evaluate(() => { window.__perf.w0 = document.querySelector("#main .chartwrap"); window.__perf.r0 = document.querySelector("#hs-status tbody tr"); });
        pollBump = 60;
        res.refresh_status = await measure(() => refresh(false));
        pollBump = 0;
        Object.assign(res.refresh_status, await page.evaluate(() => ({
          rebuilt: document.querySelector("#main .chartwrap") !== window.__perf.w0,
          updated: document.querySelector("#hs-status tbody tr") !== window.__perf.r0 })));
        await page.evaluate(() => API_CACHE.delete("/api/homes"));
      }
      if (v.table) {
        // The windowed table: scroll through all of it, then check that it never held more than a window of rows.
        res.table = await page.evaluate(() => { const t = document.querySelector("#main table.vt"); return t ? { rows: t._vt.items.length, built: t._vt.rows.size } : null; });
        res.scroll = await withFrames(() => page.evaluate(async () => {
          const s = document.querySelector("#main .scroll");
          for (let y = 0; y < s.scrollHeight - s.clientHeight; y += 240) { s.scrollTop = y; await new Promise((r) => requestAnimationFrame(r)); }
        }));
        res.after_scroll = await dom();
        Object.assign(res.table, await page.evaluate(() => { const t = document.querySelector("#main table.vt"); return { built_end: t._vt.rows.size, last: Math.max(...t._vt.rows.keys()) + 1 }; }));
      }
      if (v.graph) {
        const b = await page.evaluate(() => { const c = document.querySelector("#main .graphwrap canvas"); if (!c) return null; const r = c.getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; });
        if (b) {
          const cx = b.x + b.w / 2, cy = b.y + b.h / 2;
          let said = null;
          res.hover = await withFrames(async () => {
            for (let i = 0; i <= 80; i++) {
              await page.mouse.move(b.x + 40 + (b.w - 80) * i / 80, cy + Math.sin(i / 6) * b.h / 4); await sleep(8);
              said = said || await page.evaluate(() => { const t = document.querySelector(".ctip"); return t && !t.hidden ? t.textContent.slice(0, 80) : null; });
            }
          });
          res.tooltip = said;
          await page.mouse.move(cx, cy);
          res.zoom = await withFrames(async () => { for (let i = 0; i < 30; i++) { await page.mouse.wheel(0, i < 20 ? -100 : 60); await sleep(16); } });
          // From a corner of the canvas, where no node is to be picked up.
          await page.mouse.move(b.x + 6, b.y + b.h - 6);
          res.pan = await withFrames(async () => {
            await page.mouse.down();
            for (let i = 1; i <= 40; i++) { await page.mouse.move(b.x + 6 + (i <= 20 ? i : 40 - i) * 8, b.y + b.h - 6 - (i <= 20 ? i : 40 - i) * 4); await sleep(16); }
            await page.mouse.up();
          });
          await page.mouse.move(2, 2);
          await page.evaluate(() => { S.graphW.view.touched = false; S.graphW.layout(); });
        }
      }
      if (v.pix) {
        // Heatmap / sparkline read-out: sweep the pointer over the first few and note what the tooltip said.
        const boxes = await page.evaluate(() => [...document.querySelectorAll("#main canvas.pix")].slice(0, 6).map((c) => { const r = c.getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; })
          .filter((b) => b.y > 0 && b.y + b.h < innerHeight));
        let said = null;
        res.pix_hover = await withFrames(async () => {
          for (const b of boxes) for (let i = 0; i <= 24; i++) {
            await page.mouse.move(b.x + 1 + (b.w - 2) * i / 24, b.y + b.h / 2);
            await sleep(6);
            said = said || await page.evaluate(() => { const t = document.querySelector(".ctip"); return t && !t.hidden ? t.textContent.slice(0, 60) : null; });
          }
        });
        res.pix_tooltip = boxes.length ? said : undefined;
        await page.mouse.move(2, 2);
      }

      if (v.interact) {
        const scroller = () => page.evaluate(() => { const s = document.querySelector("#main .scroll") || document.querySelector("#main"); s.scrollTop = 0; });
        await scroller();
        // Time until the first chart is drawn once it is scrolled into view (the Homes charts start below the fold).
        res.first_chart = await measure(() => page.evaluate(() => window.__perf.task(async () => {
          const w = document.querySelector("#main .chartwrap"), t0 = performance.now();
          if (!w) return { ms: null };
          w.scrollIntoView({ block: "center" });
          for (let i = 0; i < 30 && w._stale; i++) await new Promise((r) => requestAnimationFrame(r));
          return { ms: Math.round(((await window.__perf.painted()) - t0) * 10) / 10 };
        })));
        await settle();
        const b = await chartBox();
        if (b) {
          const cx = b.x + b.w / 2, cy = b.y + b.h / 2;
          await page.mouse.move(b.x + 60, cy);
          res.hover = await withFrames(async () => { for (let i = 0; i <= 80; i++) { await page.mouse.move(b.x + 60 + (b.w - 80) * i / 80, cy + (i % 5) * 4); await sleep(8); } });
          res.tooltip = await page.evaluate(() => { const t = document.querySelector(".ctip"); return t && !t.hidden ? t.textContent.slice(0, 80) : null; });
          await page.mouse.move(cx, cy);
          res.zoom = await withFrames(async () => { for (let i = 0; i < 30; i++) { await page.mouse.wheel(0, i < 20 ? -100 : 60); await sleep(16); } });
          res.pan = await withFrames(async () => {
            await page.mouse.down();
            for (let i = 1; i <= 40; i++) { await page.mouse.move(cx + (i <= 20 ? i : 40 - i) * 8, cy); await sleep(16); }
            await page.mouse.up();
          });
          res.zoom_reset = await measure(() => page.evaluate(() => window.__perf.task(async () => { const t0 = performance.now(); setZoom(null); return { ms: Math.round(((await window.__perf.painted()) - t0) * 10) / 10 }; })));
        }
        res.legend = await measure(() => page.evaluate(() => window.__perf.task(async () => {
          const b = [...document.querySelectorAll("#main .legend .lg")].find((x) => !x.disabled && x.getBoundingClientRect().top > 0);
          if (!b) return { ms: null };
          const t0 = performance.now(); b.click(); const t1 = performance.now();
          const ms = (await window.__perf.painted()) - t0;
          b.click(); await window.__perf.painted();
          return { ms: Math.round(ms * 10) / 10, handler: Math.round((t1 - t0) * 10) / 10 };
        })));
        const scrollDown = () => page.evaluate(async () => {
          const s = document.querySelector("#main .scroll") || document.querySelector("#main");
          s.scrollTop = 0;
          for (let y = 0; y < s.scrollHeight - s.clientHeight; y += 240) { s.scrollTop = y; await new Promise((r) => requestAnimationFrame(r)); }
        });
        // Scroll the whole page down, 240 px per frame, once the idle
        // painting is done (a page that was open for a second or two).
        await settle();
        if (flag("--trace")) await browser.startTracing(page, { categories: ["devtools.timeline", "disabled-by-default-devtools.timeline"] });
        res.scroll = await withFrames(scrollDown);
        if (flag("--trace")) res.scroll_trace = traceTotals(JSON.parse((await browser.stopTracing()).toString()));
        Object.assign(res, { after_scroll: await dom() });
        // And straight after opening the page: the charts are painted as they come into view.
        await blank(); await open(v, false);
        res.scroll_cold = await withFrames(scrollDown);
      }
    }
    // Window switch on the Homes page: 3 d -> 7 d -> 1 d.
    if (!ONLY || ONLY.includes("homes-3d")) {
      await blank(); await open(VIEWS.find((x) => x.name === "homes-3d"), false);
      run.window_switch = {};
      for (const d of [7, 1, 30, 3]) {
        run.window_switch["to_" + d + "d"] = await measure(() => page.evaluate((d) => window.__perf.task(async () => {
          const t0 = performance.now(); S.homeDays = d; await renderMain();
          return { painted: Math.round(((await window.__perf.painted()) - t0) * 10) / 10 };
        }), d));
      }
    }
  }
  await cdp.send("Emulation.setCPUThrottlingRate", { rate: 1 });

  if (flag("--profile")) {
    const v0 = VIEWS.find((x) => x.name === opt("--profile", "homes-3d"));
    const v = Object.assign({}, v0, { sel: v0.sel === "FIRST_NODE" ? { key: firstNode } : v0.sel });
    await cdp.send("Profiler.enable"); await cdp.send("Profiler.setSamplingInterval", { interval: 200 });
    await blank(); await cdp.send("Profiler.start");
    await open(v, true);
    for (let i = 0; i < 3; i++) { await refresh(true); await refresh(false); }
    const b = await chartBox();
    if (b) {
      await page.mouse.move(b.x + b.w / 2, b.y + b.h / 2);
      for (let i = 0; i < 30; i++) { await page.mouse.wheel(0, i < 20 ? -100 : 60); await sleep(16); }
      for (let i = 0; i <= 80; i++) { await page.mouse.move(b.x + 60 + (b.w - 80) * i / 80, b.y + b.h / 2); await sleep(8); }
    }
    const { profile } = await cdp.send("Profiler.stop");
    out.profile = hotFunctions(profile);
  }

  if (!flag("--no-api")) {
    // Cold: a query the server's response cache has not seen. Warm: the
    // same request again. Gzip sizes as sent, plain size after decoding.
    let n = 0;
    for (const p of API) {
      const one = async (url) => {
        const t = Date.now(), r = await ctx.request.get(BASE + url, { headers: { "Accept-Encoding": "gzip" } });
        const body = await r.body(), ms = Date.now() - t;
        return { ms, status: r.status(), wire: +(r.headers()["content-length"] || 0), plain: body.length, server: r.headers()["server-timing"] || "" };
      };
      const bust = p.startsWith("/api/") ? p + (p.includes("?") ? "&" : "?") + "_bench=" + Date.now() + (n++) : p;
      const cold = await one(bust), warm = await one(bust);
      out.api.push({ path: p, cold_ms: cold.ms, warm_ms: warm.ms, wire_kb: r1(cold.wire / 1024), plain_kb: r1(cold.plain / 1024), status: cold.status, server: cold.server, server_warm: warm.server });
    }
  }
  await browser.close();
  out.errors = errors;

  report(out);
  if (opt("--out", "")) fs.writeFileSync(opt("--out", ""), JSON.stringify(out, null, 1));
  if (errors.length) { console.error("page errors:", errors.slice(0, 5)); process.exitCode = 1; }
  if (flag("--check") && check(out)) process.exitCode = 1;
}

// Sums complete-event durations of a trace by name (main thread work
// plus raster tasks), in ms.
function traceTotals(trace) {
  const want = ["Paint", "PrePaint", "Layerize", "Commit", "RasterTask", "Layout", "UpdateLayoutTree", "FunctionCall", "ParseHTML", "GPUTask"];
  const t = {};
  for (const e of trace.traceEvents || []) if (e.ph === "X" && want.includes(e.name)) t[e.name] = (t[e.name] || 0) + e.dur / 1000;
  for (const k of Object.keys(t)) t[k] = r1(t[k]);
  return t;
}

// Self time per function from a CPU profile, top 15.
function hotFunctions(profile) {
  const self = new Map(), byId = new Map(profile.nodes.map((n) => [n.id, n]));
  const dts = profile.timeDeltas || [];
  profile.samples.forEach((id, i) => {
    const n = byId.get(id), f = n.callFrame;
    const key = `${f.functionName || "(anonymous)"} ${f.url.split("/").pop()}:${f.lineNumber + 1}`;
    self.set(key, (self.get(key) || 0) + (dts[i] || 0) / 1000);
  });
  return [...self.entries()].filter(([k]) => !/^\((idle|program)\)/.test(k)).sort((a, b) => b[1] - a[1]).slice(0, 15).map(([k, v]) => [k, r1(v)]);
}

function report(out) {
  const pad = (s, n) => String(s).padEnd(n), num = (v, n = 8) => String(v ?? "-").padStart(n);
  console.log(`hub ${out.hub}  ${out.date}  boot ${out.boot_ms} ms`);
  for (const [rate, run] of Object.entries(out.runs)) {
    console.log(`\n== CPU ${rate} ==`);
    console.log(pad("view", 13) + ["built", "painted", "warm", "cpu", "layout", "style", "long", "longest", "heapMB", "nodes", "charts", "n/chart", "refr=", "refr!"].map((h) => h.padStart(8)).join(""));
    for (const [name, r] of Object.entries(run)) {
      if (!r.open) continue;
      console.log(pad(name, 13) + [r.open.built, r.open.painted, r.open_warm.painted, r.open.task, r.open.layout, r.open.style, r.open.long_tasks,
        r.open.longest_task, r.heap_mb, r.main_nodes, `${r.charts_drawn}/${r.charts}`, r.chart_nodes_max, r.refresh_same.task, r.refresh_changed.task].map((v) => num(v)).join(""));
    }
    for (const [name, r] of Object.entries(run)) {
      if (!r.hover && !r.legend && !r.scroll && !r.pix_hover) continue;
      console.log(`  ${name} interaction:`);
      for (const k of ["hover", "zoom", "pan", "scroll", "scroll_cold", "pix_hover"]) if (r[k]) console.log(`    ${pad(k, 12)} fps ${num(r[k].fps, 5)}  p95 frame ${num(r[k].p95_frame, 6)}  max ${num(r[k].max_frame, 6)}  cpu ${num(r[k].task, 7)}  layout+style ${num(r1(r[k].layout + r[k].style), 6)}  long tasks ${r[k].long_tasks}`);
      if (r.legend) console.log(`    legend  ${r.legend.ms} ms to paint (handler ${r.legend.handler} ms)`);
      if (r.zoom_reset) console.log(`    zoom reset ${r.zoom_reset.ms} ms`);
      if (r.first_chart) console.log(`    first chart drawn ${r.first_chart.ms} ms after scrolling to it`);
      if (r.after_scroll) console.log(`    after scroll: ${r.after_scroll.main_nodes} nodes, ${r.after_scroll.charts_drawn}/${r.after_scroll.charts} charts drawn, max ${r.after_scroll.chart_nodes_max} nodes in a chart`);
      if (r.tooltip !== undefined) console.log(`    tooltip: ${r.tooltip ? JSON.stringify(r.tooltip) : "(native title only)"}`);
      if (r.pix_tooltip !== undefined) console.log(`    heatmap / sparkline tooltip: ${r.pix_tooltip ? JSON.stringify(r.pix_tooltip) : "(none)"}`);
      if (r.settle) console.log(`    graph: ${r.graph ? `${r.graph.nodes} nodes, ${r.graph.links} links, ${r.graph.bridges} bridges; ` : ""}first layout painted ${r.settle.painted} ms, settled ${r.settle.ms} ms (${r.settle.ticks} ticks), longest layout task ${r.settle.slice} ms`);
      if (r.table) console.log(`    table: ${r.table.rows} rows, ${r.table.built} built at the top, ${r.table.built_end} at the end (up to row ${r.table.last})`);
      if (r.refresh_status) console.log(`    status-only refresh: ${r.refresh_status.task} ms main thread, page ${r.refresh_status.rebuilt ? "REBUILT" : "kept"}, status rows ${r.refresh_status.updated ? "updated" : "NOT updated"}`);
    }
    if (run.window_switch) console.log("  window switch (painted ms / cpu ms): " + Object.entries(run.window_switch).map(([k, v]) => `${k} ${v.painted}/${v.task}`).join("  "));
    for (const [name, r] of Object.entries(run)) for (const k of ["trace", "scroll_trace"]) if (r[k]) console.log(`  ${k.replace("_", " ")} ${name}: ` + Object.entries(r[k]).map(([k, v]) => `${k} ${v}`).join(", "));
  }
  if (out.profile) { console.log("\nhot functions (self ms):"); for (const [k, v] of out.profile) console.log(`  ${num(v, 7)}  ${k}`); }
  if (out.api_first && out.api_first.length) {
    console.log("\nwarmed rollups, first request" + " ".repeat(11) + "ms");
    for (const a of out.api_first) console.log(pad(a.path, 36) + num(a.ms, 7) + "  " + a.server);
  }
  if (out.api.length) {
    console.log("\nAPI" + " ".repeat(34) + "cold ms warm ms wire kB plain kB");
    for (const a of out.api) console.log(pad(a.path, 36) + num(a.cold_ms, 7) + num(a.warm_ms, 8) + num(a.wire_kb, 8) + num(a.plain_kb, 9) + (a.server ? "  " + a.server : ""));
  }
}

// Returns true when a budget is exceeded; prints each miss.
function check(out) {
  let bad = false;
  const miss = (rate, what, got, max) => {
    if (max === undefined || got === null || got === undefined || got <= max) return;
    bad = true; console.error(`BUDGET ${rate} ${what}: ${got} > ${max}`);
  };
  for (const [rate, run] of Object.entries(out.runs)) {
    const b = BUDGETS[rate];
    if (!b) continue;
    for (const [name, r] of Object.entries(run)) {
      if (name === "window_switch") { for (const [k, v] of Object.entries(r)) miss(rate, `window switch ${k}`, v.painted, b.window_switch); continue; }
      miss(rate, `${name} open (warm) painted`, r.open_warm.painted, b.open_warm);
      miss(rate, `${name} refresh, nothing new (main thread ms)`, r.refresh_same.task, b.refresh_same);
      miss(rate, `${name} refresh, new data (main thread ms)`, r.refresh_changed.task, b.refresh_changed);
      miss(rate, `${name} DOM nodes in one chart`, (r.after_scroll || r).chart_nodes_max, b.chart_nodes);
      miss(rate, `${name} DOM nodes`, Math.max(r.main_nodes, (r.after_scroll || r).main_nodes), b.view_nodes);
      if (name === "nodes") miss(rate, "nodes open (cold) painted", r.open.painted, b.nodes_open);
      if (r.settle) {
        miss(rate, "graph open (cold) painted", r.open.painted, b.graph_open);
        miss(rate, "graph first layout painted", r.settle.painted, b.graph_open);
        miss(rate, "graph first layout settled", r.settle.ms, b.graph_settle);
        miss(rate, "graph longest task while laying out", r.settle.slice, b.graph_slice);
      }
      for (const k of ["hover", "zoom", "pan", "scroll", "scroll_cold"]) if (r[k]) miss(rate, `${name} ${k} p95 frame`, r[k].p95_frame, b[k + "_p95_frame"]);
      if (r.scroll && b.scroll_fps && r.scroll.fps < b.scroll_fps) { bad = true; console.error(`BUDGET ${rate} ${name} scroll: ${r.scroll.fps} fps < ${b.scroll_fps}`); }
      if (r.svg) { bad = true; console.error(`BUDGET ${rate} ${name}: ${r.svg} chart(s) still drawn as SVG`); }
      if (r.pix_tooltip === null) { bad = true; console.error(`BUDGET ${rate} ${name}: hovering a heatmap / sparkline showed no read-out`); }
      if (r.refresh_status) {
        miss(rate, `${name} refresh, status only (main thread ms)`, r.refresh_status.task, b.refresh_status);
        if (r.refresh_status.rebuilt || !r.refresh_status.updated) { bad = true; console.error(`BUDGET ${rate} ${name}: a status-only change ${r.refresh_status.rebuilt ? "rebuilt the page" : "did not reach the status table"}`); }
      }
      if (r.legend) miss(rate, `${name} legend toggle`, r.legend.ms, b.legend);
      if (r.zoom_reset) miss(rate, `${name} zoom reset`, r.zoom_reset.ms, b.zoom_reset);
      if (r.first_chart) miss(rate, `${name} first chart after scrolling to it`, r.first_chart.ms, b.first_chart);
      if (r.tooltip === null) { bad = true; console.error(`BUDGET ${rate} ${name}: hovering a chart showed no read-out`); }
    }
  }
  for (const a of out.api_first || []) {
    miss("api", `${a.path} first request`, a.ms, BUDGETS.api_warm);
    if (/desc=miss/.test(a.server)) { bad = true; console.error(`BUDGET api ${a.path}: the first request had to wait for the rollup (not warmed)`); }
  }
  for (const a of out.api) {
    if (!a.path.startsWith("/api/")) continue;
    miss("api", `${a.path} cold`, a.cold_ms, BUDGETS.api_cold);
    // Round trip minus the handler time the server reports: what the
    // transport adds (headers and body sent as two delayed packets, ...).
    const app = /dur=([\d.]+)/.exec(a.server_warm || "");
    if (a.plain_kb < 4) miss("api", `${a.path} transport overhead (small answer)`, Math.round(a.warm_ms - (app ? +app[1] : 0)), BUDGETS.api_small);
  }
  if (!bad) console.log("\nall budgets met");
  return bad;
}

main().catch((e) => { console.error(e); process.exit(1); });
