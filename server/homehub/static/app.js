// Home hub web UI. Plain DOM, no framework. Every message text, name and
// node reply is put on the page with textContent, never innerHTML, since
// it comes from the mesh.
"use strict";

const S = { view: "chan", sel: null, csrf: "", nodes: [], icons: {}, timer: null };
const $ = (id) => document.getElementById(id);

function el(tag, attrs, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (k === "class") e.className = v;
    else if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== null && v !== false) e.setAttribute(k, v === true ? "" : v);
  }
  for (const k of kids.flat()) if (k !== null && k !== undefined) e.append(k.nodeType ? k : String(k));
  return e;
}

// 16x16 1-bit icon from tools/icons/pixel_icons.json (SVG run paths).
function icon(name, color) {
  const d = S.icons[name];
  const ns = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(ns, "svg");
  svg.setAttribute("width", "16"); svg.setAttribute("height", "16");
  svg.setAttribute("viewBox", "0 0 16 16"); svg.setAttribute("shape-rendering", "crispEdges");
  svg.setAttribute("aria-hidden", "true"); svg.classList.add("ico");
  if (d) {
    const p = document.createElementNS(ns, "path");
    p.setAttribute("d", d); p.setAttribute("fill", color || "currentColor");
    svg.append(p);
  }
  return svg;
}
function paintIcons(root) {
  root.querySelectorAll("span[data-icon]").forEach((s) => s.replaceWith(icon(s.dataset.icon)));
}

// Global home node filter (header chips). S.homes is null for every home
// node, else the names of the selected ones. It is remembered in
// localStorage and sent as ?homes= on every API read; the server keeps
// only what those home nodes heard (see parse_homes in homehub.py).
const HOMES_KEY = "homehub.homes";
function loadHomes() {
  try { const v = JSON.parse(localStorage.getItem(HOMES_KEY) || "null"); return Array.isArray(v) && v.length ? v : null; }
  catch (e) { return null; }
}
S.homes = loadHomes();
const allHomes = () => (S.nodes || []).map((n) => n.name);
const homeShown = (name) => !S.homes || S.homes.includes(name);
// Drops names no longer configured; a selection of none or all is "all".
function setHomes(list) {
  const names = allHomes();
  const sel = list ? names.filter((n) => list.includes(n)) : null;
  S.homes = sel && sel.length && sel.length < names.length ? sel : null;
  try { localStorage.setItem(HOMES_KEY, JSON.stringify(S.homes)); } catch (e) { /* private mode */ }
}
// Colour of a home node, fixed by its position in homehub.ini so it is
// the same on every page and under every filter. Accent presets of
// lua/ezui/theme.lua minus Mint, which stays "heard by every home node".
const HOME_COLORS = ["#FFB454", "#82C8FF", "#E7A3F7", "#C2E870", "#ABA6FF", "#FF7A6B", "#D3E1E8"];
function homeColor(name) {
  const i = allHomes().indexOf(name);
  return HOME_COLORS[(i < 0 ? 0 : i) % HOME_COLORS.length];
}
function swatch(color) { const sw = el("span", { class: "sw" }); sw.style.background = color; return sw; }

function renderHomeFilter() {
  const bar = $("homes");
  if (!bar) return;
  const names = allHomes();
  bar.hidden = names.length < 2;
  const chip = (label, on, click, color) => el("button", { class: "hchip" + (on ? " on" : ""), "aria-pressed": on ? "true" : "false",
    onclick: click }, color ? swatch(color) : null, label);
  bar.replaceChildren(el("span", { class: "meta" }, "Homes"),
    chip("All", !S.homes, () => applyHomes(null)),
    ...names.map((n) => chip(n, homeShown(n), () => {
      const cur = S.homes || names;
      applyHomes(cur.includes(n) ? cur.filter((x) => x !== n) : cur.concat([n]));
    }, homeColor(n))));
}
function applyHomes(list) {
  setHomes(list);
  S.mesh = null;
  renderHomeFilter();
  renderList().then(renderMain);
}

// Last body and ETag per GET path. The server answers 304 when the body
// would be the same, so a refresh with nothing new moves no data, and
// S.apiChanges (bumped on every new body) tells the refresh loop that
// there is nothing to redraw. API responses are no-store, so the browser
// cache never holds them; this map lives only as long as the page.
const API_CACHE = new Map();
const API_CACHE_MAX = 40;
S.apiChanges = 0;
// probe: only ask whether the answer changed. Resolves to false after a
// 304; after a 200 the new body is kept and handed to the next api()
// call for the path without another request, and it resolves to true.
// S.deps collects the GET paths a view is built from (see refreshDue).
async function api(path, opts) {
  const o = Object.assign({ headers: {} }, opts || {});
  if (o.method !== "POST" && S.homes && path.startsWith("/api/") && !o.probe)
    path += (path.includes("?") ? "&" : "?") + "homes=" + encodeURIComponent(S.homes.join(","));
  if (o.method === "POST") { o.headers["X-CSRF"] = S.csrf; o.headers["Content-Type"] = "application/json"; }
  const get = o.method !== "POST" && path.startsWith("/api/");
  const old = get ? API_CACHE.get(path) : null;
  if (get && S.deps) S.deps.add(path);
  if (old && !o.probe && Date.now() - old.fresh < 10000) { old.fresh = 0; return JSON.parse(old.text); }
  if (old) o.headers["If-None-Match"] = old.etag;
  const probe = o.probe; delete o.probe;
  const r = await fetch(path, o);
  if (r.status === 401 && path.startsWith("/api/")) { location.href = "/login"; throw new Error("login"); }
  // The server answered from an expired cache entry and is recomputing it.
  if (r.headers.get("X-Stale")) staleSoon();
  if (r.status === 304 && old) return probe ? false : JSON.parse(old.text);   // a fresh copy: callers sort and reverse in place
  const text = await r.text();
  let j;
  try { j = JSON.parse(text); } catch (e) { j = {}; }
  if (!r.ok) { const e = new Error(j.error || ("error " + r.status)); e.status = r.status; e.body = j; throw e; }
  S.apiChanges++;
  const etag = r.headers.get("ETag");
  if (get && etag) {
    API_CACHE.delete(path);
    API_CACHE.set(path, { etag, text, fresh: probe ? Date.now() : 0 });
    if (API_CACHE.size > API_CACHE_MAX) API_CACHE.delete(API_CACHE.keys().next().value);
  }
  return probe ? true : j;
}

// A periodic refresh first asks the server whether any of the API
// answers the element was built from (live._deps) changed, with
// conditional requests that mostly come back as bodiless 304s. False
// when none did and the last redraw is under a minute old: the view is
// then left alone instead of being rebuilt and thrown away.
//
// A view can also take a new answer without a rebuild (live._soft, set
// by its render function on the element it builds into):
//   paths  { "/api/x": (answer) => true when it updated the page in
//            place, false when the answer needs a rebuild }
//   tick   () => moves the relative times ("5m ago") on, once a minute,
//            in place of the rebuild other views get for that
// The Homes page uses it: its status answer changes with every poll of
// the home nodes, which rebuilt the whole page and its charts once a
// minute to change a few words in one table.
async function refreshDue(live) {
  if (!live._deps) return true;
  const soft = live._soft, old = Date.now() - (live._drawn || 0) >= REDRAW_MAX_AGE;
  if (old && !soft) return true;
  // Built from data the list fetched (the Nodes table): once a minute is enough.
  if (!live._deps.size) return false;
  try {
    const paths = [...live._deps];
    const changed = await Promise.all(paths.map((p) => api(p, { probe: true })));
    let done = false;
    for (let i = 0; i < paths.length; i++) {
      if (!changed[i]) continue;
      const fn = soft && soft.paths[paths[i].split("?")[0]], kept = API_CACHE.get(paths[i]);
      if (!fn || !kept || !fn(JSON.parse(kept.text))) return true;
      done = true;
    }
    if (old) { if (!done && soft.tick) soft.tick(); live._drawn = Date.now(); }
    return false;
  } catch (e) { return true; }
}

function when(t) {
  if (!t) return "";
  const d = new Date(t * 1000), now = new Date();
  const hm = d.toTimeString().slice(0, 5);
  return d.toDateString() === now.toDateString() ? hm : d.toISOString().slice(0, 10) + " " + hm;
}

// Region scope tag of a packet (src/home/scope_tag.h): a region name,
// "none" (unscoped flood / direct) or "unknown" (transport code that no
// region the home node knows produces). null = not tagged (older
// firmware or a node-table pull).
const SCOPE_CLASS = (sc) => (sc === null || sc === undefined ? "untagged" : sc === "none" || sc === "unknown" ? sc : "scoped");
function scopeText(sc, route, tcode) {
  if (sc === null || sc === undefined) return "-";
  const r = route === "direct" || route === "transport_direct" ? " direct" : "";
  if (sc === "none") return "unscoped" + r;
  if (sc === "unknown") return `? ${(tcode || 0).toString(16).padStart(4, "0")}${r}`;
  return sc + r;
}
function scopeEl(tag, sc, route, tcode) {
  const c = SCOPE_CLASS(sc);
  return el(tag, { class: c === "scoped" ? "acc" : c === "unknown" ? "amber" : "meta",
    title: sc === null || sc === undefined ? "not tagged" : `${route || "?"}, transport code ${tcode || 0}` }, scopeText(sc, route, tcode));
}
const SCOPE_FILTERS = [["all", "any scope"], ["scoped", "scoped (known region)"], ["unknown", "scoped (unknown)"],
  ["none", "unscoped"], ["untagged", "not tagged"]];
function scopeFilter(onchange) {
  return el("select", { "aria-label": "Scope filter", onchange: (e) => { S.scopeF = e.target.value; onchange(); } },
    SCOPE_FILTERS.map(([v, l]) => el("option", { value: v, selected: (S.scopeF || "all") === v }, l)));
}
// True when any observer's last scope of node n passes the filter.
const scopeMatch = (sides) => (S.scopeF || "all") === "all" || sides.some((s) => s && SCOPE_CLASS(s.scope) === S.scopeF);

// Which home nodes heard a message, each with its own signal.
function seenText(m) {
  const seen = m.seen || [];
  return el("span", { class: "chips" }, seen.map((s) => el("span", { class: "chip" },
    (s.rssi === null || s.rssi === undefined ? s.node : `${s.node} ${s.rssi}dBm ${(+s.snr).toFixed(1)}dB ${s.hops}h`) +
    (s.scope ? ` ${scopeText(s.scope, s.route, s.tcode)}` : ""))));
}

// Re-sent channel messages arrive folded (homehub.fold_messages): one row
// with `copies`, every transmission oldest first. The "sent Nx" badge
// toggles a list of them with their time and per-home signal.
function copiesBadge(m, list) {
  if (!m.copies || m.copies.length < 2) return null;
  return el("button", { class: "chip tag", type: "button", "aria-expanded": "false",
    title: "Show each transmission",
    onclick: (e) => { const l = list(); l.hidden = !l.hidden; e.currentTarget.setAttribute("aria-expanded", String(!l.hidden)); } },
  `sent ${m.copies.length}x`);
}
function copiesList(m) {
  if (!m.copies || m.copies.length < 2) return null;
  return el("div", { class: "copies meta", hidden: true }, m.copies.map((c, i) =>
    el("div", {}, `#${i + 1} ${when(c.ts || c.received)} `, seenText(c))));
}

const ROLES = { 0: "?", 1: "client", 2: "repeater", 3: "room", 4: "sensor", 5: "gateway" };
const dbm = (v) => (v === null || v === undefined ? "-" : `${v}dBm`);
const db = (v) => (v === null || v === undefined ? "-" : `${(Math.round(v * 10) / 10 || 0).toFixed(1)}dB`);
function ago(t) {
  if (!t) return "-";
  const s = Math.max(0, Date.now() / 1000 - t);
  if (s < 90) return Math.round(s) + "s ago";
  if (s < 5400) return Math.round(s / 60) + "m ago";
  if (s < 172800) return Math.round(s / 3600) + "h ago";
  return Math.round(s / 86400) + "d ago";
}
// Path hashes as "a1>b2>c3" (per-hop hash size from the packet).
function pathText(p, size) {
  if (!p) return "direct";
  const w = 2 * (size || 1), hops = [];
  for (let i = 0; i < p.length; i += w) hops.push(p.slice(i, i + w));
  return hops.join(">");
}
// "A", "B" or "A+B": short form of which observers heard a node.
function heardBy(n) { return n.seen.map((s) => s.observer).join(" + ") || "-"; }

// ---------------------------------------------------------------- lists


// Refreshes build into a detached element and swap it in at the end, so
// the page never shows an empty list or main view while waiting for the
// server, and scroll positions survive a refresh. A timeline that was
// scrolled to the bottom (or is shown for the first time) stays pinned to
// the newest message.
function swapIn(live, built) {
  const scrolls = [...live.querySelectorAll(".scroll,.timeline")].map((n) => ({
    cls: n.className, top: n.scrollTop, bottom: n.scrollHeight - n.scrollTop - n.clientHeight < 8,
  }));
  const liveTop = live.scrollTop;
  // A table filter being typed in (.vfind) keeps the focus and the caret.
  const af = document.activeElement, find = af && af.classList.contains("vfind") && live.contains(af) ? af : null;
  live._drawn = Date.now();
  dropCharts(live);
  live.replaceChildren(...built.childNodes);
  live.scrollTop = liveTop;
  const nf = find && live.querySelector(".vfind");
  if (nf) {
    if (nf.value !== find.value) { nf.value = find.value; nf.dispatchEvent(new Event("input")); }
    nf.focus(); nf.setSelectionRange(find.selectionStart, find.selectionEnd);
  }
  const now = [...live.querySelectorAll(".scroll,.timeline")];
  now.forEach((n, i) => {
    const old = scrolls[i];
    const pinBottom = n.classList.contains("timeline") && (!old || old.cls !== n.className || old.bottom);
    if (pinBottom) n.scrollTop = n.scrollHeight;
    else if (old && old.cls === n.className) n.scrollTop = old.top;
  });
  // Windowed tables were built for the top of the page; show the rows
  // of the restored scroll position before the first paint.
  for (const t of live.querySelectorAll("table.vt")) t._vt.sync(true);
  drawVisibleCharts(live);
  prepaintSoon();
}

// Draws the not yet drawn charts under root that are on screen (or
// within chartIO's margin), right after they were put on the page, so
// the first frame already shows them; chartIO draws the rest on scroll.
function drawVisibleCharts(root) {
  const vh = window.innerHeight, todo = [];
  for (const w of root.querySelectorAll(".chartwrap")) {
    if (!w._stale) continue;
    const r = w.getBoundingClientRect();
    if (r.bottom >= -200 && r.top <= vh + 200 && r.width) todo.push([w, chartW(w)]);
  }
  for (const [w, W] of todo) drawChart(w, W);
}

// Stops watching the charts under root, which is leaving the page (the
// observers would otherwise keep every replaced chart alive).
function dropCharts(root) {
  if ((HOVER.wrap && root.contains(HOVER.wrap)) || (HOVER.cv && root.contains(HOVER.cv))) hoverOff();
  for (const w of root.querySelectorAll(".chartwrap")) {
    if (chartRO) chartRO.unobserve(w);
    if (chartIO) chartIO.unobserve(w);
  }
}

// refresh: a periodic refresh, which leaves the page alone when no API
// call returned anything new, unless the last redraw is a minute old
// (relative times such as "5m ago" still move on).
const REDRAW_MAX_AGE = 60000;
function unchanged(live, mark) { return S.apiChanges === mark && Date.now() - (live._drawn || 0) < REDRAW_MAX_AGE; }

async function renderList(refresh) {
  const live = $("list"), list = document.createElement("div"), mark = S.apiChanges;
  if (refresh === true && !(await refreshDue(live))) return;
  const deps = (S.deps = new Set());
  let ok = false;
  try { await buildList(list); ok = true; } finally {
    if (S.deps === deps) S.deps = null;
    if (!(refresh === true && ok && unchanged(live, mark))) { swapIn(live, list); live._deps = ok ? deps : null; } else dropCharts(list);
  }
}

async function buildList(list) {
  document.querySelectorAll(".tab").forEach((t) => t.setAttribute("aria-selected", t.dataset.view === S.view));
  if (S.view === "chan") {
    const rows = await api("/api/channels");
    list.append(el("div", { class: "section" }, "CHANNELS"));
    if (!rows.length) list.append(el("div", { class: "empty small" }, "No channel messages yet."));
    for (const r of rows) list.append(rowBtn({ channel: r.channel }, r.channel, `${r.n} msg ${when(r.last)}`));
    list.append(el("div", { class: "section" }, "FILTER"));
    list.append(rowBtn({ spam: "rules" }, "Hidden messages", "sender and text rules"));
  } else if (S.view === "dm") {
    const rows = await api("/api/dms");
    list.append(el("div", { class: "section" }, "DIRECT MESSAGES"));
    if (!rows.length) list.append(el("div", { class: "empty small" }, "No DMs yet."));
    let lastIdent = null;
    for (const r of rows.sort((a, b) => a.ident.localeCompare(b.ident))) {
      if (r.ident !== lastIdent) { list.append(el("div", { class: "meta", style: null }, "to " + r.ident)); lastIdent = r.ident; }
      list.append(rowBtn({ ident: r.ident, peer: r.peer_key }, r.peer || r.peer_key, `${r.peer_key} | ${r.n} msg ${when(r.last)}`));
    }
  } else if (S.view === "mesh") {
    const j = await api("/api/mesh?days=" + (S.days || 7)); S.mesh = j;
    list.append(el("div", { class: "section" }, "HEARD NODES"));
    list.append(rowBtn({ mesh: "all" }, "All nodes", `${j.nodes.length} in ${S.days || 7} days`));
    list.append(rowBtn({ mesh: "overlap" }, "Overlap", `heard by k of ${j.observers.length} homes, only heard here`));
    list.append(rowBtn({ mesh: "map" }, "Map", `${j.nodes.filter((n) => n.lat !== null).length} with a location`));
    list.append(rowBtn({ mesh: "graph" }, "Graph", "who relays for whom, bridges"));
    list.append(el("div", { class: "section" }, "BY LAST HEARD"));
    if (!j.nodes.length) list.append(el("div", { class: "empty small" }, "No nodes yet. Turn on `log nodes on` on a home node."));
    for (const n of j.nodes) list.append(rowBtn({ key: n.key }, n.name || n.key.slice(0, 12),
      `${ROLES[n.role] || "?"} | ${heardBy(n)} | best ${dbm(n.best_rssi)} | ${ago(n.last_seen)}`));
  } else if (S.view === "nodes") {
    // Section links of the one combined page; the homes come from the
    // header filter, not from this list.
    list.append(el("div", { class: "section" }, "HOME NODES"));
    for (const [id, label, meta] of HOME_SECTIONS) list.append(el("button", { class: "row",
      onclick: () => { document.body.classList.remove("nav-open"); const t = document.getElementById(id);
        if (t) t.scrollIntoView({ behavior: "smooth" }); else S.homeScroll = id; } },
    label, el("span", { class: "meta" }, meta)));
  } else if (S.view === "stats") {
    await renderStatsList(list);
  } else if (S.view === "cov") {
    const j = await api("/api/coverage"); S.cov = j;
    list.append(el("div", { class: "section" }, "COVERAGE LOGS"));
    if (!j.logs.length) list.append(el("div", { class: "empty small" }, "No logs yet. Upload one from a T-Deck (see README, Coverage logs)."));
    else list.append(rowBtn({ cov: "*" }, "All logs", `${j.logs.reduce((a, l) => a + l.rows, 0)} rows in ${j.logs.length} logs`));
    for (const l of j.logs) list.append(rowBtn({ cov: l.name }, l.name,
      `${l.target_name || "?"} | ${l.rows} rows | ${l.ok} ok ${l.lost} lost | ${when(l.uploaded_at)}`));
  } else if (S.view === "settings") {
    list.append(el("div", { class: "section" }, "SETTINGS"));
    list.append(rowBtn({ settings: "alerts" }, "Discord alerts", "alert types, test, recent alerts"));
  } else {
    list.append(el("div", { class: "section" }, "SEARCH"));
    const inp = el("input", { id: "q", type: "search", placeholder: "text or sender", "aria-label": "Search", style: null });
    inp.style.width = "100%";
    const mine = el("input", { id: "mine", type: "checkbox" });
    const go = () => { S.sel = { q: inp.value, mine: mine.checked }; renderMain(); };
    inp.addEventListener("keydown", (e) => { if (e.key === "Enter") go(); });
    mine.addEventListener("change", go);
    list.append(inp, el("label", { class: "meta check" }, mine, " Mentions of me"),
      el("div", { class: "meta" }, "Enter to search all stored messages. Mentions of me: @[Name] of "
        + ((S.myNames || []).join(", ") || "no names") + "."));
  }
  markCurrent();
}

function rowBtn(sel, label, meta) {
  return el("button", { class: "row", "data-sel": JSON.stringify(sel),
    onclick: () => { S.sel = sel; document.body.classList.remove("nav-open"); markCurrent(); renderMain(); } },
  label, el("span", { class: "meta" }, meta));
}
function markCurrent() {
  const cur = JSON.stringify(S.sel);
  document.querySelectorAll("#list .row").forEach((r) => r.setAttribute("aria-current", r.dataset.sel === cur));
}

// ---------------------------------------------------------------- mentions

// MeshCore mentions are `@[Name]`; same rules as lua/util/mentions.lua
// and homehub.parse_mentions: the name ends at the first "]", is trimmed,
// non-empty and at most 48 bytes; an unclosed or nested "@[" is text.
function parseMentions(text) {
  const out = [];
  if (typeof text !== "string") return out;
  let pos = 0;
  for (;;) {
    const s = text.indexOf("@[", pos);
    if (s < 0) break;
    const close = text.indexOf("]", s + 2);
    if (close < 0) break;
    const raw = text.slice(s + 2, close), nested = raw.indexOf("@["), name = raw.trim();
    if (nested >= 0) pos = s + 2 + nested;
    else if (name && new TextEncoder().encode(raw).length <= 48) { out.push({ name, s, e: close + 1 }); pos = close + 1; }
    else pos = s + 2;
  }
  return out;
}

// Message text as DOM: plain runs as text nodes, each mention as a
// button "@Name" (accent; stronger for the user's own names) that jumps
// to that sender's previous message. Never uses innerHTML.
function mentionText(text, onMention) {
  const box = el("div", { class: "text" });
  let pos = 0;
  const mine = new Set((S.myNames || []).map((n) => n.toLowerCase()));
  for (const m of parseMentions(text)) {
    if (m.s > pos) box.append(text.slice(pos, m.s));
    box.append(el("button", { class: "mention" + (mine.has(m.name.toLowerCase()) ? " me" : ""),
      title: "Go to the previous message from " + m.name,
      onclick: (ev) => { ev.stopPropagation(); onMention(m.name, ev.currentTarget); } }, "@" + m.name));
    pos = m.e;
  }
  if (pos < (text || "").length) box.append(text.slice(pos));
  return box;
}

// Scroll to the last message before `msgEl` in the same timeline whose
// sender is `name`, and flash it; a short note when none is loaded.
function jumpToSender(name, msgEl) {
  const want = name.trim().toLowerCase();
  const all = [...msgEl.parentNode.querySelectorAll(".msg")];
  for (let i = all.indexOf(msgEl) - 1; i >= 0; i--) {
    if ((all[i].dataset.sender || "").trim().toLowerCase() === want) {
      all[i].scrollIntoView({ block: "center", behavior: "smooth" });
      all[i].classList.remove("flash"); void all[i].offsetWidth; all[i].classList.add("flash");
      setTimeout(() => all[i].classList.remove("flash"), 1500);
      return;
    }
  }
  const old = msgEl.querySelector(".note"); if (old) old.remove();
  const note = el("div", { class: "note meta amber" }, `No earlier message from ${name} loaded here.`);
  msgEl.append(note);
  setTimeout(() => note.remove(), 3000);
}

// ---------------------------------------------------------------- windowed tables

// A long table that only holds the rows on screen (plus VT_OVER rows
// each way) as DOM; two spacer rows stand in for the rest. Building and
// laying out all 370 rows of the Nodes table took 110 ms on a phone and
// again on every refresh. Rows must all be the same height: .grid-t
// cells do not wrap.
//
//   o.key     name the measured row height is remembered under
//   o.head    the header <tr>
//   o.items   the data rows
//   o.row     (item, index) => <tr>
//   o.texts   (item) => the text of each cell, used to pick the rows
//             with the widest cells: they are kept in a collapsed
//             sizing block, so the columns get about their final width
//             from the first layout on. The widths of that layout are
//             then fixed (until the window is resized or the rows are
//             replaced), so no column moves while scrolling.
//   o.sans    indexes of the columns set in the proportional font;
//             their texts are ranked by an estimated width, the others
//             by length. A cell wider than its column is cut off with
//             an ellipsis.
//
// Screen readers get the real size through aria-rowcount / aria-rowindex.
// The row holding the focus is never removed, so Tab and Shift+Tab walk
// through the table (the browser scrolls, the window follows); Arrow
// up / down move between the rows' links. table._vt.setItems(list)
// replaces the rows (a filter); table._vt.sync() re-reads the scroll
// position.
const VT_OVER = 12, VT_EDGE = 4, VT_FIRST = 40, VT_H = {};
function vtable(o) {
  const cols = o.head.children.length;
  const sizer = el("tbody", { class: "vsize", "aria-hidden": "true" }), body = el("tbody");
  o.head.setAttribute("aria-rowindex", 1);
  const t = el("table", { class: "grid-t vt" }, el("thead", {}, o.head), sizer, body);
  const vt = (t._vt = { items: [], rows: new Map(), H: VT_H[o.key] || 30, i0: 0, i1: 0, measured: false, fixed: false });
  const pad = (rows) => {
    const td = el("td", { colspan: cols });
    td.style.height = rows * vt.H + "px";
    return el("tr", { class: "vpad", "aria-hidden": "true" }, td);
  };
  // Rows the scroll position shows, [first, last).
  const visible = () => {
    const n = vt.items.length, sc = t.isConnected && t.closest(".scroll");
    if (!sc) return [0, Math.min(n, VT_FIRST - VT_OVER)];
    const b = body.getBoundingClientRect(), r = sc.getBoundingClientRect();
    return CL.rowWindow(Math.max(r.top, 0) - b.top, Math.min(r.bottom, window.innerHeight) - b.top, vt.H, n);
  };
  // Puts rows [i0, i1), the focused row and `extra` on the page; rows
  // that stay are not touched, so a focused link keeps the focus.
  const fill = (i0, i1, extra) => {
    const n = vt.items.length, a = document.activeElement;
    const fr = a && body.contains(a) ? a.closest("tr") : null;
    const want = new Set();
    for (let i = i0; i < i1; i++) want.add(i);
    if (fr && fr._i < n) want.add(fr._i);
    if (extra !== undefined) want.add(extra);
    for (const [i, r] of vt.rows) if (!want.has(i)) { r.remove(); vt.rows.delete(i); }
    for (const r of [...body.children]) if (r.className === "vpad") r.remove();
    let prev = -1, cur = body.firstChild;
    for (const i of [...want].sort((x, y) => x - y)) {
      if (i - prev > 1) body.insertBefore(pad(i - prev - 1), cur);
      let r = vt.rows.get(i);
      if (r) cur = r.nextSibling;
      else {
        r = o.row(vt.items[i], i); r._i = i; r.setAttribute("aria-rowindex", i + 2);
        for (const c of o.sans || []) r.children[c].classList.add("vcut");
        vt.rows.set(i, r); body.insertBefore(r, cur);
      }
      prev = i;
    }
    if (n - prev > 1) body.append(pad(n - 1 - prev));
    vt.i0 = i0; vt.i1 = i1;
  };
  vt.sync = (force) => {
    const n = vt.items.length;
    if (!vt.measured && t.isConnected && vt.rows.size) {
      // The average of the built rows: a fractional row height is laid out as rows of two heights.
      const rs = [...vt.rows.values()].filter((r) => r._i >= vt.i0 && r._i < vt.i1);
      const h = rs.length ? (rs[rs.length - 1].getBoundingClientRect().bottom - rs[0].getBoundingClientRect().top) / rs.length : 0;
      if (h) { vt.measured = true; if (Math.abs(h - vt.H) > 0.01) { vt.H = VT_H[o.key] = h; force = true; } }
    }
    const [v0, v1] = visible();
    // Nothing to build while the rows on screen are VT_EDGE rows inside the built ones.
    if (force || !CL.windowCovers(vt.i0, vt.i1, v0, v1, n, VT_EDGE)) fill(Math.max(0, v0 - VT_OVER), Math.min(n, v1 + VT_OVER));
    // The first layout with rows in it decides the column widths.
    if (!vt.fixed && vt.measured && vt.rows.size) {
      const ths = [...o.head.children], ws = ths.map((th) => th.getBoundingClientRect().width);
      if (ws[0]) { ths.forEach((th, i) => { th.style.width = ws[i] + "px"; }); t.style.tableLayout = "fixed"; vt.fixed = true; }
    }
  };
  // Back to automatic column widths and an unmeasured row height, for
  // the next sync to measure (the window was resized, the rows replaced).
  vt.loosen = () => {
    vt.measured = false;
    if (!vt.fixed) return;
    vt.fixed = false; t.style.tableLayout = "";
    for (const th of o.head.children) th.style.width = "";
  };
  vt.setItems = (items) => {
    vt.loosen();
    vt.items = items; vt.rows.clear(); body.replaceChildren();
    t.setAttribute("aria-rowcount", items.length + 1);
    // Per column the five items with the widest text, built as rows of no height.
    let wide = [];
    if (o.texts && items.length > VT_FIRST) {
      const sans = new Set(o.sans || []);
      wide = CL.widestItems(items, o.texts, (txt, c) => (sans.has(c) ? CL.roughWidth(txt) : txt.length), 5);
    }
    sizer.replaceChildren(...[...wide].map((it) => o.row(it, -1)));
    vt.sync(true);
  };
  t.addEventListener("keydown", (e) => {
    if (e.key !== "ArrowDown" && e.key !== "ArrowUp") return;
    const r = e.target.closest("tr");
    if (!r || r._i === undefined || !e.target.matches("button, a")) return;
    const j = r._i + (e.key === "ArrowDown" ? 1 : -1);
    if (j < 0 || j >= vt.items.length) return;
    e.preventDefault();
    if (!vt.rows.has(j)) fill(vt.i0, vt.i1, j);
    const b = vt.rows.get(j).querySelector("button, a");
    if (b) b.focus();     // scrolls it into view; the scroll listener moves the window
  });
  vt.setItems(o.items);
  return t;
}
// One listener for every windowed table: scroll events do not bubble,
// so it captures them, and acts once per frame.
let vtQueued = false;
function vtSyncAll() {
  if (vtQueued) return;
  vtQueued = true;
  requestAnimationFrame(() => { vtQueued = false; for (const t of document.querySelectorAll("table.vt")) t._vt.sync(); });
}
document.addEventListener("scroll", vtSyncAll, { capture: true, passive: true });
window.addEventListener("resize", () => { for (const t of document.querySelectorAll("table.vt")) t._vt.loosen(); vtSyncAll(); });

// ---------------------------------------------------------------- main

// Every table scrolls sideways inside its own .tscroll box, so a wide
// one never makes the page (or the whole .scroll column) scroll.
function wrapTables(root) {
  for (const t of root.querySelectorAll("table.grid-t")) {
    if (t.parentElement && t.parentElement.classList.contains("tscroll")) continue;
    const w = el("div", { class: "tscroll" });
    t.replaceWith(w); w.append(t);
  }
}

async function renderMain(refresh) {
  const live = $("main"), main = document.createElement("div"), mark = S.apiChanges;
  // A view change starts at the top; a periodic refresh keeps the scroll.
  if (S._mainView !== S.view + JSON.stringify(S.sel || null)) { dropCharts(live); live.replaceChildren(); live._deps = null; S._mainView = S.view + JSON.stringify(S.sel || null); refresh = false; }
  const view = S._mainView;
  if (refresh === true && !(await refreshDue(live))) return;
  if (S._mainView !== view) return;   // the user moved on while the server was asked
  const deps = (S.deps = new Set());
  let ok = false;
  try { await buildMain(main); ok = true; } finally {
    if (S.deps === deps) S.deps = null;
    if (!(refresh === true && ok && unchanged(live, mark))) { wrapTables(main); swapIn(live, main); live._deps = ok ? deps : null; live._soft = (ok && main._soft) || null; } else dropCharts(main);
  }
}

async function buildMain(main) {
  const sel = S.sel;
  if (S.view === "nodes" && sel && sel.node) homesRedirect(sel.node);
  if (S.view === "stats" && sel && sel.stats === "home") homesRedirect(sel.node);
  if (S.view === "nodes") return renderHomes(main);
  if (S.view === "mesh") return renderMesh(main, sel || { mesh: "all" });
  if (S.view === "stats") return renderStats(main, sel || { stats: "overview" });
  if (S.view === "settings") return renderAlerts(main);
  if (S.view === "cov") return renderCoverage(main, sel || { cov: "*" });
  if (sel && sel.spam) return renderSpamRules(main);
  if (!sel) {
    main.append(el("div", { class: "empty" }, S.view === "search" ? "Type a search on the left." : "Pick a conversation."));
    $("title").textContent = "Home hub";
    return;
  }
  let qs, title;
  if (sel.channel) { qs = "channel=" + encodeURIComponent(sel.channel); title = sel.channel; }
  else if (sel.ident) { qs = `ident=${encodeURIComponent(sel.ident)}&peer=${encodeURIComponent(sel.peer)}`; title = `${sel.ident} <- ${sel.peer}`; }
  else {
    qs = "q=" + encodeURIComponent(sel.q || "") + (sel.mine ? "&mentions=1" : "");
    title = (sel.mine ? "Mentions of me" + (sel.q ? ": " : "") : "Search: ") + (sel.q || "");
  }
  $("title").textContent = title;
  const res = await api("/api/messages?limit=200&meta=1&" + qs + (S.showHidden ? "&hidden=1" : ""));
  const msgs = res.messages.reverse();
  if (res.hidden || S.showHidden) {
    main.append(el("div", { class: "toolbar meta" },
      el("button", { class: "ghost btn", "aria-pressed": !!S.showHidden,
        onclick: () => { S.showHidden = !S.showHidden; renderMain(); } },
      (S.showHidden ? "Hide hidden" : "Show hidden") + ` (${res.hidden})`)));
  }
  const tl = el("div", { class: "timeline", tabindex: "0", "aria-label": "Messages", role: "log" });
  if (!msgs.length) tl.append(el("div", { class: "empty" }, "Nothing here yet."));
  for (const m of msgs) {
    const where = sel.q ? (m.channel || `${m.ident} <-> ${m.peer_key}`) + " | " : "";
    const who = m.type === "out" ? `${m.sender} (sent from hub)` : (m.sender || "?");
    const row = el("div", { class: "msg box" + (m.type === "out" ? " out" : "") + (m.hidden ? " hidden" : ""), "data-sender": m.sender || "" },
      el("div", { class: "meta" }, el("span", { class: "who" }, who), "  ", where, when(m.ts || m.received),
        m.hidden ? el("span", { class: "chip tag" }, "hidden") : null,
        copiesBadge(m, () => copies),
        m.type === "chan" && m.sender && !m.hidden ? hideActions(m) : null),
      mentionText(m.text || "", (name) => jumpToSender(name, row)),
      seenText(m));
    const copies = copiesList(m);
    if (copies) row.append(copies);
    tl.append(row);
  }
  main.append(tl);
  if (!sel.q) main.append(composer(sel));
}

// ---------------------------------------------------------------- hide rules

// Rule semantics (homehub.spam_rule_matches / text_rule_matches, same as
// the T-Deck). Name: exact trimmed sender, or "Prefix#" = prefix plus
// one or more digits. Text: substring of the folded body, up to two *
// wildcards, "word" for whole words.
async function addSpamRule(kind, rule) {
  rule = (rule || "").trim();
  if (!rule) return false;
  const body = JSON.stringify({ kind, rule });
  let pv;
  try { pv = await api("/api/spam_names/preview", { method: "POST", body }); }
  catch (e) { alert(e.message); return false; }
  const who = pv.senders.length ? `\nSenders: ${pv.senders.join(", ")}` : "";
  if (!confirm(`Hide channel messages ${kind === "name" ? "from sender" : "containing"} ${rule}?\n`
    + `Would hide ${pv.count} stored message${pv.count === 1 ? "" : "s"}.${who}\nMessages are kept and can be shown again.`)) return false;
  try { await api("/api/spam_names/add", { method: "POST", body }); }
  catch (e) { alert(e.message); return false; }
  renderMain();
  return true;
}

function hideActions(m) {
  const name = m.sender.trim();
  const d = /^(.*?[^0-9])[0-9]+$/.exec(name);
  const opts = el("span", { class: "hide-opts" });
  opts.hidden = true;
  opts.append(el("button", { class: "link small", onclick: () => addSpamRule("name", name) }, "exact name"));
  if (d && !d[1].includes("#") && d[1] === d[1].trim())
    opts.append(el("button", { class: "link small", onclick: () => addSpamRule("name", d[1] + "#") }, `${d[1]} + digits`));
  opts.append(el("button", { class: "link small", onclick: () => {
    // Prefill from the selected text, else the message; the user edits it.
    const sel = String(window.getSelection() || "").trim();
    const guess = (sel || m.text || "").replace(/[^\x20-\x7e]/g, "").replace(/["*]/g, "").trim().slice(0, 32).trim();
    const rule = prompt("Hide channel messages containing (max 32 characters, * = anything, \"word\" = whole word):", guess);
    if (rule !== null) addSpamRule("text", rule);
  } }, "containing..."));
  return el("span", {}, " ",
    el("button", { class: "link small", title: "Hide messages like this",
      onclick: () => { opts.hidden = !opts.hidden; } }, "hide"), opts);
}

async function renderSpamRules(main) {
  $("title").textContent = "Hidden messages";
  const j = await api("/api/spam_names");
  const t = el("table", { class: "grid-t" },
    el("tr", {}, el("th", {}, "Rule"), el("th", {}, "Kind"), el("th", {}, "From"), el("th", {}, "")));
  for (const r of j.rules) {
    t.append(el("tr", {}, el("td", {}, r.rule), el("td", { class: "meta" }, r.kind === "name" ? "sender" : "text"),
      el("td", { class: "meta" }, r.source === "config" ? "homehub.ini" : "UI " + when(r.added)),
      el("td", {}, r.source === "config" ? "" : el("button", { class: "ghost btn", onclick: async () => {
        await api("/api/spam_names/remove", { method: "POST", body: JSON.stringify({ kind: r.kind, rule: r.rule }) });
        renderMain();
      } }, "Remove"))));
  }
  const kind = el("select", { "aria-label": "Rule kind" },
    el("option", { value: "name" }, "Sender"), el("option", { value: "text" }, "Text"));
  const inp = el("input", { maxlength: "32", placeholder: "Name, Name# or text", "aria-label": "New rule" });
  const add = el("form", { class: "toolbar", onsubmit: (e) => { e.preventDefault(); addSpamRule(kind.value, inp.value); } },
    kind, inp, el("button", { class: "btn", type: "submit" }, "Add"));
  main.append(el("div", { class: "scroll" },
    el("div", { class: "meta" }, "Matching channel messages are hidden, never deleted; DMs are never hidden. "
      + "Sender rules: an exact name, or a name ending in # for that name plus one or more digits (Name# hides Name1, Name42). "
      + "Text rules: a phrase anywhere in the message, up to two * wildcards, \"word\" for whole words only; "
      + "accents are ignored and emoji skipped. Case-insensitive, at most "
      + `${j.max} rules of each kind. Rules from homehub.ini can only be removed there.`),
    j.rules.length ? t : el("div", { class: "empty" }, "No rules."), add));
}

function composer(sel) {
  // Only identities the node is configured with can send (the node never
  // sends as itself); the node itself enforces its api channels list.
  const nodes = S.nodes.filter((n) => n.api && n.identities.length);
  const box = el("form", { class: "compose", onsubmit: (e) => { e.preventDefault(); send(); } });
  const err = el("div", { class: "err small", role: "alert" });
  if (!nodes.length) {
    box.append(el("div", { class: "meta" }, "Sending needs a node with api_url, an api token and identities in homehub.ini."));
    return box;
  }
  const pick = el("select", { "aria-label": "Send as" });
  for (const n of nodes) for (const id of n.identities) pick.append(el("option", { value: n.name + "\u0000" + id }, `${id}@${n.name}`));
  if (sel.ident) {
    for (const o of pick.options) if (o.value.endsWith("\u0000" + sel.ident)) { pick.value = o.value; break; }
  }
  const ta = el("textarea", { id: "compose", maxlength: "160", placeholder: "Message (160 bytes max)", "aria-label": "Message" });
  const left = el("span", { class: "meta" }, "160");
  ta.addEventListener("input", () => { left.textContent = String(160 - new TextEncoder().encode(ta.value).length); });
  ta.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); send(); } });
  const btn = el("button", { class: "btn", type: "submit" }, "Send");
  async function send() {
    if (!ta.value.trim()) return;
    const [node, identity] = pick.value.split("\u0000");
    const body = { node, identity, text: ta.value };
    if (sel.channel) body.channel = sel.channel; else body.to = sel.peer;
    btn.disabled = true; err.textContent = "";
    try {
      await api("/api/send", { method: "POST", body: JSON.stringify(body) });
      ta.value = ""; left.textContent = "160";
      await renderMain(); $("compose") && $("compose").focus();
    } catch (e) {
      err.textContent = (e.status ? `node said ${e.body && e.body.node_status || e.status}: ` : "") + e.message;
    } finally { btn.disabled = false; }
  }
  box.append(pick, ta, el("div", {}, btn, el("div", {}, left)), err);
  box.style.flexDirection = "row";
  const wrap = el("div", {}, box, err);
  return wrap;
}

// Homes tab: one combined page for the home nodes picked in the header
// filter. A status table has one row per home; every chart draws one
// series per home in its fixed colour (homeColor) on the same axes, plus
// a total line where adding up makes sense. Mesh-wide traffic, nodes
// and chattiness stay on the Stats tab.
const HOME_SECTIONS = [["hs-status", "Status", "online, firmware, battery, link"],
  ["hs-changes", "Changes", "antenna changes, before / after"],
  ["hs-radio", "Radio", "noise floor, duty cycle, rx airtime"],
  ["hs-traffic", "Traffic", "rx / tx, unique packets, packet types"],
  ["hs-relay", "Relays", "relayed, duplicates, LAN link"],
  ["hs-battery", "Battery", "percent and voltage"],
  ["hs-alerts", "Alerts", "alerts and mailbox events"]];
const HOME_WINDOWS = [[1, "24 hours"], [3, "3 days"], [7, "7 days"], [30, "30 days"], [90, "90 days"], [365, "1 year"]];

// Old per-home selections (Homes detail page, Stats > Noise floor) open
// the combined page with that home picked in the filter.
function homesRedirect(node) {
  setHomes([node]); renderHomeFilter();
  S.view = "nodes"; S.sel = null;
  renderList();
}

async function renderHomes(main) {
  $("title").textContent = "Home nodes";
  const days = S.homeDays || 3;
  const [ov, j, chg] = await Promise.all([api("/api/homes"), api("/api/homes/stats?days=" + days),
    api("/api/changes").catch(() => ({ changes: [], windows: [] }))]);
  const pick = el("select", { "aria-label": "Window", onchange: (e) => { S.homeDays = +e.target.value; renderMain(); } },
    HOME_WINDOWS.map(([d, l]) => el("option", { value: d, selected: days === d }, l)));
  const lim = j.limit && j.limit.duty_pct;
  main.append(el("div", { class: "toolbar" }, el("span", { class: "meta" }, "Window"), pick,
    el("span", { class: "meta" }, `${j.step === 300 ? "5-minute" : j.step === 3600 ? "hourly" : "daily"} intervals | ${j.homes.join(", ")}`)));
  const body = el("div", { class: "scroll" });
  main.append(body);
  const sec = (id, title, ...kids) => { const p = panel(title, ...kids); p.id = id; return p; };
  const names = j.homes, col = (n) => homeColor(n);
  const xf = days > 3 ? mmdd : days > 1 ? (t) => `${mmdd(t)} ${hhmm(t)}` : hhmm;
  const per = (key, kind) => names.map((n) => ({ name: n, color: col(n), kind: kind || "line", pts: j.x.map((x, i) => [x, j.per_home[n][key][i]]) }));
  const tot = (key, label) => ({ name: label || "total", color: cssVar("--text"), kind: "line", pts: j.x.map((x, i) => [x, j.total[key][i]]) });
  const leg = (extra) => legend(names.map((n) => [n, col(n)]).concat(extra || []));
  const many = names.length > 1;
  const has = (key) => names.some((n) => j.per_home[n][key].some((v) => v !== null));
  const none = (t) => el("div", { class: "empty small" }, t);
  const ch = (o) => chart(Object.assign({ xfmt: xf, step: j.step, x0: j.x[0], x1: j.x[j.x.length - 1] }, o));
  // Recorded changes as vertical lines on the noise, packet and battery charts.
  const marks = changeLines(chg.changes.filter((c) => names.includes(c.home)));

  // Status: the only per-home element, one table row each.
  const st = el("tbody");
  const statusRow = (h) => {
    const b = h.battery;
    const fw = h.fw ? h.fw + (h.ota && h.ota !== "idle" ? ` (OTA ${h.ota.replace("_", " ")})` : "") : "unknown";
    const reset = h.reset ? `${h.reset}${h.boot ? `, boot ${h.boot}` : ""}` : (h.boot ? `boot ${h.boot}` : "-");
    const link = h.link ? (h.link.rx || h.link.tx ? `rx ${h.link.rx} tx ${h.link.tx}` : "idle") : "-";
    const mb = h.mbox ? `${h.mbox.n}${h.mbox.away ? " away" : ""}${h.mbox.fallback ? " fallback" : ""}` : "-";
    return el("tr", {},
      el("td", {}, swatch(col(h.name)), " ", h.name),
      // A node that announced a planned WiFi-off is silent on purpose.
      el("td", { class: h.online ? "acc" : h.wifi_off ? "amber" : "red",
        title: (h.last_seen ? when(h.last_seen) : "never") +
          (h.wifi_off ? `; WiFi off on purpose (${h.wifi_off.reason || "planned"}), expected back by ${when(h.wifi_off.until)}` : "") },
        h.online ? "online" : (h.wifi_off ? `WiFi off (${h.wifi_off.reason || "planned"})` : "offline") +
          (h.last_seen ? ` ${ago(h.last_seen)}` : "")),
      el("td", { class: b && b.low ? "red" : "", title: b ? battText(b) : "" }, b ? battShort(b) : "-",
        h.ka ? el("div", { class: h.pwrloss ? "amber" : "meta", title: "powerbank keep-alive; external power losses since boot" },
          `ka ${h.ka}, pwrloss ${h.pwrloss ?? "-"}`) : null),
      el("td", { class: b && b.tte_h != null && b.tte_h < 24 ? "amber" : "", title: b ? battText(b) : "" }, emptyText(b)),
      el("td", { class: h.ota === "failed" || h.ota === "rolled_back" ? "red" : "" }, fw),
      el("td", { class: /panic|wdt|brownout/.test(h.reset || "") ? "amber" : "" }, reset),
      el("td", { title: "LAN link packets, last hour" }, link),
      el("td", {}, mb),
      el("td", { class: h.alerts.length ? "amber" : "meta" }, h.alerts.length ? h.alerts.map((a) => a.type).join(", ") : "none"));
  };
  st.append(...ov.map(statusRow));
  const th = (...c) => el("tr", {}, ...c.map((x) => el("th", {}, x)));
  body.append(sec("hs-status", "STATUS", ov.length
    ? el("div", { class: "tscroll" }, el("table", { class: "grid-t" }, el("thead", {}, th("Home", "State", "Battery", "Est. empty", "Firmware", "Last start", "Link 1 h", "Mailbox", "Alerts")), st))
    : none("No nodes in homehub.ini.")));
  const cp = changesPanel(chg, ov.map((h) => h.name));
  body.append(sec("hs-changes", "CHANGES (ANTENNA, PLACEMENT)", cp));
  await cp._ready;

  if (!has("rx") && !has("noise_avg")) body.append(el("div", { class: "empty" }, "No stats in this window. On a home node: log stats on (sent every 5 minutes)."));

  // Radio.
  const maxDuty = Math.max(0, ...names.flatMap((n) => j.per_home[n].duty.map((v) => v || 0)));
  body.append(sec("hs-radio", "NOISE FLOOR (dBm, AVERAGE)", leg(),
    has("noise_avg") ? ch({ label: "Noise floor per home node", vlines: marks, series: per("noise_avg") }) : none("No noise samples in this window."),
    el("div", { class: "meta" }, "RSSI of the empty channel, sampled once a second while the radio listens. Hover a point for the value.")));
  body.append(...signalPanels(j.signal, names, days, marks));
  body.append(panel("DUTY CYCLE (TX AIRTIME)", leg(lim && lim <= maxDuty * 3 ? [[`EU limit ${lim}%`, cssVar("--red")]] : []),
    has("duty") ? ch({ label: "Duty cycle per home node", ymin: 0, yfmt: (v) => v.toFixed(2) + "%",
      hlines: lim && lim <= maxDuty * 3 ? [{ y: lim, label: `EU ${lim}%`, color: cssVar("--red") }] : [], series: per("duty") }) : none("No stats."),
    el("div", { class: "meta" }, `Per home node: transmit airtime over reporting time. Peak ${pct(maxDuty)}${lim ? `; limit ${lim}% (${j.limit.band}, ${j.limit.mhz} MHz)` : ""}.`)));
  body.append(panel("RX AIRTIME (CHANNEL BUSY)", leg(),
    has("rx_air") ? ch({ label: "Receive airtime per home node", ymin: 0, yfmt: (v) => v.toFixed(1) + "%", series: per("rx_air") }) : none("No stats.")));

  // Traffic.
  body.append(sec("hs-traffic", "PACKETS RECEIVED", leg(many ? [["total (sum)", cssVar("--text")]] : []),
    has("rx") ? ch({ label: "Packets received", log: true, ymin: 0, vlines: marks, series: per("rx").concat(many ? [tot("rx", "total")] : []) }) : none("No stats."),
    el("div", { class: "meta" }, "The total adds the homes up, so a packet two homes heard counts twice; see unique packets below.")));
  body.append(panel("PACKETS SENT", leg(),
    has("tx") ? ch({ label: "Packets sent", log: true, ymin: 0, series: per("tx") }) : none("No stats.")));
  const u = j.unique, uAny = u.total.some((v) => v) || names.some((n) => u.per_home[n].some((v) => v));
  body.append(panel("UNIQUE PACKETS HEARD", leg([["selection, deduplicated", cssVar("--text")]]),
    uAny ? chart({ label: "Unique packets heard", log: true, xfmt: xf, step: u.step, ymin: 0,
      series: names.map((n) => ({ name: n, color: col(n), kind: "line", pts: u.x.map((x, i) => [x, u.per_home[n][i]]) }))
        .concat([{ name: "unique", color: cssVar("--text"), kind: "line", pts: u.x.map((x, i) => [x, u.total[i]]) }]) })
      : none("No traffic attribution in this window (needs firmware that sends traffic events)."),
    el("div", { class: "meta" }, `${u.step === 3600 ? "Hourly" : "Daily"}. A packet heard by several selected homes counts once, at the highest count, as in Stats > Chattiness.`)));
  const types = j.types.slice(0, 6), tcol = SERIES();
  const tb = el("tbody");
  for (const t of j.types) tb.append(el("tr", {}, el("td", {}, t.type), ...names.map((n) => el("td", {}, String(t.per_home[n] || 0))),
    ...(many ? [el("td", {}, String(t.n))] : [])));
  body.append(panel("PACKETS PER TYPE (RECEIVED)",
    types.length ? [legend(types.map((t, k) => [t.type, tcol[k % tcol.length]])),
      ch({ label: "Received packets per type", log: true, ymin: 0, stacked: true,
        series: types.map((t, k) => ({ name: t.type, color: tcol[k % tcol.length], kind: "bar", pts: j.x.map((x, i) => [x, t.series[i]]) })) }),
      el("div", { class: "tscroll" }, el("table", { class: "grid-t" }, el("thead", {}, th("Type", ...names, ...(many ? ["Sum"] : []))), tb)),
      el("div", { class: "meta" }, "Summed over the selected homes, not deduplicated. The chart shows the six most common types.")]
      : none("No stats.")));

  // Relays.
  body.append(sec("hs-relay", "RELAYED (REPEATS)", leg(many ? [["total", cssVar("--text")]] : []),
    has("relay") ? ch({ label: "Packets relayed", log: true, ymin: 0, series: per("relay").concat(many ? [tot("relay")] : []) }) : none("No stats.")));
  body.append(panel("DUPLICATES DROPPED", leg(),
    has("dup") ? ch({ label: "Duplicate packets dropped", log: true, ymin: 0, series: per("dup") }) : none("No stats.")));
  body.append(panel("LAN LINK (RX + TX)", leg(),
    has("lan_rx") ? ch({ label: "LAN link packets", log: true, ymin: 0,
      series: names.map((n) => ({ name: n, color: col(n), kind: "line",
        pts: j.x.map((x, i) => [x, j.per_home[n].lan_rx[i] === null ? null : j.per_home[n].lan_rx[i] + (j.per_home[n].lan_tx[i] || 0)]) })) })
      : none("No stats.")));

  // Battery: one estimate line per home, and a dashed projection of each
  // discharging home's fitted level down to 0 % at its empty_at.
  const bat = ov.filter((h) => names.includes(h.name) && h.battery);
  const estLines = (list) => list.filter((h) => names.includes(h.name) && h.battery)
    .map((h) => el("div", {}, swatch(col(h.name)), " ", h.name, ": ", battEstLine(h.battery)));
  const est = el("div", { class: "batt-est" }, estLines(ov));
  const xEnd = j.x[j.x.length - 1], xSpan = Math.max(xEnd - j.x[0], j.step);
  const proj = bat.filter((h) => h.battery.empty_at && h.battery.est_pct != null).map((h) => ({
    name: `${h.name} projection`, color: col(h.name), kind: "dash", legend: h.name,
    pts: [[h.battery.t, h.battery.est_pct], [h.battery.empty_at, 0]] }));
  // Widen the time axis for the projection, by at most half the window;
  // a later empty time runs off the right edge.
  const pEnd = Math.min(Math.max(xEnd, ...proj.map((p) => p.pts[1][0])), xEnd + xSpan / 2);
  body.append(sec("hs-battery", "BATTERY (%)", leg(),
    bat.length ? est : null,
    has("batt_pct") ? ch({ label: "Battery percent", ymin: 0, ymax: 100, x1: pEnd, vlines: marks,
      xfmt: pEnd > xEnd ? (t) => `${mmdd(t)} ${hhmm(t)}` : xf, series: per("batt_pct").concat(proj) })
      : none("No battery readings in this window."),
    el("div", { class: "meta" }, "Dashed: projection to 0 %. Estimate: a line through the last 12 h of voltage readings since the last charge, ignoring readings that sag during a transmit, turned into percent with the firmware's LiPo table. It assumes the load stays the same.")));
  body.append(panel("BATTERY (mV)", leg(),
    has("batt_mv") ? ch({ label: "Battery voltage", vlines: marks, series: per("batt_mv") }) : none("No battery readings in this window.")));

  // Alerts and mailbox.
  const cnt = (o) => names.map((n) => ({ name: n, color: col(n), kind: "bar", pts: j.x.map((x, i) => [x, o[n][i]]) }));
  const any = (o) => names.some((n) => o[n].some((v) => v));
  const lb = el("tbody");
  for (const r of j.alert_log) lb.append(el("tr", {}, el("td", {}, when(r.t)), el("td", {}, swatch(col(r.home)), " ", r.home),
    el("td", {}, r.type), el("td", {}, r.title)));
  body.append(sec("hs-alerts", "ALERTS FIRED", leg(),
    any(j.alerts) ? ch({ label: "Alerts fired", ymin: 0, stacked: true, series: cnt(j.alerts) }) : none("No alerts about these homes in this window."),
    j.alert_log.length ? el("div", { class: "tscroll" }, el("table", { class: "grid-t" }, el("thead", {}, th("When", "Home", "Type", "Alert")), lb)) : null));
  body.append(panel("MAILBOX: DMS STORED WHILE AWAY", leg(),
    any(j.mailbox) ? ch({ label: "Mailbox events", ymin: 0, stacked: true, series: cnt(j.mailbox) }) : none("No mailbox events in this window."),
    el("div", { class: "meta" }, "From the mailbox alert (needs it enabled in Settings). The current count is in the status table.")));
  // The status answer moves with every poll of the home nodes (last
  // seen, free heap, seconds slept). While the homes and their battery
  // readings, which the battery chart is drawn from, are the same, only
  // the status rows and the estimate lines are replaced (see refreshDue).
  const shape = (list) => JSON.stringify(list.map((h) => [h.name, h.battery]));
  let cur = ov;
  const fresh = (list) => { cur = list; st.replaceChildren(...list.map(statusRow)); est.replaceChildren(...estLines(list)); };
  main._soft = { paths: { "/api/homes": (list) => shape(list) === shape(ov) && (fresh(list), true) }, tick: () => fresh(cur) };
  const want = S.homeScroll; S.homeScroll = null;
  if (want) requestAnimationFrame(() => { const t = document.getElementById(want); if (t) t.scrollIntoView(); });
}

// ------------------------------------------------- antenna / placement changes
// A change the user recorded for one home node; the report compares a
// window before it with the same span after (change_report in homehub.py).
const CHANGE_WINDOWS = [[6, "6 hours"], [24, "24 hours"], [72, "3 days"], [168, "7 days"]];

function changeLines(list) {
  return list.map((c) => ({ x: c.t, color: homeColor(c.home), label: `${c.home} ${when(c.t)}: ${c.text}` }));
}

// "2026-12-27T14:05" in local time, for <input type=datetime-local>.
function localInput(t) {
  const d = new Date(t * 1000), p = (v) => String(v).padStart(2, "0");
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}T${p(d.getHours())}:${p(d.getMinutes())}`;
}

const signed = (v, unit, nd = 1) => (v === null || v === undefined ? "-" : `${v > 0 ? "+" : ""}${(+v).toFixed(nd)}${unit ? " " + unit : ""}`);
const num1 = (v, unit) => (v === null || v === undefined ? "-" : `${(+v).toFixed(1)}${unit ? " " + unit : ""}`);

function changesPanel(chg, homes) {
  const wrap = el("div", { class: "stack" });
  const edit = S.changeEdit || null;
  const home = el("select", { "aria-label": "Home node" }, homes.map((h) => el("option", { value: h, selected: edit ? edit.home === h : false }, h)));
  const at = el("input", { type: "datetime-local", "aria-label": "When", value: localInput(edit ? edit.t : Date.now() / 1000) });
  const text = el("input", { type: "text", maxlength: 200, class: "chg-text", "aria-label": "What changed",
    placeholder: "new 868 MHz dipole, moved out of corner", value: edit ? edit.text : "" });
  const err = el("div", { class: "err small" });
  async function save() {
    const t = Math.floor(new Date(at.value).getTime() / 1000);
    if (!at.value || !isFinite(t)) { err.textContent = "Pick a time."; return; }
    const body = { home: home.value, t, text: text.value };
    if (edit) body.id = edit.id;
    try { const r = await api("/api/changes/save", { method: "POST", body: JSON.stringify(body) }); S.changeSel = r.id; }
    catch (e) { err.textContent = e.message; return; }
    S.changeEdit = null; S.homeScroll = "hs-changes"; renderMain();
  }
  wrap.append(el("div", { class: "toolbar chg-form" }, home, at, text,
    el("button", { class: "btn", onclick: save }, edit ? "Save" : "Add"),
    edit ? el("button", { class: "ghost", onclick: () => { S.changeEdit = null; S.homeScroll = "hs-changes"; renderMain(); } }, "Cancel") : null,
    el("button", { class: "ghost", title: "Set the time to now", onclick: () => { at.value = localInput(Date.now() / 1000); } }, "Now")), err,
  el("div", { class: "meta" }, "Record an antenna or placement change on a home node. The report compares the data before and after it."));

  const list = chg.changes;
  if (!list.length) { wrap.append(el("div", { class: "empty small" }, "No changes recorded for these homes.")); return wrap; }
  if (!list.some((c) => c.id === S.changeSel)) S.changeSel = list[0].id;
  const tb = el("tbody");
  for (const c of list) {
    const cur = c.id === S.changeSel;
    tb.append(el("tr", { class: cur ? "chg-cur" : "" },
      el("td", {}, when(c.t)), el("td", {}, swatch(homeColor(c.home)), " ", c.home), el("td", { class: "chg-desc" }, c.text),
      el("td", { class: "chg-act" },
        el("button", { class: "link acc", onclick: () => { S.changeSel = c.id; S.homeScroll = "hs-changes"; renderMain(); } }, cur ? "shown" : "report"), " ",
        el("button", { class: "link", onclick: () => { S.changeEdit = c; S.homeScroll = "hs-changes"; renderMain(); } }, "edit"), " ",
        el("button", { class: "link red", onclick: async () => {
          if (!confirm(`Delete the change "${c.text}"?`)) return;
          try { await api("/api/changes/delete", { method: "POST", body: JSON.stringify({ id: c.id }) }); } catch (e) { err.textContent = e.message; return; }
          S.homeScroll = "hs-changes"; renderMain();
        } }, "delete"))));
  }
  wrap.append(el("div", { class: "tscroll" }, el("table", { class: "grid-t" }, el("thead", {}, el("tr", {}, ...["When", "Home", "Change", ""].map((x) => el("th", {}, x)))), tb)));
  const slot = el("div", {}, el("div", { class: "meta" }, "Loading report..."));
  wrap.append(slot);
  // renderHomes awaits this, so a refresh swaps in the page with the
  // report already filled; a "Loading" slot swapped in first made the
  // page 500 px shorter for a moment and the scroll position jumped.
  wrap._ready = changeReport(slot, S.changeSel);
  return wrap;
}

async function changeReport(slot, id) {
  const hours = S.changeHours || 24;
  let r;
  try { r = await api(`/api/changes/report?id=${id}&hours=${hours}`); }
  catch (e) { slot.replaceChildren(el("div", { class: "err small" }, e.message)); return; }
  const pick = el("select", { "aria-label": "Window", onchange: (e) => { S.changeHours = +e.target.value; changeReport(slot, id); } },
    CHANGE_WINDOWS.map(([h, l]) => el("option", { value: h, selected: hours === h }, l)));
  const c = r.change, s = r.signal, ctl = r.control, low = r.confidence === "low";
  const row = (label, b, a, d, cls) => el("tr", {}, el("td", {}, label), el("td", {}, b), el("td", {}, a), el("td", { class: cls || "" }, d));
  // Signal and noise: up is better for RSSI / SNR, worse for the noise floor.
  const good = (v, up) => (v === null || v === undefined || Math.abs(v) < 1 ? "" : (v > 0) === up ? "acc" : "amber");
  const nz = r.noise, pb = r.packets.before, pa = r.packets.after;
  const ratio = (b, a) => (b && a ? signed((a / b - 1) * 100, "", 0) + "%" : "-");
  const t = el("tbody",  {},
    row(el("span", { title: `median of ${nz.samples_before} / ${nz.samples_after} samples` }, "Noise dBm"), num1(nz.before), num1(nz.after), signed(nz.delta), good(nz.delta, false)),
    row(`RSSI dB (${s.pairs} pairs)`, "", "", signed(s.rssi_delta), good(s.rssi_delta, true)),
    row(`SNR dB (${s.pairs} pairs)`, "", "", signed(s.snr_delta), good(s.snr_delta, true)),
    row("Direct nodes", String(r.direct.before), String(r.direct.after), signed(r.direct.after - r.direct.before, "", 0)),
    row("Packets / h", num1(pb.rx_per_h), num1(pa.rx_per_h), ratio(pb.rx_per_h, pa.rx_per_h)),
    row("Unique / h", num1(pb.unique_per_h), num1(pa.unique_per_h), ratio(pb.unique_per_h, pa.unique_per_h)));
  const card = el("div", { class: "card box2 stack chg-report" },
    el("div", { class: "hc-head" }, swatch(homeColor(c.home)), el("span", {}, `${c.home}: ${c.text}`),
      el("span", { class: low ? "badge off" : "badge" }, low ? "low confidence" : "ok")),
    el("div", { class: "toolbar" }, el("span", { class: "meta" }, "Compare"), pick, el("span", { class: "meta" }, "before and after"),
      el("span", { class: r.complete ? "meta" : "amber small" }, r.complete ? `complete (${when(c.t)})` : `collecting: ${Math.floor(r.collected_h)} h of ${hours} h`)),
    el("div", { class: "tscroll" }, el("table", { class: "grid-t" }, el("thead", {}, el("tr", {}, ...["", "Before", "After", "Change"].map((x) => el("th", {}, x)))), t)),
    el("dl", { class: "kv" },
      el("dt", {}, "Control"), el("dd", {}, ctl.pairs
        ? `${signed(ctl.rssi_delta, "dB")} RSSI, ${signed(ctl.snr_delta, "dB")} SNR on ${ctl.pairs} pairs at ${ctl.homes.filter((h) => h.pairs).map((h) => h.home).join(", ")}`
        : "none (no other home heard the same nodes in both windows)"),
      el("dt", {}, "Relative"), el("dd", { class: good(r.relative.rssi_delta, true) }, r.relative.rssi_delta === null ? "-"
        : `${signed(r.relative.rssi_delta, "dB")} RSSI, ${signed(r.relative.snr_delta, "dB", 1)} SNR beyond the control`),
      el("dt", {}, "Gained"), el("dd", {}, r.direct.gained.length ? r.direct.gained.map(nodeName).join(", ") : "-"),
      el("dt", {}, "Lost"), el("dd", {}, r.direct.lost.length ? r.direct.lost.map(nodeName).join(", ") : "-")),
    r.notes.length ? el("div", { class: low ? "amber small" : "meta" }, r.notes.join("; ") + ".") : null);
  if (s.nodes.length) {
    const nb = el("tbody");
    for (const n of s.nodes.slice().sort((a, b) => b.rssi_delta - a.rssi_delta))
      nb.append(el("tr", {}, el("td", {}, nodeName(n)), el("td", {}, `${num1(n.rssi_before)} / ${num1(n.rssi_after)}`),
        el("td", { class: good(n.rssi_delta, true) }, signed(n.rssi_delta)), el("td", {}, signed(n.snr_delta)),
        el("td", { class: "meta" }, `${n.n_before}/${n.n_after}`)));
    card.append(el("details", {}, el("summary", { class: "meta" }, `Per node (${s.nodes.length})`),
      el("div", { class: "tscroll" }, el("table", { class: "grid-t" },
        el("thead", {}, el("tr", {}, ...["Node", "RSSI before / after", "dRSSI", "dSNR", "obs"].map((x) => el("th", {}, x)))), nb))));
  }
  card.append(el("div", { class: "meta" }, "Signal compares each mesh node the home heard directly (0 hops, not over LAN) in both windows: "
    + "the median of the per-node changes, so a different traffic mix does not skew it. The control is the same measurement at the other homes; "
    + "if the whole mesh got louder or quieter it shows there."));
  slot.replaceChildren(card);
}
const nodeName = (n) => n.name || n.key.slice(0, 8);

// "76%, discharging, about 1d 4h left".
// Battery level: the fitted resting level when there is one (a single
// reading taken during a transmit can be 20 points low), else the raw
// reading. "28%, discharging".
function battShort(b) {
  return `${b.est_pct != null ? b.est_pct : b.pct}%, ${b.charge}`;
}

// "in 4 h", "in 2 days".
function inHours(h) {
  return h < 1 ? `in ${Math.max(1, Math.round(h * 60))} min` : h >= 48 ? `in ${Math.round(h / 24)} days` : `in ${Math.round(h)} h`;
}

// Status table "Est. empty" cell: "~00:12 (in 4 h)", with the date when
// it is not today; "steady" / "charging" when there is no estimate.
function emptyText(b) {
  if (!b) return "-";
  if (b.empty_at == null) return b.charge === "charging" || b.charge === "full" ? b.charge : "steady";
  const today = new Date().toDateString() === new Date(b.empty_at * 1000).toDateString();
  return `~${today ? "" : mmdd(b.empty_at) + " "}${hhmm(b.empty_at)} (${inHours((b.empty_at * 1000 - Date.now()) / 3600000)})`;
}

// Battery section line: "about 28% (3763 mV), -6.8%/h, empty ~00:12 (in 4 h)".
function battEstLine(b) {
  const lvl = b.est_pct != null ? `about ${b.est_pct}% (${b.est_mv} mV)` : `${b.pct}% (${b.mv} mV)`;
  const rate = b.slope_pct_h != null ? `, ${b.slope_pct_h > 0 ? "+" : ""}${b.slope_pct_h}%/h` : "";
  if (b.empty_at != null) return `${lvl}${rate}, empty ${emptyText(b)}`;
  return `${lvl}${rate}, ${b.charge === "charging" || b.charge === "full" ? b.charge : "no drop to project (steady or too few readings)"}`;
}

// Tooltip: "last reading 3689 mV, 10%, discharging; fitted 3763 mV, 28%; empty ~00:12 (in 4 h) (5 min ago)".
function battText(b) {
  if (!b) return "no reading (needs firmware with battery support and log stats on)";
  let t = `last reading ${b.mv} mV, ${b.pct}%, ${b.charge}`;
  if (b.est_pct != null) t += `; fitted ${b.est_mv} mV, ${b.est_pct}%`;
  if (b.empty_at != null) t += `; empty ${emptyText(b)}`;
  else if (b.slope_pct_h != null) t += `, ${b.slope_pct_h > 0 ? "+" : ""}${b.slope_pct_h}%/h`;
  return t + ` (${when(b.t)})`;
}

// Marks the Homes tab while any home node reports a low battery.
function battWarn() {
  const tab = document.querySelector('.tab[data-view="nodes"]');
  if (!tab) return;
  const low = (S.nodes || []).filter((n) => n.battery && n.battery.low).map((n) => n.name);
  tab.classList.toggle("warn", low.length > 0);
  tab.title = low.length ? `Alt+4 | low battery: ${low.join(", ")}` : "Alt+4";
}

function feedText(f) {
  if (!f) return "no seq numbers yet";
  let t = `boot ${f.boot ?? "-"} seq ${f.last_seq}, ${f.gaps} gap(s), ${f.recovered} recovered, ${f.lost} lost`;
  if (f.last_catchup) t += `, catch-up ${when(f.last_catchup)}`;
  if (f.last_snapshot) t += `, node table ${when(f.last_snapshot)}`;
  if (f.want_since !== null && f.want_since !== undefined) t += `, catch-up from ${f.want_since} pending`;
  if (f.last_error) t += ` (${f.last_error})`;
  return t;
}

// ---------------------------------------------------------------- heard nodes

function sigCell(s) {
  if (!s) return el("td", { class: "meta" }, "-");
  return el("td", {}, `${dbm(s.best_rssi)} `, el("span", { class: "meta" }, `${db(s.best_snr)} ${s.hops ?? "-"}h`));
}

function nodeLink(n) {
  return el("button", { class: "link", onclick: () => { S.sel = { key: n.key }; markCurrent(); renderMain(); } },
    n.name || n.key.slice(0, 12));
}

async function renderMesh(main, sel) {
  const j = S.mesh || await api("/api/mesh?days=" + (S.days || 7));
  const obs = j.observers;
  if (sel.key) return renderMeshNode(main, sel.key);
  if (sel.mesh === "overlap" || sel.mesh === "diff") return renderOverlap(main);
  if (sel.mesh === "map") return renderMap(main, j);
  if (sel.mesh === "graph") return renderGraph(main);
  $("title").textContent = "Heard nodes";
  const days = el("select", { "aria-label": "Window", onchange: (e) => { S.days = +e.target.value; S.mesh = null; renderList().then(renderMain); } },
    [1, 7, 30, 365].map((d) => el("option", { value: d, selected: (S.days || 7) === d }, `${d} day${d > 1 ? "s" : ""}`)));
  // Last pushed scope per home node; one cell when they agree.
  const tagsOf = (n) => [...new Map(n.seen.filter((s) => s.scope).map((s) => [scopeText(s.scope, s.route, s.tcode), s])).values()];
  const scoped = j.nodes.filter((n) => scopeMatch(n.seen));
  // Name / key / role filter. It narrows the table in place, without a
  // rebuild, so the input keeps the focus while typing. The table only
  // holds the rows on screen, so the browser's find-in-page cannot
  // search it; this can.
  const match = () => {
    const q = (S.meshQ || "").trim().toLowerCase();
    return q ? scoped.filter((n) => (n.name || "").toLowerCase().includes(q) || n.key.startsWith(q) || (ROLES[n.role] || "").includes(q)) : scoped;
  };
  const shown = match();
  const t = vtable({ key: "mesh", items: shown, sans: [0],
    head: el("tr", {}, el("th", {}, "Node"), el("th", {}, "Role"), ...obs.map((o) => el("th", {}, o)),
      el("th", {}, "Scope"), el("th", {}, "Last heard")),
    texts: (n) => {
      const by = Object.fromEntries(n.seen.map((s) => [s.observer, s]));
      return [n.name || n.key.slice(0, 12), ROLES[n.role] || "?",
        ...obs.map((o) => (by[o] ? `${dbm(by[o].best_rssi)} ${db(by[o].best_snr)} ${by[o].hops ?? "-"}h` : "-")),
        tagsOf(n).map((s) => scopeText(s.scope, s.route, s.tcode)).join(" / "), ago(n.last_seen)];
    },
    row: (n) => {
      const by = Object.fromEntries(n.seen.map((s) => [s.observer, s])), tags = tagsOf(n);
      return el("tr", {}, el("td", {}, nodeLink(n)), el("td", { class: "meta" }, ROLES[n.role] || "?"),
        ...obs.map((o) => sigCell(by[o])),
        tags.length ? el("td", {}, ...tags.map((s, i) => [i ? el("span", { class: "meta" }, " / ") : null, scopeEl("span", s.scope, s.route, s.tcode)]).flat())
          : el("td", { class: "meta" }, "-"),
        el("td", { class: "meta" }, ago(n.last_seen)));
    } });
  const count = el("span", { class: "meta", role: "status" }, `${shown.length} of ${j.nodes.length} nodes heard in`);
  const none = el("div", { class: "empty", hidden: !!shown.length }, "No heard nodes in this window.");
  const find = el("input", { type: "search", class: "vfind", placeholder: "name, key or role", "aria-label": "Filter nodes", value: S.meshQ || "",
    oninput: (e) => {
      S.meshQ = e.target.value;
      const rows = match();
      t._vt.setItems(rows);
      t.hidden = !rows.length; none.hidden = !!rows.length;
      count.textContent = `${rows.length} of ${j.nodes.length} nodes heard in`;
    } });
  t.hidden = !shown.length;
  main.append(el("div", { class: "toolbar" }, count, days, scopeFilter(renderMain), find),
    el("div", { class: "scroll" }, t, none));
}

async function renderMeshNode(main, key) {
  const n = await api("/api/mesh/node?key=" + encodeURIComponent(key));
  $("title").textContent = n.name || key.slice(0, 12);
  const head = el("dl", { class: "kv" },
    el("dt", {}, "Key"), el("dd", {}, n.key),
    el("dt", {}, "Role"), el("dd", {}, ROLES[n.role] || "?"),
    el("dt", {}, "Signed"), el("dd", { class: n.sig_valid ? "acc" : "amber" }, n.sig_valid ? "yes" : "no (unsigned ADVERT)"),
    el("dt", {}, "Location"), el("dd", {}, n.lat !== null ? `${n.lat.toFixed(5)}, ${n.lon.toFixed(5)}` : "-"),
    el("dt", {}, "First / last"), el("dd", {}, `${when(n.first_seen)} / ${when(n.last_seen)}`));
  const cards = el("div", { class: "cards" });
  for (const s of n.seen) {
    cards.append(el("div", { class: "card box" }, el("div", { class: "section" }, s.observer.toUpperCase()),
      el("dl", { class: "kv" },
        el("dt", {}, "Heard"), el("dd", {}, `${s.count}x, last ${ago(s.last_seen)}`),
        el("dt", {}, "First"), el("dd", {}, when(s.first_seen)),
        el("dt", {}, "Last signal"), el("dd", {}, s.via_lan ? "via LAN link" : `${dbm(s.last_rssi)} ${db(s.last_snr)}`),
        el("dt", {}, "Best signal"), el("dd", { class: "acc" }, `${dbm(s.best_rssi)} ${db(s.best_snr)}`),
        el("dt", {}, "Hops"), el("dd", {}, String(s.hops ?? "-")),
        el("dt", {}, "Path"), el("dd", {}, pathText(s.path, s.path_hash_size)),
        el("dt", {}, "Last scope"), scopeEl("dd", s.scope, s.route, s.tcode),
        el("dt", {}, "Source"), el("dd", { class: "meta" }, s.source === "pull" ? "node table (pull)" : "push"))));
  }
  const t = vtable({ key: "history", items: n.history,
    head: el("tr", {}, ["When", "Home", "RSSI", "SNR", "Noise", "Margin", "Hops", "Scope", "Path", "Via"].map((h) => el("th", {}, h))),
    texts: (h) => [when(h.received), h.observer, dbm(h.rssi), db(h.snr), dbm(h.noise), db(h.margin), String(h.hops ?? "-"),
      scopeText(h.scope, h.route, h.tcode), pathText(h.path, 1), h.via_lan ? "LAN" : h.source],
    row: (h) => el("tr", {}, el("td", { class: "meta" }, when(h.received)), el("td", {}, h.observer),
      el("td", {}, dbm(h.rssi)), el("td", {}, db(h.snr)), el("td", { class: "meta" }, dbm(h.noise)),
      el("td", { class: h.margin !== null && h.margin !== undefined && h.margin < 6 ? "amber" : "" }, db(h.margin)),
      el("td", {}, String(h.hops ?? "-")), scopeEl("td", h.scope, h.route, h.tcode),
      el("td", {}, pathText(h.path, 1)), el("td", { class: "meta" }, h.via_lan ? "LAN" : h.source)) });
  const sct = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {},
    ["Home", "Scope", "Route", "ADVERTs", "Hops", "Last"].map((h) => el("th", {}, h)))));
  const scb = el("tbody");
  for (const r of n.scopes || []) {
    const sc = r.scope === "untagged" ? null : r.scope;
    scb.append(el("tr", {}, el("td", {}, r.observer), scopeEl("td", sc, r.route, 0),
      el("td", { class: "meta" }, r.route || "-"), el("td", {}, String(r.n)),
      el("td", { class: "meta" }, r.min_hops === r.max_hops ? String(r.min_hops ?? "-") : `${r.min_hops}..${r.max_hops}`),
      el("td", { class: "meta" }, ago(r.last))));
  }
  sct.append(scb);
  main.append(el("div", { class: "scroll" }, el("div", { class: "card box" }, head), cards,
    panel("REGION SCOPE", (n.scopes || []).length ? sct : el("div", { class: "empty small" }, "No pushed ADVERTs."),
      el("div", { class: "meta" }, "Pushed ADVERTs per home node by region scope. \"? xxxx\" is a transport code no region on the home node matches (add it with `region watch <name>`).")),
    await signalPanel(key), el("div", { class: "section" }, "HISTORY"), t));
}

// Overlap of the selected home nodes: per home node what it hears and
// what only it hears, how many nodes k of the N homes hear, and the node
// list filtered by either.
async function renderOverlap(main) {
  $("title").textContent = "Overlap";
  const o = await api(`/api/mesh/overlap?days=${S.days || 7}`);
  const f = S.ovF = S.ovF && (!S.ovF.only || o.observers.includes(S.ovF.only)) && S.ovF.k <= o.n ? S.ovF : { k: 0, only: null };
  const set = (k, only) => { S.ovF = { k, only }; renderMain(); };
  const cards = el("div", { class: "cards" });
  for (const h of o.homes) {
    cards.append(el("div", { class: "card box" },
      el("div", { class: "hc-head" }, swatch(homeColor(h.name)), el("span", { class: "section" }, h.name.toUpperCase())),
      el("dl", { class: "kv" }, el("dt", {}, "Hears"), el("dd", {}, `${h.heard} node${h.heard === 1 ? "" : "s"}`),
        el("dt", {}, "Only heard here"),
        el("dd", {}, el("button", { class: "link" + (f.only === h.name ? " acc" : ""), "aria-pressed": f.only === h.name ? "true" : "false",
          onclick: () => set(0, f.only === h.name ? null : h.name) }, String(h.only))))));
  }
  const max = Math.max(1, ...o.buckets.map((b) => b.n));
  const bt = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {}, el("th", {}, "Heard by"), el("th", {}, "Nodes"), el("th", {}, ""))));
  const bb = el("tbody");
  for (const b of o.buckets) {
    const bar = el("span", { class: "hbar" }); bar.style.width = Math.max(2, Math.round(160 * b.n / max)) + "px";
    bb.append(el("tr", {}, el("td", {}, el("button", { class: "link" + (f.k === b.k ? " acc" : ""), "aria-pressed": f.k === b.k ? "true" : "false",
      onclick: () => set(f.k === b.k ? 0 : b.k, null) }, b.k === o.n && o.n > 1 ? `all ${o.n}` : `${b.k} of ${o.n}`)),
    el("td", {}, String(b.n)), el("td", {}, bar)));
  }
  bt.append(bb);
  const rows = o.nodes.filter((r) => (!f.k || r.k === f.k) && (!f.only || (r.k === 1 && r.by[0] === f.only))
    && scopeMatch(Object.values(r.sides)));
  const t = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {}, el("th", {}, "Node"), el("th", {}, "Role"),
    ...o.observers.map((x) => el("th", {}, x)), el("th", {}, "k"), el("th", {}, "Best"), el("th", {}, "Last heard"))));
  const tb = el("tbody");
  for (const r of rows.slice(0, 500)) {
    tb.append(el("tr", {}, el("td", {}, nodeLink(r)), el("td", { class: "meta" }, ROLES[r.role] || "?"),
      ...o.observers.map((x) => sigCell(r.sides[x])), el("td", {}, `${r.k}/${o.n}`),
      el("td", { class: "meta" }, r.best || "-"), el("td", { class: "meta" }, ago(r.last_seen))));
  }
  t.append(tb);
  const what = f.only ? `only heard by ${f.only}` : f.k ? `heard by ${f.k} of ${o.n}` : "all";
  main.append(el("div", { class: "toolbar" }, el("span", { class: "meta" }, `${o.total} nodes in ${S.days || 7} days | showing ${what} (${rows.length})`),
    f.k || f.only ? el("button", { class: "btn ghost", onclick: () => set(0, null) }, "Show all") : null, scopeFilter(renderMain)),
  el("div", { class: "scroll" }, cards, panel("HEARD BY K OF N HOME NODES", bt,
    el("div", { class: "meta" }, "Pick a row or an \"only heard here\" count to filter the list below.")),
  rows.length ? t : el("div", { class: "empty" }, "No nodes match."),
  rows.length > 500 ? el("div", { class: "meta" }, `First 500 of ${rows.length}.`) : null));
}

// Map of the nodes with a usable position. OpenStreetMap raster tiles
// (or the `map_tiles` template from homehub.ini) under a canvas with
// square pixel markers. The first view fits the main cluster around the
// home nodes; far-away nodes are listed below and can be included.
// The widget is kept in S.map and reused across refreshes, so the
// periodic refresh keeps the user's pan and zoom.
const ML = window.MapLogic;
const MAP_MIN_Z = 2, MAP_MAX_Z = 18;

function renderMap(main, j) {
  $("title").textContent = "Map";
  const m = S.map || (S.map = mapWidget());
  const homes = (S.myNames || []).concat(j.observers || []);
  const sp = ML.splitOutliers(j.nodes, homes);
  if (!sp.valid.length) {
    main.append(el("div", { class: "empty" }, "No heard node has sent a usable location."));
    return;
  }
  const obs = j.observers, N = obs.length;
  const homeSet = new Set(homes.map((x) => String(x).toLowerCase()));
  const now = Date.now() / 1000;
  m.setData({
    nodes: m.all ? sp.valid : sp.inView,
    fitTo: m.all ? sp.valid : sp.inView,
    // Heard by one home node: its colour; by all of them: accent; by
    // some (3 or more homes): text.
    color: (n) => {
      const o = n.seen.map((s) => s.observer).filter((x) => obs.includes(x));
      return o.length === 1 ? homeColor(o[0]) : o.length >= N ? cssVar("--accent") : cssVar("--text");
    },
    // Label priority: home nodes, then nodes heard in the last hour, then
    // the rest by how recently they were heard.
    prio: (n) => (homeSet.has(String(n.name || "").toLowerCase()) ? 3 : now - n.last_seen < 3600 ? 2 : 1)
      + Math.max(0, Math.min(0.9, (n.last_seen - (now - 30 * 86400)) / (30 * 86400))),
  });
  const out = sp.outliers;
  const only = (x) => { const e = el("span", {}, `# only ${x}`); e.style.color = homeColor(x); return e; };
  const bar = el("div", { class: "toolbar meta" }, ...obs.map(only),
    N > 2 ? el("span", {}, "# some") : null, N > 1 ? el("span", { class: "acc" }, N > 2 ? `# all ${N}` : "# both") : null,
    `${m.all ? sp.valid.length : sp.inView.length} nodes shown.`);
  if (out.length) bar.append(el("button", { class: "btn ghost", onclick: () => { m.all = !m.all; m.fitted = false; renderMain(); } },
    m.all ? `Hide ${out.length} far away` : `${out.length} node${out.length > 1 ? "s" : ""} outside the view: include`));
  // Nodes that sent a position the filter rejects (0,0, out of range);
  // nodes that never sent one are not counted.
  const bad = sp.invalid.filter((n) => n.lat !== null && n.lat !== undefined).length;
  if (bad) bar.append(el("span", {}, `${bad} with an unusable position (0,0 or out of range) not shown.`));
  main.append(bar, m.root);
  if (out.length && !m.all) {
    main.append(el("div", { class: "section" }, "OUTSIDE THE VIEW"), el("div", { class: "outliers meta" },
      out.sort((x, y) => ML.distKm(sp.center, x) - ML.distKm(sp.center, y)).map((n) =>
        el("button", { class: "link", onclick: () => { S.sel = { key: n.key }; markCurrent(); renderMain(); } },
          `${n.name || n.key.slice(0, 8)} (${Math.round(ML.distKm(sp.center, n))} km)`))));
  }
  requestAnimationFrame(() => m.layout());
}

function mapWidget() {
  const tpl = S.mapTiles || "";
  const root = el("div", { class: "mapwrap", tabindex: "0", "aria-label": "Map of node locations. Drag to pan, wheel or +/- to zoom." });
  const tiles = el("div", { class: "tiles" });
  const cv = el("canvas", { class: "map" });
  const tipEl = el("div", { class: "maptip meta", hidden: true });
  const btn = (label, title, fn) => el("button", { class: "btn ghost mapbtn", title, "aria-label": title, onclick: fn }, label);
  const ctl = el("div", { class: "mapctl" },
    btn("+", "Zoom in", () => zoomAt(1, w / 2, h / 2)), btn("-", "Zoom out", () => zoomAt(-1, w / 2, h / 2)),
    btn("Fit", "Fit to nodes", () => fit()));
  const attr = el("div", { class: "mapattr meta" });
  let tplHost = "";
  try { tplHost = new URL(tpl.replace(/\{s\}/, "a").replace(/[{}]/g, "")).hostname; } catch (e) { tplHost = ""; }
  const isOsm = tplHost === "openstreetmap.org" || tplHost.endsWith(".openstreetmap.org");
  if (tpl) attr.append(isOsm
    ? el("a", { href: "https://www.openstreetmap.org/copyright", target: "_blank", rel: "noopener" }, "\u00a9 OpenStreetMap contributors")
    : "Map tiles: " + (tplHost || "custom"));
  root.append(tiles, cv, ctl, attr, tipEl);
  const g = cv.getContext("2d");
  const imgs = new Map();
  let w = 0, h = 0, data = null, marks = [], tilesOk = false, tileTimer = 0;
  const W = { fitted: false, all: false, view: null, root, setData, layout, draw };

  function setData(d) { data = d; }
  function layout() {
    const r = root.getBoundingClientRect();
    const nw = Math.max(200, Math.round(r.width)), nh = Math.max(200, Math.round(r.height));
    // Backing store at device pixels, drawn in CSS pixels, so markers
    // and labels are sharp on high-DPI screens.
    const dpr = window.devicePixelRatio || 1;
    if (nw !== w || nh !== h || cv.width !== Math.round(nw * dpr)) {
      w = nw; h = nh; cv.width = Math.round(w * dpr); cv.height = Math.round(h * dpr);
      cv.style.width = w + "px"; cv.style.height = h + "px";
      g.setTransform(dpr, 0, 0, dpr, 0, 0);
    }
    if (!W.fitted || !W.view) fit(); else draw();
  }
  function fit() {
    if (!data || !w) return;
    W.view = ML.fitView(data.fitTo, w, h, 32, MAP_MIN_Z, 15);
    W.fitted = true; draw();
  }
  // Top-left of the viewport in world pixels at the current zoom.
  function origin() {
    const c = ML.project(W.view.lat, W.view.lon, W.view.z);
    return { x: c.x - w / 2, y: c.y - h / 2 };
  }
  function setCenterWorld(x, y) {
    const c = ML.unproject(x, y, W.view.z);
    W.view.lat = Math.max(-85, Math.min(85, c.lat)); W.view.lon = ((c.lon + 540) % 360) - 180;
  }
  function zoomAt(dz, sx, sy) {
    const z0 = W.view.z, z1 = Math.max(MAP_MIN_Z, Math.min(MAP_MAX_Z, z0 + dz));
    if (z1 === z0) return;
    const o = origin(), k = Math.pow(2, z1 - z0);
    const px = (o.x + sx) * k, py = (o.y + sy) * k;
    W.view.z = z1; setCenterWorld(px - sx + w / 2, py - sy + h / 2); draw();
  }
  function panBy(dx, dy) {
    const c = ML.project(W.view.lat, W.view.lon, W.view.z);
    setCenterWorld(c.x - dx, c.y - dy); draw();
  }

  // Tiles: only the ones in view, at the nearest integer zoom, scaled for
  // fractional zoom. Updates are throttled to one per 150 ms while the
  // user pans or zooms; the browser cache serves revisited tiles.
  function updateTiles() {
    tileTimer = 0;
    if (!tpl || !W.view) return;
    const tz = Math.max(0, Math.min(MAP_MAX_Z, Math.round(W.view.z)));
    const sc = Math.pow(2, W.view.z - tz), ts = ML.TILE * sc;
    const c = ML.project(W.view.lat, W.view.lon, tz);
    const ox = c.x * sc - w / 2, oy = c.y * sc - h / 2, n = Math.pow(2, tz);
    const want = new Set();
    for (let ty = Math.max(0, Math.floor(oy / ts)); ty <= Math.min(n - 1, Math.floor((oy + h) / ts)); ty++)
      for (let tx = Math.floor(ox / ts); tx <= Math.floor((ox + w) / ts); tx++) {
        const wx = ((tx % n) + n) % n, key = `${tz}/${wx}/${ty}`;
        let im = imgs.get(key + "@" + tx);
        if (!im) {
          im = el("img", { alt: "", draggable: "false", referrerpolicy: "strict-origin-when-cross-origin", decoding: "async" });
          im.onload = () => {
            im.classList.add("ok");
            // First tile in: redraw so the grid fallback gives way to the map.
            if (!tilesOk) { tilesOk = true; draw(); }
          };
          im.onerror = () => im.classList.add("bad");
          im.src = ML.tileUrl(tpl, tz, wx, ty);
          imgs.set(key + "@" + tx, im); tiles.append(im);
        }
        want.add(key + "@" + tx);
        im.style.transform = `translate(${Math.round(tx * ts - ox)}px, ${Math.round(ty * ts - oy)}px)`;
        im.style.width = im.style.height = Math.ceil(ts) + "px";
      }
    for (const [k, im] of imgs) if (!want.has(k)) { im.remove(); imgs.delete(k); }
  }
  function scheduleTiles() { if (!tileTimer) tileTimer = setTimeout(updateTiles, imgs.size ? 150 : 0); }

  function draw() {
    if (!W.view || !data) return;
    scheduleTiles();
    const o = origin();
    g.clearRect(0, 0, w, h);
    if (!tilesOk) {
      g.fillStyle = cssVar("--s1"); g.fillRect(0, 0, w, h);
      g.fillStyle = cssVar("--line");
      for (let x = 0; x < w; x += 40) g.fillRect(x, 0, 1, h);
      for (let y = 0; y < h; y += 40) g.fillRect(0, y, w, 1);
    }
    if (data.links) {
      // Links of the graph view (Nodes > Graph, Map layout), under the markers.
      for (const l of data.links) {
        const p = ML.project(l.a.lat, l.a.lon, W.view.z), q = ML.project(l.b.lat, l.b.lon, W.view.z);
        g.strokeStyle = l.color; g.lineWidth = l.s.width; g.globalAlpha = l.s.alpha; g.setLineDash(l.s.dash ? [5, 4] : []);
        g.beginPath(); g.moveTo(p.x - o.x, p.y - o.y); g.lineTo(q.x - o.x, q.y - o.y); g.stroke();
      }
      g.globalAlpha = 1; g.setLineDash([]);
    }
    const items = data.nodes.map((n) => {
      const p = ML.project(n.lat, n.lon, W.view.z);
      return { x: Math.round(p.x - o.x), y: Math.round(p.y - o.y), prio: data.prio(n), n };
    }).filter((it) => it.x > -40 && it.y > -40 && it.x < w + 40 && it.y < h + 40);
    // Lowest priority first, so higher-priority markers are drawn on top.
    items.sort((p, q) => p.prio - q.prio);
    // Below zoom 12 markers closer than 10 px merge into a count bubble
    // (unless the view turns clustering off with cluster: false).
    const groups = data.cluster !== false && W.view.z < 12 ? ML.cluster(items, 10)
      : items.map((it) => ({ x: it.x, y: it.y, members: [it] }));
    g.font = "11px " + MONO_FONT; g.textBaseline = "top";
    marks = [];
    const obstacles = [], labels = [];
    for (const c of groups) {
      if (c.members.length > 1) {
        const t = String(c.members.length), tw = Math.ceil(g.measureText(t).width) + 8;
        const box = { x: c.x - tw / 2, y: c.y - 8, w: tw, h: 16 };
        marks.push({ box, c }); obstacles.push({ ...box, owner: c });
      } else {
        const it = c.members[0];
        const r = data.radius ? data.radius(it.n) : data.dot || 3;
        const box = { x: c.x - r, y: c.y - r, w: 2 * r, h: 2 * r };
        marks.push({ box, c }); obstacles.push({ ...box, owner: c });
        const name = data.label ? data.label(it.n) : it.n.name || it.n.key.slice(0, 6);
        if (!name) continue;
        // Right of the marker, or left of it when that would leave the canvas.
        const lw = Math.ceil(g.measureText(name).width) + 4, lx = c.x + r + 3;
        labels.push({ x: lx + lw > w && c.x - r - 3 - lw > 0 ? c.x - r - 3 - lw : lx, y: c.y - 7, w: lw, h: 14, prio: it.prio, owner: c, name });
      }
    }
    for (const mk of marks) {
      const { box, c } = mk;
      if (c.members.length > 1) {
        g.fillStyle = cssVar("--accent-deep"); g.fillRect(box.x, box.y, box.w, box.h);
        g.fillStyle = cssVar("--ink"); g.fillRect(box.x, box.y, 1, 1); g.fillRect(box.x + box.w - 1, box.y, 1, 1);
        g.fillRect(box.x, box.y + box.h - 1, 1, 1); g.fillRect(box.x + box.w - 1, box.y + box.h - 1, 1, 1);
        g.fillStyle = cssVar("--text"); g.fillText(String(c.members.length), box.x + 4, box.y + 2);
      } else {
        g.fillStyle = cssVar("--ink"); g.fillRect(box.x - 1, box.y - 1, box.w + 2, box.h + 2);
        g.fillStyle = data.color(c.members[0].n); g.fillRect(box.x, box.y, box.w, box.h);
        const ring = data.ring && data.ring(c.members[0].n);
        if (ring) { g.strokeStyle = ring; g.lineWidth = 2; g.strokeRect(box.x - 3, box.y - 3, box.w + 6, box.h + 6); }
      }
    }
    for (const l of ML.declutter(labels, obstacles)) {
      g.fillStyle = cssVar("--ink"); g.fillRect(l.x, l.y, l.w, l.h);
      g.fillStyle = l.prio >= 3 ? cssVar("--accent") : cssVar("--text"); g.fillText(l.name, l.x + 2, l.y + 1);
    }
  }
  function hitAt(x, y) {
    let best = null, bd = 1e9;
    for (const mk of marks) {
      const b = mk.box, dx = Math.max(b.x - x, 0, x - (b.x + b.w)), dy = Math.max(b.y - y, 0, y - (b.y + b.h));
      const d = Math.max(dx, dy);
      // <= so that among equally close marks the one drawn last (on top) wins.
      if (d <= 5 && d <= bd) { bd = d; best = mk.c; }
    }
    return best;
  }
  function local(e) { const r = cv.getBoundingClientRect(); return [e.clientX - r.left, e.clientY - r.top]; }
  function showTip(c, x, y) {
    if (!c) { tipEl.hidden = true; return; }
    if (data.tip && c.members.length === 1) {
      tipEl.textContent = data.tip(c.members[0].n);
      tipEl.hidden = false;
      tipEl.style.left = Math.min(x + 12, w - 360) + "px"; tipEl.style.top = Math.min(y + 12, h - 90) + "px";
      return;
    }
    const names = c.members.slice().sort((p, q) => q.prio - p.prio).map((it) => it.n.name || it.n.key.slice(0, 8));
    tipEl.textContent = names.slice(0, 8).join("\n") + (names.length > 8 ? `\nand ${names.length - 8} more` : "")
      + (c.members.length > 1 ? "\nclick to zoom in" : "");
    tipEl.hidden = false;
    tipEl.style.left = Math.min(x + 12, w - 160) + "px"; tipEl.style.top = Math.min(y + 12, h - 40) + "px";
  }

  // Pointer input: one pointer drags, two pinch. A press that moved less
  // than 4 px is a click.
  const ptrs = new Map();
  let moved = 0, pinch = null;
  cv.addEventListener("pointerdown", (e) => {
    cv.setPointerCapture(e.pointerId); ptrs.set(e.pointerId, local(e)); moved = 0;
    if (ptrs.size === 2) { const [p, q] = [...ptrs.values()]; pinch = Math.hypot(p[0] - q[0], p[1] - q[1]); }
  });
  cv.addEventListener("pointermove", (e) => {
    const cur = local(e);
    if (!ptrs.has(e.pointerId)) { showTip(hitAt(...cur), ...cur); return; }
    const prev = ptrs.get(e.pointerId); ptrs.set(e.pointerId, cur);
    if (ptrs.size === 1) {
      moved += Math.abs(cur[0] - prev[0]) + Math.abs(cur[1] - prev[1]);
      if (moved > 4) { tipEl.hidden = true; panBy(cur[0] - prev[0], cur[1] - prev[1]); }
    } else if (ptrs.size === 2 && pinch) {
      const [p, q] = [...ptrs.values()], d = Math.hypot(p[0] - q[0], p[1] - q[1]);
      moved = 99;
      if (d > 0) { zoomAt(Math.log2(d / pinch), (p[0] + q[0]) / 2, (p[1] + q[1]) / 2); pinch = d; }
    }
  });
  const up = (e) => {
    const was = ptrs.has(e.pointerId); ptrs.delete(e.pointerId);
    if (ptrs.size < 2) pinch = null;
    if (!was || moved > 4 || e.type === "pointercancel") return;
    const [x, y] = local(e), c = hitAt(x, y);
    if (!c) return;
    if (c.members.length > 1) zoomAt(2, c.x, c.y);
    else if (data.onClick) data.onClick(c.members[0].n, x, y);
    else { S.sel = { key: c.members[0].n.key }; markCurrent(); renderMain(); }
  };
  cv.addEventListener("pointerup", up); cv.addEventListener("pointercancel", up);
  cv.addEventListener("pointerleave", () => { tipEl.hidden = true; });
  cv.addEventListener("wheel", (e) => {
    e.preventDefault();
    const [x, y] = local(e);
    zoomAt(Math.max(-1, Math.min(1, -e.deltaY / (e.deltaMode ? 3 : 120))) * 0.5, x, y);
  }, { passive: false });
  root.addEventListener("keydown", (e) => {
    const k = { "+": () => zoomAt(1, w / 2, h / 2), "=": () => zoomAt(1, w / 2, h / 2), "-": () => zoomAt(-1, w / 2, h / 2),
      ArrowLeft: () => panBy(60, 0), ArrowRight: () => panBy(-60, 0), ArrowUp: () => panBy(0, 60), ArrowDown: () => panBy(0, -60), f: fit }[e.key];
    if (k && e.target === root) { e.preventDefault(); k(); }
  });
  new ResizeObserver(() => { if (root.isConnected) layout(); }).observe(root);
  return W;
}

// ---------------------------------------------------------------- graph
// Nodes > Graph: who relays for whom, from the paths of heard ADVERTs
// (/api/graph, see build_graph in homehub.py). One canvas; the layout
// maths, bridges and link styling are in graph_logic.js.

const GL = window.GraphLogic;
const GRAPH_KEY = "homehub.graph", GRAPH_POS_KEY = "homehub.graphpos";
// The defaults show the backbone: chat nodes folded into a count on
// their repeater, the 30 busiest links plus each node's link towards a
// home node, no uncertain links. With everything on, the graph of a
// busy mesh is too dense to read.
const GRAPH_DEFAULTS = { layout: "force", days: 7, chat: false, unknown: true, links: "auto", uncshow: false, unc: "opacity", ring: "" };
const GRAPH_TOP_LINKS = 30, GRAPH_BUSIEST = 8, GRAPH_AUTO_NODES = 150;
const graphPrefs = () => Object.assign({}, GRAPH_DEFAULTS, storedMap(GRAPH_KEY));
function setGraphPref(k, v) { const m = storedMap(GRAPH_KEY); m[k] = v; storeMap(GRAPH_KEY, m); }
// Marker colour and legend name per ADVERT role.
const GRAPH_ROLES = [[2, "repeater", () => cssVar("--accent")], [3, "room server", () => "#ABA6FF"],
  [1, "client", () => "#82C8FF"], [4, "sensor", () => "#C2E870"]];
function graphNodeColor(n) {
  if (n.kind === "home") return homeColor(n.name);
  const r = GRAPH_ROLES.find((x) => x[0] === n.role);
  return r ? r[2]() : cssVar("--muted");
}
// Link colour: SNR step 0..8 from red over amber to the accent, grey when no SNR is known.
function graphSnrColor(step) {
  if (step < 0) return cssVar("--muted");
  const k = step / 8;
  return k < 0.5 ? mix(cssVar("--red"), cssVar("--amber"), k * 2) : mix(cssVar("--amber"), cssVar("--accent"), (k - 0.5) * 2);
}
const graphName = (n) => (n.kind === "unknown" ? "unknown " + n.id.slice(1) : n.name || n.id.slice(0, 8));

// Tooltip rows of a node. dist: hop distance per home node index.
function graphNodeTip(g, i, dist) {
  const n = g.nodes[i], out = [graphName(n)];
  if (n.kind === "unknown") out.push(`path hash ${n.id.slice(1)}: no known repeater has a key that starts with it`);
  else out.push(`${n.kind === "home" ? "home node" : ROLES[n.role] || "?"}${n.key || n.kind === "node" ? " | " + (n.key || n.id).slice(0, 8) : ""}`
    + (n.last_seen ? ` | heard ${ago(n.last_seen)}` : ""));
  const hops = g.homes.filter((h) => h !== i && dist[h] && dist[h][i] > 0).map((h) => `${dist[h][i]} to ${g.nodes[h].name}`);
  if (hops.length) out.push("hops: " + hops.join(", "));
  else if (n.kind !== "home") out.push("no path to a home node with these filters");
  out.push(n.kind === "home" ? `${n.heard} adverts heard` + (n.adverts ? `, ${n.adverts} of its own heard by others` : "")
    : `${n.adverts} adverts heard, on the path of ${fmtN(n.relayed)} packets`);
  if (n.bridge) out.push(`bridge: ${n.bridge} node${n.bridge > 1 ? "s" : ""} reach${n.bridge > 1 ? "" : "es"} the homes only through it`);
  if (n.folded) out.push(`${n.folded} chat node${n.folded > 1 ? "s" : ""} last heard through it: ${n.foldedNames.slice(0, 5).join(", ")}${n.folded > 5 ? ", ..." : ""}`);
  return out;
}
function graphLinkTip(g, l) {
  const out = [`${graphName(g.nodes[l.a])} <-> ${graphName(g.nodes[l.b])}`, `${l.packets} packet${l.packets > 1 ? "s" : ""}`
    + (l.cert < 0.999 ? `, uncertain: share ${fmtN(l.weight)} (${Math.round(l.cert * 100)}% each)` : "")
    + (l.show ? "" : " | not drawn with these filters")];
  if (l.snr !== null && l.snr !== undefined) out.push(`SNR ${db(l.snr)} at the home node`);
  if (l.last) out.push(`last ${ago(l.last)}`);
  return out;
}

async function renderGraph(main) {
  $("title").textContent = "Network graph";
  const P = graphPrefs();
  const j = await api("/api/graph?days=" + P.days);
  const auto = P.links === "auto";
  const g = GL.prepare(j, { fold: !P.chat, hideUnknown: !P.unknown, top: auto ? GRAPH_TOP_LINKS : 0, minPackets: auto ? 1 : +P.links || 1,
    maxNodes: auto ? GRAPH_AUTO_NODES : 0, minNode: auto ? 1 : +P.links || 1, hideUncertain: !P.uncshow });
  const nb = GL.bridges(g).length;
  const dist = {};
  for (const h of g.homes) dist[h] = GL.hopsFrom(g, [h]);
  const set = (k, v) => { setGraphPref(k, v); renderMain(); };
  const segs = (label, key, items) => el("span", { class: "segs", role: "group", "aria-label": label },
    el("span", { class: "meta" }, label + " "),
    items.map(([v, t, title]) => el("button", { type: "button", class: "seg" + (P[key] === v ? " on" : ""), title: title || null,
      "aria-pressed": P[key] === v ? "true" : "false", onclick: () => set(key, v) }, t)));
  const check = (label, key, title) => {
    const inp = el("input", { type: "checkbox", checked: !!P[key], onchange: (e) => set(key, e.target.checked) });
    return el("label", { class: "meta gcheck", title }, inp, " " + label);
  };
  const ringHome = g.homes.find((h) => g.nodes[h].name === P.ring) ?? g.homes[0];
  const bar = el("div", { class: "toolbar" },
    segs("Layout", "layout", [["force", "Force", "Force-directed: linked nodes pull together"],
      ["map", "Map", "Nodes that advertise a location, on the map"], ["rings", "Hops", "Rings of 1, 2, 3 hops around one home node"],
      ["hashes", "Hashes", "Rings of path hashes: ring 1 is the last hop before the home nodes, 256 slots per ring"]]),
    el("select", { "aria-label": "Window", onchange: (e) => set("days", +e.target.value) },
      [1, 7, 30].map((d) => el("option", { value: d, selected: P.days === d }, `${d} day${d > 1 ? "s" : ""}`))),
    P.layout === "rings" && g.homes.length > 1 ? el("select", { "aria-label": "Rings around", onchange: (e) => set("ring", e.target.value) },
      g.homes.map((h) => el("option", { value: g.nodes[h].name, selected: h === ringHome }, "around " + g.nodes[h].name))) : null,
    check("Chat nodes", "chat", "Show clients and sensors as nodes of their own. Off: each is counted on the node it was last heard through"),
    check("Unknown hops", "unknown", "Show path hashes that no known repeater matches"),
    el("label", { class: "meta" }, "Links ",
      el("select", { "aria-label": "Which links and nodes are drawn",
        title: `n+ packets: links seen in at least n ADVERTs, and the nodes that have one. Busiest: the ${GRAPH_TOP_LINKS} links with the most packets, and at most about ${GRAPH_AUTO_NODES} nodes. Each node's link towards a home node is always drawn`,
        onchange: (e) => set("links", e.target.value === "auto" ? "auto" : +e.target.value) },
        [["auto", `busiest ${GRAPH_TOP_LINKS}`], [1, "all"], [2, "2+ packets"], [5, "5+ packets"], [10, "10+ packets"], [25, "25+ packets"], [100, "100+ packets"]]
          .map(([v, t]) => el("option", { value: v, selected: P.links === v }, t)))),
    check("Uncertain links", "uncshow", "Draw links through a hop that several repeaters match. Off: only for the node under the pointer or in focus"),
    P.uncshow ? segs("as", "unc", [["opacity", "opacity", "A link through a hop with n candidates is drawn at 1/n opacity"],
      ["thickness", "thickness", "Full opacity; the width alone shows the 1/n share"]]) : null,
    P.layout === "force" ? el("button", { class: "btn ghost", title: "Forget stored positions and pins, lay the graph out again",
      onclick: () => { storeMap(GRAPH_POS_KEY, {}); if (S.graphW) S.graphW.reset(); renderMain(); } }, "Reset layout") : null);
  const m = j.meta;
  const info = el("div", { class: "meta" }, `${g.nodes.length} nodes${g.folded ? ` (+${g.folded} chat nodes counted on them)` : ""}, ${g.shown.length} of ${g.links.length} links drawn, ${nb} bridge${nb === 1 ? "" : "s"} from ${m.packets} adverts in ${P.days} d. `
    + (g.hidden ? `${g.hidden} nodes without a link of ${g.minNode}+ packets are left out (Links: all shows them). ` : "")
    + (m.hops ? `${m.hops} hops on their paths: ${m.ambiguous} with several candidates, ${m.unknown} unknown.` : "No relayed adverts yet.")
    + (m.truncated ? ` ${m.truncated} paths had more than ${j.max_combos} candidate pairs on a link; the least recently heard candidates are not drawn.` : ""));
  const sw = (cls, color, text) => { const s = el("span", { class: "gsw " + cls }); if (color) s.style.setProperty("--c", color); return el("span", {}, s, text); };
  const legend = el("div", { class: "legend meta glegend" },
    g.homes.map((h) => sw("home", homeColor(g.nodes[h].name), g.nodes[h].name)),
    GRAPH_ROLES.map(([, name, col]) => sw("", col(), name)), sw("unk", null, "unknown hop"), sw("bridge", null, "bridge: others reach the homes only through it (thin ring: one node)"),
    el("span", {}, [0, 2, 4, 6, 8].map((s) => sw("snr", graphSnrColor(s), "")), "SNR -10..+10 dB"), sw("snr", graphSnrColor(-1), "no SNR"),
    sw("dash", null, P.unc === "thickness" ? "uncertain hop: width = packets / candidates" : "uncertain hop: opacity = 1 / candidates"),
    g.folded ? el("span", {}, el("span", { class: "gbadge" }, "x3"), "chat nodes last heard through it") : null,
    P.layout === "rings" ? el("span", {}, el("span", { class: "gbadge" }, "+14"), "leaves of one relay, click to expand") : null,
    el("span", {}, "width = packets, size = activity"),
    P.layout !== "map" ? el("span", {}, "click: focus, double click: node page") : null);
  if (P.layout === "hashes") {
    const agg = GL.hashAggregate(j.hpaths, null);
    const [lay, win] = [bar.children[0], bar.children[1]], hbar = el("div", { class: "toolbar" }, lay, win);
    if (!agg.paths.length) { main.append(hbar, el("div", { class: "empty" }, "No heard advert with a relayed path in this window.")); return; }
    const hw = S.graphHash || (S.graphHash = hashWidget());
    hw.setData(agg, j.hnames || {}, j.homes);
    const obs = agg.paths.reduce((a, p) => a + p.n, 0);
    const hinfo = el("div", { class: "meta" }, `${agg.paths.length} distinct paths from ${obs} relayed adverts in ${P.days} d, up to ${agg.rings} hops. `
      + "Ring 1 is the repeater the home node heard the advert from, ring 2 the one before it, and so on. A slot is the first byte of the hop hash, so one slot can stand for several repeaters.");
    const hleg = el("div", { class: "legend meta glegend" }, el("span", {}, "line width and opacity = adverts on that path (log scale), dot size = adverts through the slot"),
      el("span", {}, "hover, tap or arrow keys: the names a slot can stand for, and its paths"));
    main.append(el("div", { class: "scroll gscroll" }, hbar, hinfo, hw.root, hleg));
    requestAnimationFrame(() => hw.layout());
    return;
  }
  const names = GL.labelSet(g, GRAPH_BUSIEST);
  if (!g.links.length && !g.folded) {
    main.append(bar, el("div", { class: "empty" }, j.links.length ? "No link passes these filters." : "No heard advert with a path in this window. Turn on `log nodes on` on a home node."));
    return;
  }
  const styles = g.links.map((l) => GL.linkStyle(l, g.maxWeight, P.unc));
  if (P.layout === "map") {
    const located = g.nodes.filter((n) => ML.validPos(n.lat, n.lon));
    if (!located.length) { main.append(bar, el("div", { class: "empty" }, "No node in this graph has sent a usable location.")); return; }
    const mw = S.graphMap || (S.graphMap = mapWidget());
    const sp = ML.splitOutliers(located, g.homes.map((h) => g.nodes[h].name));
    const idx = new Map(g.nodes.map((n, i) => [n, i]));
    mw.setData({ nodes: located, fitTo: sp.inView, cluster: false, color: graphNodeColor,
      radius: (n) => GL.nodeRadius(n, g.maxAct), ring: (n) => (n.bridge > 1 ? cssVar("--red") : null),
      label: (n) => (names.has(idx.get(n)) ? graphName(n) + (n.folded ? " x" + n.folded : "") : ""),
      // 3 and up is a home node to the map widget (accent-coloured name).
      prio: (n) => (n.kind === "home" ? 3 : n.bridge ? 2 : names.has(idx.get(n)) ? 1 : 0) + Math.min(0.9, n.act / (g.maxAct || 1)),
      tip: (n) => graphNodeTip(g, idx.get(n), dist).join("\n"),
      onClick: (n) => { if (n.kind !== "unknown" && (n.key || n.kind === "node")) { S.sel = { key: n.key || n.id }; markCurrent(); renderMain(); } },
      links: g.links.map((l, i) => ({ a: g.nodes[l.a], b: g.nodes[l.b], s: styles[i], color: graphSnrColor(GL.snrStep(l.snr)), show: l.show }))
        .filter((l) => l.show && ML.validPos(l.a.lat, l.a.lon) && ML.validPos(l.b.lat, l.b.lon)) });
    info.append(` ${located.length} of ${g.nodes.length} nodes have a location; the others and their links are not on the map.`);
    main.append(el("div", { class: "scroll gscroll" }, bar, info, mw.root, legend));
    requestAnimationFrame(() => mw.layout());
    return;
  }
  const w = S.graphW || (S.graphW = graphWidget());
  w.setGraph(g, { layout: P.layout, home: ringHome, styles, dist, names, unc: P.unc, uncAll: P.uncshow });
  main.append(el("div", { class: "scroll gscroll" }, bar, info, w.root, w.detail, legend));
  requestAnimationFrame(() => w.layout());
}

// The canvas of the Force and Hops layouts. Kept in S.graphW across
// refreshes, like the map widget, so pan, zoom and a running layout
// survive them. Positions are world units; view maps them to the screen.
function graphWidget() {
  const root = el("div", { class: "mapwrap graphwrap", tabindex: "0",
    "aria-label": "Network graph. Drag to pan, wheel or +/- to zoom, drag a node to pin it, click a node to focus on it, Escape to leave the focus, double click to open the node." });
  const cv = el("canvas", { class: "map" });
  const btn = (label, title, fn) => el("button", { class: "btn ghost mapbtn", title, "aria-label": title, onclick: fn }, label);
  const note = el("div", { class: "mapattr meta" });
  // Shown while a node is in focus: its name, a way to its page and a way out.
  const fname = el("span", {});
  const fbar = el("div", { class: "gfocus", hidden: true }, fname,
    el("button", { class: "btn ghost", onclick: () => open(focus) }, "Open"),
    el("button", { class: "btn ghost", title: "Leave the focus (Esc)", "aria-label": "Leave the focus", onclick: () => setFocus(-1) }, "x"));
  const ctl = el("div", { class: "mapctl" }, btn("+", "Zoom in", () => zoomAt(1.4, w / 2, h / 2)),
    btn("-", "Zoom out", () => zoomAt(1 / 1.4, w / 2, h / 2)), btn("Fit", "Fit to the graph", () => { view.touched = false; fit(); }));
  root.append(cv, fbar, ctl, note);
  const c = cv.getContext("2d");
  let w = 0, h = 0, g = null, o = null, sim = null, pos = null, rings = null, batches = [], vis = [], raf = 0, hover = null, kind = "";
  // Hops layout: clusters of leaves (see GL.ringLayout), hidden[i] set
  // for a node folded into one, and the ids of the relays whose cluster
  // was clicked open (kept until the layout or its home node changes).
  let clusters = [], hidden = new Uint8Array(0);
  const expanded = new Set();
  // focus: index of the node in focus (-1: none), fs: what it lights up.
  let focus = -1, fs = null;
  const view = { x: 0, y: 0, k: 1, touched: false };
  // The details of the node in focus, shown below the canvas (a tooltip
  // would cover the very thing a tap on a phone just brought out).
  const detail = el("div", { class: "meta gdetail", hidden: true });
  const W = { root, detail, setGraph, layout, draw, reset, setFocus, view, settled: true, ticks: 0 };

  function reset() { sim = null; kind = ""; view.touched = false; expanded.clear(); }
  const running = () => !!(sim && !sim.done);
  function setGraph(graph, opts) {
    g = W.graph = graph; o = opts; hover = null;
    // The focus follows its node through a refresh or a filter change.
    setFocus(W.focusId ? g.nodes.findIndex((nd) => nd.id === W.focusId) : -1, true);
    let tree = null;
    const kindNow = o.layout + (o.layout === "rings" ? o.home : "");
    if (kind !== kindNow) expanded.clear();
    hidden = new Uint8Array(g.nodes.length);
    if (o.layout === "rings") {
      const r = GL.ringLayout(g, o.home, expanded);
      pos = r; rings = r.rings; sim = null; W.settled = true; tree = r.parent;
      clusters = r.clusters;
      r.member.forEach((m, i) => { if (m >= 0) hidden[i] = 1; });
    } else {
      rings = null; clusters = [];
      const st = storedMap(GRAPH_POS_KEY), sig = GL.signature(g);
      // A layout that is still running goes on: untouched when the
      // refresh brought the same nodes and links (so the result does
      // not depend on when a refresh happened), else from where it is.
      if (running() && sim.sig === sig) sim.g = g;
      else sim = GL.layoutInit(g, running() ? GL.layoutStore(sim, Object.assign({}, st)) : st, running() ? { alpha: sim.alpha, ticks: sim.ticks } : null);
      sim.sig = sig;
      pos = sim; W.settled = sim.done;
      if (!sim.done && !raf) raf = requestAnimationFrame(tick);
    }
    // Links that look the same are stroked as one path. In the Hops
    // layout the links that are not part of the tree (parent to child)
    // are faint, so the rings stay readable. Uncertain links (a hop with
    // several candidates) are only drawn when asked for ("Uncertain
    // links"); otherwise only those of the node in focus or under the
    // pointer are. Links of nodes folded into a cluster are not drawn.
    const by = new Map();
    vis = [];
    g.links.forEach((l, i) => {
      const s = o.styles[i], step = GL.snrStep(l.snr), faint = tree && tree[l.a] !== l.b && tree[l.b] !== l.a;
      l.s = s;
      if (!l.show && (!tree || faint)) return;
      if (hidden[l.a] || hidden[l.b] || (s.dash && !o.uncAll)) return;
      vis.push(l);
      const alpha = faint ? Math.round(s.alpha * 25) / 100 : s.alpha, key = `${step}|${s.width}|${alpha}|${s.dash}`;
      let b = by.get(key);
      if (!b) by.set(key, b = { color: graphSnrColor(step), s: faint ? Object.assign({}, s, { alpha }) : s, links: [] });
      b.links.push(l);
    });
    // Faint links first, so the certain ones are drawn on top.
    batches = [...by.values()].sort((p, q) => p.s.alpha - q.s.alpha || p.s.width - q.s.width);
    if (kind !== kindNow) { kind = kindNow; view.touched = false; }
    // Size and first paint follow in layout(), once the widget is on the page.
    if (!root.isConnected) { W.shown = false; return; }
    if (!view.touched) fit(running()); else draw(running());
  }
  // The layout runs in slices of a few milliseconds per frame, so the
  // page stays responsive while it settles; then it stops.
  function tick() {
    raf = 0;
    if (!sim || sim.done || !root.isConnected) return;
    const t0 = performance.now();
    do GL.layoutStep(sim, 2); while (!sim.done && performance.now() - t0 < 6);
    W.ticks = sim.ticks;
    if (sim.done) { savePos(); W.settled = true; }
    if (!view.touched) fit(!sim.done); else draw(!sim.done);
    if (!sim.done) raf = requestAnimationFrame(tick);
  }
  function savePos() { storeMap(GRAPH_POS_KEY, GL.layoutStore(sim, storedMap(GRAPH_POS_KEY))); }
  function layout() {
    const r = root.getBoundingClientRect();
    const nw = Math.max(200, Math.round(r.width)), nh = Math.max(200, Math.round(r.height));
    const dpr = window.devicePixelRatio || 1, resized = nw !== w || nh !== h || cv.width !== Math.round(nw * dpr);
    if (resized) {
      w = nw; h = nh; cv.width = Math.round(w * dpr); cv.height = Math.round(h * dpr);
      cv.style.width = w + "px"; cv.style.height = h + "px";
      c.setTransform(dpr, 0, 0, dpr, 0, 0);
    }
    // Opening the view: the quick picture first, the full one right after.
    const first = !W.shown; W.shown = true;
    if (resized || first) measureOverlays();
    if (resized || first) { if (!view.touched) fit(running() || first); else draw(running() || first); }
    if (running() && !raf) raf = requestAnimationFrame(tick);
  }
  function fit(moving) {
    if (!g || !pos || !w) return;
    let x0 = 1e9, x1 = -1e9, y0 = 1e9, y1 = -1e9;
    for (let i = 0; i < g.nodes.length; i++) { x0 = Math.min(x0, pos.x[i]); x1 = Math.max(x1, pos.x[i]); y0 = Math.min(y0, pos.y[i]); y1 = Math.max(y1, pos.y[i]); }
    // 56 px on the right stay free for the zoom buttons.
    view.k = Math.max(0.03, Math.min(2, (w - 116) / Math.max(1, x1 - x0), (h - 60) / Math.max(1, y1 - y0)));
    view.x = (x0 + x1) / 2 + 28 / view.k; view.y = (y0 + y1) / 2;
    draw(moving);
  }
  const sx = (x) => (x - view.x) * view.k + w / 2, sy = (y) => (y - view.y) * view.k + h / 2;
  function zoomAt(f, px, py) {
    const k = Math.max(0.03, Math.min(8, view.k * f)), wx = (px - w / 2) / view.k + view.x, wy = (py - h / 2) / view.k + view.y;
    view.k = k; view.x = wx - (px - w / 2) / k; view.y = wy - (py - h / 2) / k; view.touched = true; draw("view");
  }

  // Drawing. The picture without the hover highlight is kept in `base`
  // (an offscreen canvas): moving the pointer then only costs a copy
  // plus the few links and nodes that are highlighted. While the view
  // moves (pan, zoom, a running layout) the base is drawn "lite": no
  // dashes, which are several times slower to stroke than solid lines,
  // and fewer names; the full picture follows when it has been still
  // for a moment. A pan or zoom does not even redraw the base: the copy
  // is moved and scaled (bv is the view the base was drawn for), since
  // rasterising a few thousand translucent lines per frame is what
  // costs, not computing them.
  const base = document.createElement("canvas"), bc = base.getContext("2d");
  const widths = new Map(), basePos = new Map();
  const bv = { x: 0, y: 0, k: 0 };
  let liteTimer = 0, X = new Float32Array(0), Y = new Float32Array(0);
  const textW = (ctx, t) => { let v = widths.get(t); if (v === undefined) widths.set(t, v = Math.ceil(ctx.measureText(t).width) + 4); return v; };
  function marker(ctx, i) {
    const nd = g.nodes[i], r = GL.nodeRadius(nd, g.maxAct, view.k), x = Math.round(X[i] - r), y = Math.round(Y[i] - r), d = Math.round(2 * r);
    const ink = cssVar("--ink");
    if (nd.kind === "unknown") { ctx.strokeStyle = cssVar("--muted"); ctx.lineWidth = 1; ctx.fillStyle = ink; ctx.fillRect(x, y, d, d); ctx.strokeRect(x + 0.5, y + 0.5, d - 1, d - 1); }
    else { ctx.fillStyle = ink; ctx.fillRect(x - 1, y - 1, d + 2, d + 2); ctx.fillStyle = graphNodeColor(nd); ctx.fillRect(x, y, d, d); }
    // Bridges: a thin ring when one node depends on it, a heavy one for more.
    if (nd.bridge > 1) { ctx.strokeStyle = cssVar("--red"); ctx.lineWidth = 2; ctx.strokeRect(x - 3, y - 3, d + 6, d + 6); }
    else if (nd.bridge) { ctx.strokeStyle = cssVar("--red"); ctx.lineWidth = 1; ctx.strokeRect(x - 2.5, y - 2.5, d + 5, d + 5); }
    // A pinned node has a dot in the middle.
    if (pos.fixed && pos.fixed[i] === 2) { ctx.fillStyle = ink; ctx.fillRect(x + d / 2 - 1, y + d / 2 - 1, 2, 2); }
    return { x, y, d };
  }
  // A cluster of leaves: a box with "+n" on the spot where the leaves
  // would be. Its box is in canvas coordinates.
  function clusterBox(ctx, cl) {
    const t = "+" + cl.members.length, tw = textW(ctx, t) + 2, i = cl.members[0];
    return { x: Math.round(X[i] - tw / 2), y: Math.round(Y[i] - 7), w: tw, h: 14, t };
  }
  function drawCluster(ctx, cl, b) {
    ctx.fillStyle = cssVar("--s2"); ctx.fillRect(b.x, b.y, b.w, b.h);
    ctx.strokeStyle = cssVar("--muted"); ctx.lineWidth = 1; ctx.strokeRect(b.x + 0.5, b.y + 0.5, b.w - 1, b.h - 1);
    ctx.fillStyle = cssVar("--text"); ctx.fillText(b.t, b.x + 3, b.y + 1);
  }
  function clusterAt(x, y) {
    if (!W.X) return null;
    bc.font = "11px " + MONO_FONT;
    return clusters.find((cl) => { const b = clusterBox(bc, cl); return x >= b.x - 3 && x <= b.x + b.w + 3 && y >= b.y - 3 && y <= b.y + b.h + 3; }) || null;
  }
  function nameTag(ctx, l) {
    ctx.fillStyle = cssVar("--ink"); ctx.fillRect(l.x, l.y, l.w, l.h);
    const nd = g.nodes[l.owner];
    ctx.fillStyle = nd.kind === "home" ? cssVar("--accent") : nd.bridge ? cssVar("--red") : cssVar("--text");
    ctx.fillText(l.name, l.x + 2, l.y + 1);
  }
  // The name tag of node i for its marker m. With `count` (the node in
  // focus or under the pointer) a node with folded chat nodes carries
  // their count as "x3", which does not read as a hop count. The tag
  // gets its place in placeTags().
  function tagFor(ctx, i, m, prio, count) {
    const nd = g.nodes[i], name = graphName(nd) + (count && nd.folded ? " x" + nd.folded : "");
    return { x: 0, y: 0, w: textW(ctx, name), h: 14, prio, owner: i, name, m };
  }
  // Where a tag can go: right of its marker, left, above, below, then
  // the four corners, then the same a little further out.
  function tagSpots(l) {
    const m = l.m, cy = m.y + m.d / 2 - 7, cx = m.x + m.d / 2 - l.w / 2, r = m.x + m.d + 4, le = m.x - 4 - l.w, up = m.y - 17, dn = m.y + m.d + 3;
    // First where the tag already is in the picture underneath, so the
    // focus does not show a name twice (bright, and faded next to it).
    const was = basePos.get(l.owner);
    return (was ? [was] : []).concat([[r, cy], [le, cy], [cx, up], [cx, dn], [r, up], [r, dn], [le, up], [le, dn],
      [r + 12, cy], [le - 12, cy], [cx, up - 12], [cx, dn + 12], [r, up - 12], [r, dn + 12], [le, up - 12], [le, dn + 12]])
      .filter(([x, y]) => x >= 1 && y >= 1 && x + l.w <= w - 1 && y + l.h <= h - 1);
  }
  // Draws the tags in order of priority, each at the first spot where
  // it overlaps no marker and no tag drawn before it; a tag without
  // such a spot is skipped. A home node's tag (prio 1e6 and up) is
  // always drawn. fixed: tags that are drawn already.
  function placeTags(ctx, labels, obstacles, fixed) {
    const hit = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
    // The buttons and the focus bar lie over the canvas: no name under them.
    const kept = (fixed || []).concat(overlays()), n0 = kept.length;
    for (const l of labels.slice().sort((p, q) => q.prio - p.prio)) {
      const spots = tagSpots(l);
      const free = (soft) => spots.find(([x, y]) => { const b = { x, y, w: l.w, h: l.h };
        return !kept.some((k) => hit(k, b)) && !obstacles.some((ob) => ob.owner !== l.owner && !(soft && g.nodes[ob.owner].kind === "unknown") && hit(ob, b)); });
      // A name that is always shown may cover the small marker of an unknown hop.
      let at = free(false) || (l.prio >= 1e3 ? free(true) : null);
      // A home node's name is always drawn: over markers if it has to be, never over another name.
      if (!at && l.prio >= 1e6) at = spots.find(([x, y]) => !kept.some((k) => hit(k, { x, y, w: l.w, h: l.h }))) || spots[0] || [l.m.x + l.m.d + 4, l.m.y + l.m.d / 2 - 7];
      if (!at) continue;
      l.x = Math.round(at[0]); l.y = Math.round(at[1]); l.placed = true;
      kept.push(l);
    }
    const drawn = kept.slice(n0);
    for (let k = drawn.length - 1; k >= 0; k--) nameTag(ctx, drawn[k]);
    // The count of folded chat nodes on the corner of a marker without a
    // name, small and muted. Obstacles are markers, and clusters (owner -2).
    const named = new Set(kept.map((l) => l.owner));
    ctx.font = "9px " + MONO_FONT;
    for (const ob of obstacles) {
      const nd = ob.owner >= 0 ? g.nodes[ob.owner] : null;
      // Not for a single one: it is the common case and adds little (the
      // tooltip and the focus still tell).
      if (!nd || nd.folded < 2 || named.has(ob.owner)) continue;
      const t = "x" + nd.folded, tw = t.length * 6 + 3, box = { x: ob.x + ob.w - 3, y: ob.y - 6, w: tw, h: 10 };
      if (kept.some((k) => hit(k, box))) continue;
      ctx.fillStyle = cssVar("--ink"); ctx.fillRect(box.x, box.y, tw, 10);
      ctx.fillStyle = cssVar("--muted"); ctx.fillText(t, ob.x + ob.w - 1, ob.y - 5);
    }
    ctx.font = "11px " + MONO_FONT;
  }
  // Canvas areas covered by controls, as boxes in canvas coordinates.
  // Measured when the widget is sized and when the focus bar comes or
  // goes, not per draw: reading a box can force a page layout.
  let ovl = [];
  const overlays = () => ovl;
  function measureOverlays() {
    const r0 = cv.getBoundingClientRect();
    ovl = [ctl, fbar].filter((e) => !e.hidden).map((e) => { const r = e.getBoundingClientRect(); return { x: r.left - r0.left - 2, y: r.top - r0.top - 2, w: r.width + 4, h: r.height + 4, owner: -1 }; });
  }
  function stroke(ctx, l, width, lite) {
    ctx.lineWidth = width; ctx.setLineDash(l.s.dash && !lite ? [5, 4] : []);
    ctx.beginPath(); ctx.moveTo(X[l.a], Y[l.a]); ctx.lineTo(X[l.b], Y[l.b]); ctx.stroke();
  }
  function drawBase(lite) {
    const n = g.nodes.length, ctx = bc, dpr = cv.width / w;
    if (base.width !== cv.width || base.height !== cv.height) { base.width = cv.width; base.height = cv.height; }
    if (X.length !== n) { X = new Float32Array(n); Y = new Float32Array(n); }
    for (let i = 0; i < n; i++) { X[i] = sx(pos.x[i]); Y[i] = sy(pos.y[i]); }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.globalAlpha = 1; ctx.setLineDash([]);
    ctx.fillStyle = cssVar("--s1"); ctx.fillRect(0, 0, w, h);
    ctx.font = "11px " + MONO_FONT; ctx.textBaseline = "top";
    if (rings) {
      ctx.strokeStyle = cssVar("--line"); ctx.lineWidth = 1;
      for (const r of rings) { ctx.beginPath(); ctx.arc(sx(0), sy(0), r.r * view.k, 0, 2 * Math.PI); ctx.stroke(); }
    }
    for (const b of batches) {
      ctx.strokeStyle = b.color; ctx.lineWidth = b.s.width; ctx.globalAlpha = b.s.alpha;
      ctx.setLineDash(b.s.dash && !lite ? [5, 4] : []);
      ctx.beginPath();
      for (const l of b.links) {
        const ax = X[l.a], ay = Y[l.a], bx = X[l.b], by = Y[l.b];
        // Links that are wholly off one side of the canvas are skipped.
        if ((ax < 0 && bx < 0) || (ay < 0 && by < 0) || (ax > w && bx > w) || (ay > h && by > h)) continue;
        ctx.moveTo(ax, ay); ctx.lineTo(bx, by);
      }
      ctx.stroke();
    }
    ctx.globalAlpha = 1; ctx.setLineDash([]);
    // A cluster hangs from its relay by one thin line.
    if (clusters.length) {
      ctx.strokeStyle = cssVar("--muted"); ctx.lineWidth = 1; ctx.beginPath();
      for (const cl of clusters) { ctx.moveTo(X[cl.parent], Y[cl.parent]); ctx.lineTo(X[cl.members[0]], Y[cl.members[0]]); }
      ctx.stroke();
    }
    const labels = [], obstacles = [];
    // Unknown hops first, home nodes last, so what matters is on top.
    for (const pass of ["unknown", "node", "home"]) for (let i = 0; i < n; i++) {
      const nd = g.nodes[i];
      if (nd.kind !== pass || hidden[i] || X[i] < -20 || Y[i] < -20 || X[i] > w + 20 || Y[i] > h + 20) continue;
      const m = marker(ctx, i);
      obstacles.push({ x: m.x - 2, y: m.y - 2, w: m.d + 4, h: m.d + 4, owner: i });
      if (o.names.has(i)) labels.push(tagFor(ctx, i, m, o.names.get(i)));
    }
    for (const cl of clusters) {
      const b = clusterBox(ctx, cl);
      if (b.x + b.w < 0 || b.y + b.h < 0 || b.x > w || b.y > h) continue;
      drawCluster(ctx, cl, b);
      obstacles.push({ x: b.x, y: b.y, w: b.w, h: b.h, owner: -2 });
    }
    const ringTags = [];
    if (rings) for (const r of rings) {
      // Ring names at the top of each ring, over links and markers.
      const tw = textW(ctx, r.label) + 2, lx = Math.round(sx(0) - tw / 2), ly = Math.round(sy(-r.r)) - 7;
      ctx.fillStyle = cssVar("--s1"); ctx.fillRect(lx, ly, tw, 14); ctx.fillStyle = cssVar("--muted"); ctx.fillText(r.label, lx + 3, ly + 1);
      ringTags.push({ x: lx, y: ly, w: tw, h: 14, owner: -1 });
    }
    basePos.clear();
    placeTags(ctx, labels, obstacles, ringTags);
    for (const l of labels) if (l.placed) basePos.set(l.owner, [l.x, l.y]);
    W.X = X; W.Y = Y; bv.x = view.x; bv.y = view.y; bv.k = view.k;
  }
  // moving: true when the positions changed and will change again
  // (running layout, node drag), "view" for a pan or zoom step, "hover"
  // when only the highlight changed.
  function draw(moving) {
    if (!g || !pos || !w) return;
    const s = bv.k ? view.k / bv.k : 0;
    if (moving === "view" && s > 0.4 && s < 2.5 && !running()) {
      clearTimeout(liteTimer);
      liteTimer = setTimeout(() => { if (root.isConnected) draw(); }, 140);
      const dpr = cv.width / w;
      c.save(); c.setTransform(1, 0, 0, 1, 0, 0);
      c.fillStyle = cssVar("--s1"); c.fillRect(0, 0, cv.width, cv.height);
      c.drawImage(base, ((bv.x - view.x) * view.k + w / 2 * (1 - s)) * dpr, ((bv.y - view.y) * view.k + h / 2 * (1 - s)) * dpr, cv.width * s, cv.height * s);
      c.restore();
      return;
    }
    if (moving !== "hover") {
      drawBase(!!moving);
      clearTimeout(liteTimer);
      liteTimer = moving ? setTimeout(() => { if (root.isConnected && !running()) draw(); }, 140) : 0;
    }
    const near = focus < 0 && hover && hover.node >= 0 ? hover.node : -1;
    c.save(); c.setTransform(1, 0, 0, 1, 0, 0);
    if (focus >= 0 || near >= 0 || (hover && hover.link)) { c.fillStyle = cssVar("--s1"); c.fillRect(0, 0, cv.width, cv.height); c.globalAlpha = focus >= 0 ? 0.15 : near >= 0 ? 0.4 : 0.75; }
    c.drawImage(base, 0, 0);
    c.restore();
    c.globalAlpha = 1;
    c.font = "11px " + MONO_FONT; c.textBaseline = "top";
    if (focus >= 0 && fs) {
      // The node in focus, its neighbours and its paths to the homes
      // at full strength over the faded picture; every one is named.
      for (const l of fs.links) {
        if (hidden[l.a] || hidden[l.b]) continue;
        c.globalAlpha = o.unc === "thickness" || fs.path.has(l) ? 1 : Math.max(0.35, l.s.alpha);
        c.strokeStyle = graphSnrColor(GL.snrStep(l.snr)); stroke(c, l, l.s.width + (fs.path.has(l) ? 1.5 : 0.5), !!moving && moving !== "hover");
      }
      c.globalAlpha = 1; c.setLineDash([]);
      const labels = [], obstacles = [];
      for (const i of fs.nodes) {
        if (i === focus || hidden[i]) continue;
        const m = marker(c, i);
        obstacles.push({ x: m.x - 2, y: m.y - 2, w: m.d + 4, h: m.d + 4, owner: i });
        if (g.nodes[i].kind !== "unknown") labels.push(tagFor(c, i, m, g.nodes[i].kind === "home" ? 1e6 : g.nodes[i].act));
      }
      const m = marker(c, focus);
      c.strokeStyle = cssVar("--text"); c.lineWidth = 1; c.strokeRect(m.x - 5.5, m.y - 5.5, m.d + 11, m.d + 11);
      obstacles.push({ x: m.x - 6, y: m.y - 6, w: m.d + 12, h: m.d + 12, owner: focus });
      // The focused node's own tag is never skipped (prio above a home's).
      labels.push(tagFor(c, focus, { x: m.x - 5, y: m.y - 5, d: m.d + 10 }, 2e6, true));
      placeTags(c, labels, obstacles);
      if (hover && hover.node >= 0 && !fs.nodes.has(hover.node)) { const hm = marker(c, hover.node); placeTags(c, [tagFor(c, hover.node, hm, 1e6, true)], []); }
      else if (hover && hover.link && !fs.links.has(hover.link)) { c.strokeStyle = cssVar("--text"); stroke(c, hover.link, Math.max(2, hover.link.s.width)); c.setLineDash([]); }
    } else if (near >= 0) {
      // The node under the pointer with its links (also the ones that
      // are not drawn otherwise) and neighbours, at full strength.
      for (const [, l] of g.adj[near]) { if (hidden[l.a] || hidden[l.b]) continue; c.strokeStyle = graphSnrColor(GL.snrStep(l.snr)); stroke(c, l, l.s.width + 0.5); }
      c.setLineDash([]);
      for (const [j] of g.adj[near]) if (!hidden[j]) marker(c, j);
      const m = marker(c, near);
      placeTags(c, [tagFor(c, near, m, 1e6, true)], []);
    } else if (hover && hover.link) {
      const l = hover.link;
      c.strokeStyle = cssVar("--text"); stroke(c, l, Math.max(2, l.s.width));
      c.setLineDash([]); marker(c, l.a); marker(c, l.b);
    }
    note.textContent = sim && !sim.done ? "laying out..." : "";
  }

  // Puts node i in focus (-1: none). quiet: no redraw (the caller draws).
  function setFocus(i, quiet) {
    focus = i;
    fs = i >= 0 ? GL.focusSet(g, i, o.dist) : null;
    W.focusId = i >= 0 ? g.nodes[i].id : null;
    fbar.hidden = detail.hidden = i < 0;
    detail.replaceChildren(...(i >= 0 ? graphNodeTip(g, i, o.dist).slice(1).map((t) => el("div", {}, t)) : []));
    if (i >= 0) { const nd = g.nodes[i]; fname.textContent = graphName(nd); fbar.children[1].hidden = nd.kind === "unknown" || !(nd.key || nd.kind === "node"); }
    if (root.isConnected) measureOverlays();
    if (!quiet) draw("hover");
  }
  function nodeAt(x, y, slack) {
    let best = -1, bd = 1e9;
    if (!W.X) return best;
    for (let i = 0; i < g.nodes.length; i++) {
      if (hidden[i]) continue;
      const r = GL.nodeRadius(g.nodes[i], g.maxAct, view.k) + slack, d = Math.max(Math.abs(W.X[i] - x), Math.abs(W.Y[i] - y));
      if (d <= r && d - r <= bd) { bd = d - r; best = i; }
    }
    return best;
  }
  function linkAt(x, y) {
    let best = null, bd = 5;
    // Only links that are on screen: the drawn ones and those of the node in focus.
    for (const l of fs ? vis.concat([...fs.links].filter((k) => !vis.includes(k))) : vis) {
      const ax = W.X[l.a], ay = W.Y[l.a], dx = W.X[l.b] - ax, dy = W.Y[l.b] - ay, len = dx * dx + dy * dy || 1;
      const t = Math.max(0, Math.min(1, ((x - ax) * dx + (y - ay) * dy) / len)), d = Math.hypot(x - ax - t * dx, y - ay - t * dy);
      if (d < bd) { bd = d; best = l; }
    }
    return best;
  }
  function local(e) { const r = cv.getBoundingClientRect(); return [e.clientX - r.left, e.clientY - r.top]; }
  function showTip(e, x, y, slack) {
    if (!W.X) return -1;
    const i = nodeAt(x, y, slack), l = i < 0 ? linkAt(x, y) : null;
    const was = hover;
    hover = i >= 0 || l ? { node: i, link: l } : null;
    // HOVER.cv: dropCharts() hides the tooltip when this canvas leaves the page.
    HOVER.cv = hover ? cv : null;
    if (!hover) tipAt(0, 0, null);
    else tipAt(e.clientX, e.clientY, (i >= 0 ? graphNodeTip(g, i, o.dist) : graphLinkTip(g, l))
      .map((t, k) => [k ? "transparent" : i >= 0 ? graphNodeColor(g.nodes[i]) : graphSnrColor(GL.snrStep(l.snr)), t]));
    if ((was && was.node) !== (hover && hover.node) || (was && was.link) !== (hover && hover.link)) draw("hover");
    return i;
  }
  // Opens a cluster: its leaves are laid out as nodes of their own.
  function expandCluster(cl) {
    expanded.add(g.nodes[cl.parent].id); tipAt(0, 0, null);
    setGraph(g, o);
  }
  function open(i) {
    const nd = g.nodes[i];
    if (nd.kind === "unknown" || !(nd.key || nd.kind === "node")) return;
    tipAt(0, 0, null);
    W.focusId = null;
    S.sel = { key: nd.key || nd.id }; markCurrent(); renderMain();
  }

  // Pointer input: a press on a node drags it (and pins it), elsewhere
  // it pans; two pointers pinch. A press that moved less than 4 px is a
  // click: on a node it puts that node in focus (its details
  // show below the canvas), on empty space it leaves the focus. A double click, or a
  // second tap on the node in focus, opens the node's page.
  const ptrs = new Map();
  let moved = 0, pinch = null, grab = -1;
  cv.addEventListener("pointerdown", (e) => {
    cv.setPointerCapture(e.pointerId); const p = local(e); ptrs.set(e.pointerId, p); moved = 0; CH.busy = true;
    grab = ptrs.size === 1 ? nodeAt(p[0], p[1], e.pointerType === "touch" ? 10 : 4) : -1;
    if (ptrs.size === 2) { const [a, b] = [...ptrs.values()]; pinch = Math.hypot(a[0] - b[0], a[1] - b[1]); }
  });
  cv.addEventListener("pointermove", (e) => {
    const cur = local(e);
    if (!ptrs.has(e.pointerId)) {
      const on = showTip(e, cur[0], cur[1], 4) >= 0, cl = !on && !hover ? clusterAt(cur[0], cur[1]) : null;
      if (cl) tipAt(e.clientX, e.clientY, [[cssVar("--muted"), `${cl.members.length} nodes heard only through ${graphName(g.nodes[cl.parent])}`], ["transparent", "click to show them"]]);
      cv.style.cursor = on || cl ? "pointer" : "";
      return;
    }
    const prev = ptrs.get(e.pointerId); ptrs.set(e.pointerId, cur);
    if (ptrs.size === 1) {
      moved += Math.abs(cur[0] - prev[0]) + Math.abs(cur[1] - prev[1]);
      if (moved <= 4) return;
      tipAt(0, 0, null);
      if (grab >= 0 && sim) {
        sim.x[grab] = (cur[0] - w / 2) / view.k + view.x; sim.y[grab] = (cur[1] - h / 2) / view.k + view.y;
        sim.vx[grab] = sim.vy[grab] = 0; sim.fixed[grab] = sim.fixed[grab] === 1 ? 1 : 2; view.touched = true; W.pinned = grab;
        draw(true);
      } else { view.x -= (cur[0] - prev[0]) / view.k; view.y -= (cur[1] - prev[1]) / view.k; view.touched = true; draw("view"); }
    } else if (ptrs.size === 2 && pinch) {
      const [a, b] = [...ptrs.values()], d = Math.hypot(a[0] - b[0], a[1] - b[1]);
      moved = 99;
      if (d > 0) { zoomAt(d / pinch, (a[0] + b[0]) / 2, (a[1] + b[1]) / 2); pinch = d; }
    }
  });
  const up = (e) => {
    const was = ptrs.has(e.pointerId); ptrs.delete(e.pointerId);
    if (ptrs.size < 2) pinch = null;
    if (!ptrs.size) CH.busy = false;
    if (!was) return;
    if (moved > 4 || e.type === "pointercancel") {
      // A dragged node stays where it was dropped: stored as pinned.
      if (grab >= 0 && sim && moved > 4) {
        const st = storedMap(GRAPH_POS_KEY), nd = g.nodes[grab];
        st[GL.posKey(nd.id)] = [Math.round(sim.x[grab] * 10) / 10, Math.round(sim.y[grab] * 10) / 10, 1];
        storeMap(GRAPH_POS_KEY, st);
      }
      grab = -1; return;
    }
    const [x, y] = local(e), touch = e.pointerType === "touch";
    const i = nodeAt(x, y, touch ? 10 : 4);
    grab = -1;
    if (touch) { hover = null; tipAt(0, 0, null); }
    const cl = i < 0 ? clusterAt(x, y) : null;
    if (cl) { expandCluster(cl); return; }
    if (i < 0) { if (focus >= 0) setFocus(-1); return; }
    if (touch && focus === i) { open(i); return; }
    if (focus !== i) setFocus(i);
  };
  cv.addEventListener("dblclick", (e) => { const [x, y] = local(e), i = nodeAt(x, y, 4); if (i >= 0) open(i); });
  cv.addEventListener("pointerup", up); cv.addEventListener("pointercancel", up);
  // A finger lifting also "leaves"; the tooltip of a tap stays until the next tap.
  cv.addEventListener("pointerleave", (e) => { if (hover && e.pointerType !== "touch") { hover = null; tipAt(0, 0, null); draw("hover"); } });
  cv.addEventListener("wheel", (e) => {
    e.preventDefault();
    const [x, y] = local(e);
    zoomAt(Math.pow(1.3, Math.max(-1, Math.min(1, -e.deltaY / (e.deltaMode ? 3 : 120)))), x, y);
  }, { passive: false });
  root.addEventListener("keydown", (e) => {
    const pan = (dx, dy) => { view.x -= dx / view.k; view.y -= dy / view.k; view.touched = true; draw("view"); };
    const k = { "+": () => zoomAt(1.4, w / 2, h / 2), "=": () => zoomAt(1.4, w / 2, h / 2), "-": () => zoomAt(1 / 1.4, w / 2, h / 2),
      ArrowLeft: () => pan(60, 0), ArrowRight: () => pan(-60, 0), ArrowUp: () => pan(0, 60), ArrowDown: () => pan(0, -60),
      f: () => { view.touched = false; fit(); } }[e.key];
    if (k && e.target === root) { e.preventDefault(); k(); }
  });
  new ResizeObserver(() => { if (root.isConnected) layout(); }).observe(root);
  return W;
}

// The canvas of the Hashes layout: one ring per hop position around the
// home nodes, 256 slots per ring (the first byte of the hop hash), the
// heard paths as polylines from the centre outward. Kept in S.graphHash
// so pan and zoom survive a refresh.
function hashWidget() {
  const root = el("div", { class: "mapwrap graphwrap", tabindex: "0",
    "aria-label": "Path hash rings. Arrow keys move between occupied slots, drag to pan, wheel or +/- to zoom, f to fit." });
  const cv = el("canvas", { class: "map" });
  const btn = (label, title, fn) => el("button", { class: "btn ghost mapbtn", title, "aria-label": title, onclick: fn }, label);
  const zoom = (f) => { view.k = Math.max(0.5, Math.min(12, view.k * f)); draw(); };
  root.append(cv, el("div", { class: "mapctl" }, btn("+", "Zoom in", () => zoom(1.4)), btn("-", "Zoom out", () => zoom(1 / 1.4)),
    btn("Fit", "Fit to the rings", () => { view.k = 1; view.x = 0; view.y = 0; draw(); })));
  const c = cv.getContext("2d");
  let w = 0, h = 0, agg = null, hnames = {}, homes = [], hover = null, order = [];
  const view = { x: 0, y: 0, k: 1 };
  const W = { root, setData, layout, draw };
  function setData(a, names, hs) {
    agg = a; hnames = names; homes = hs || [];
    order = [...agg.slots.values()].sort((p, q) => p.r - q.r || p.b - q.b);
    if (hover) hover = agg.slots.get(hover.r + ":" + hover.b) || null;
    if (w) draw();
  }
  function layout() {
    const r = root.getBoundingClientRect();
    const nw = Math.max(200, Math.round(r.width)), nh = Math.max(200, Math.round(r.height)), dpr = window.devicePixelRatio || 1;
    if (nw !== w || nh !== h || cv.width !== Math.round(nw * dpr)) {
      w = nw; h = nh; cv.width = Math.round(w * dpr); cv.height = Math.round(h * dpr);
      cv.style.width = w + "px"; cv.style.height = h + "px"; c.setTransform(dpr, 0, 0, dpr, 0, 0);
    }
    draw();
  }
  // Pixels between two rings; the outer ring keeps 30 px for its labels.
  const step = () => view.k * Math.max(20, (Math.min(w, h) / 2 - 30) / ((agg ? agg.rings : 1) + GL.HASH_HOLE + 0.3));
  const cx = () => w / 2 + view.x, cy = () => h / 2 + view.y;
  const hex = (b) => b.toString(16).padStart(2, "0");
  function draw() {
    if (!w || !agg) return;
    const st = step(), X = cx(), Y = cy(), line = cssVar("--line") || "#444", muted = cssVar("--muted"), accent = cssVar("--accent");
    c.clearRect(0, 0, w, h);
    // Rings and their 256 ticks, a longer tick on every 16th slot.
    c.strokeStyle = line; c.lineWidth = 1; c.globalAlpha = 0.5; c.beginPath();
    for (let r = 1; r <= agg.rings; r++) { const R = GL.hashRadius(r, st); c.moveTo(X + R, Y); c.arc(X, Y, R, 0, 2 * Math.PI); }
    c.stroke(); c.globalAlpha = 0.35; c.beginPath();
    for (let r = 1; r <= agg.rings; r++) {
      for (let b = 0; b < 256; b++) {
        const a = GL.hashAngle(b), t = b % 16 ? 2 : 5, co = Math.cos(a), si = Math.sin(a);
        const R = GL.hashRadius(r, st);
        c.moveTo(X + co * (R - t), Y + si * (R - t)); c.lineTo(X + co * (R + t), Y + si * (R + t));
      }
    }
    c.stroke(); c.globalAlpha = 1;
    c.font = "11px ui-monospace, monospace"; c.fillStyle = muted; c.textAlign = "center"; c.textBaseline = "middle";
    for (let b = 0; b < 256; b += 16) {
      const a = GL.hashAngle(b), R = GL.hashRadius(agg.rings, st) + 16;
      c.fillText(hex(b), X + Math.cos(a) * R, Y + Math.sin(a) * R);
    }
    c.textAlign = "left";
    for (let r = 1; r <= agg.rings; r++) c.fillText(String(r), X + 3, Y - GL.hashRadius(r, st) + 8);
    // Paths, quietest first so the main routes end up on top.
    const lit = hover ? new Set(hover.paths) : null;
    const stroke = (p, color, width, alpha) => {
      c.strokeStyle = color; c.lineWidth = width; c.globalAlpha = alpha; c.beginPath(); c.moveTo(X, Y);
      p.b.forEach((b, j) => { const [x, y] = GL.hashSlotXY(j + 1, b, st); c.lineTo(X + x, Y + y); });
      c.stroke();
    };
    c.lineJoin = "round"; c.lineCap = "round";
    for (let i = agg.paths.length - 1; i >= 0; i--) {
      const p = agg.paths[i], s = GL.hashPathStyle(p.n, agg.maxN);
      stroke(p, accent, s.width, lit ? s.alpha * 0.25 : s.alpha);
    }
    if (lit) for (const i of [...lit].reverse()) { const s = GL.hashPathStyle(agg.paths[i].n, agg.maxN); stroke(agg.paths[i], cssVar("--amber"), Math.max(1.2, s.width), 0.3 + 0.7 * s.alpha); }
    c.globalAlpha = 1;
    // Occupied slots.
    for (const s of agg.slots.values()) {
      const [x, y] = GL.hashSlotXY(s.r, s.b, st), rad = GL.hashSlotRadius(s.n, agg.maxSlot);
      c.fillStyle = s === hover ? cssVar("--amber") : (hnames[hex(s.b)] || []).some((n) => GL.RELAY_ROLES.includes(n[1])) ? cssVar("--text") : muted;
      c.beginPath(); c.arc(X + x, Y + y, rad, 0, 2 * Math.PI); c.fill();
    }
    // The home nodes in the centre.
    c.fillStyle = homes.length === 1 ? homeColor(homes[0]) : cssVar("--text");
    c.beginPath(); c.arc(X, Y, 7, 0, 2 * Math.PI); c.fill();
    c.fillStyle = cssVar("--text"); c.textAlign = "center"; c.font = "12px sans-serif";
    c.fillText(homes.join(", "), X, Y + 18);
  }
  function tipLines(s) {
    const names = hnames[hex(s.b)] || [], ord = (n) => (n === 1 ? "1st" : n === 2 ? "2nd" : n === 3 ? "3rd" : n + "th");
    const out = [[cssVar("--amber"), `hash ${hex(s.b)} on ring ${s.r} (${ord(s.r)} hop before the home)`],
      ["transparent", `${s.n} advert${s.n === 1 ? "" : "s"} through this slot, on ${s.paths.length} distinct path${s.paths.length === 1 ? "" : "s"}`]];
    if (!names.length) out.push(["transparent", "no known node has a key that starts with " + hex(s.b)]);
    else out.push(["transparent", `${names.length} known node${names.length === 1 ? "" : "s"} can be this hop:`]);
    for (const [n, role] of names) {
      const r = GRAPH_ROLES.find((x) => x[0] === role);
      out.push([r ? r[2]() : cssVar("--muted"), `${n} (${ROLES[role] || "?"})`]);
    }
    return out;
  }
  function setHover(s, px, py) {
    const was = hover; hover = s; HOVER.cv = s ? cv : null;
    if (!s) tipAt(0, 0, null);
    else {
      const r = cv.getBoundingClientRect(), [x, y] = GL.hashSlotXY(s.r, s.b, step());
      tipAt(px ?? r.left + cx() + x, py ?? r.top + cy() + y, tipLines(s));
    }
    if (was !== s) draw();
  }
  const local = (e) => { const r = cv.getBoundingClientRect(); return [e.clientX - r.left - cx(), e.clientY - r.top - cy()]; };
  let drag = null;
  cv.addEventListener("pointerdown", (e) => { cv.setPointerCapture(e.pointerId); drag = { x: e.clientX, y: e.clientY, vx: view.x, vy: view.y, moved: 0 }; });
  cv.addEventListener("pointermove", (e) => {
    if (drag) {
      drag.moved = Math.max(drag.moved, Math.hypot(e.clientX - drag.x, e.clientY - drag.y));
      if (drag.moved > 4) { view.x = drag.vx + e.clientX - drag.x; view.y = drag.vy + e.clientY - drag.y; tipAt(0, 0, null); hover = null; draw(); }
      return;
    }
    if (e.pointerType === "touch" || !agg) return;
    const [x, y] = local(e), s = GL.hashSlotAt(agg, x, y, step(), 8);
    if (s !== hover) setHover(s, e.clientX, e.clientY); else if (s) tipAt(e.clientX, e.clientY, tipLines(s));
    cv.style.cursor = s ? "pointer" : "";
  });
  const up = (e) => {
    const d = drag; drag = null;
    if (!d || d.moved > 4 || e.type === "pointercancel" || !agg) return;
    const [x, y] = local(e), s = GL.hashSlotAt(agg, x, y, step(), e.pointerType === "touch" ? 14 : 8);
    setHover(s, e.clientX, e.clientY);
  };
  cv.addEventListener("pointerup", up); cv.addEventListener("pointercancel", up);
  cv.addEventListener("pointerleave", (e) => { if (hover && e.pointerType !== "touch" && !drag) setHover(null); });
  cv.addEventListener("wheel", (e) => { e.preventDefault(); zoom(Math.pow(1.3, Math.max(-1, Math.min(1, -e.deltaY / (e.deltaMode ? 3 : 120))))); }, { passive: false });
  // Arrow keys: left / right to the previous / next occupied slot on the
  // ring, up / down to the nearest occupied slot one ring out / in.
  function move(key) {
    if (!order.length) return;
    if (!hover) return setHover(order[0]);
    const ring = (r) => order.filter((s) => s.r === r);
    if (key === "ArrowLeft" || key === "ArrowRight") {
      const on = ring(hover.r), i = on.indexOf(hover);
      return setHover(on[(i + (key === "ArrowRight" ? 1 : on.length - 1)) % on.length]);
    }
    for (let r = hover.r + (key === "ArrowUp" ? 1 : -1); r >= 1 && r <= agg.rings; r += key === "ArrowUp" ? 1 : -1) {
      const on = ring(r);
      if (!on.length) continue;
      const d = (s) => { const x = Math.abs(s.b - hover.b); return Math.min(x, 256 - x); };
      return setHover(on.reduce((a, s) => (d(s) < d(a) ? s : a)));
    }
  }
  root.addEventListener("keydown", (e) => {
    if (e.target !== root) return;
    if (e.key.startsWith("Arrow")) { e.preventDefault(); move(e.key); }
    else if (e.key === "+" || e.key === "=") zoom(1.4);
    else if (e.key === "-") zoom(1 / 1.4);
    else if (e.key === "f") { view.k = 1; view.x = 0; view.y = 0; draw(); }
    else if (e.key === "Escape") setHover(null);
  });
  root.addEventListener("blur", () => { if (hover) setHover(null); });
  new ResizeObserver(() => { if (root.isConnected) layout(); }).observe(root);
  return W;
}

// ---------------------------------------------------------------- charts
// Plain SVG, no library. The SVG is drawn at the chart's real width in
// CSS pixels (viewBox = width), so nothing is scaled: axes, grid and bars
// sit on whole pixels with crispEdges, labels are real text in the mono
// stack, and data lines are smooth vector strokes.

const CL = ChartLogic;
// Same stack as --mono in app.css, for canvas text.
const MONO_FONT = 'ui-monospace, "SF Mono", "Cascadia Mono", "JetBrains Mono", Menlo, Consolas, monospace';
// app.css sets the colours once on :root and nothing changes them, so
// each is read once. getComputedStyle after a DOM change forces a style
// recalculation, which every chart redraw paid three times.
const cssVars = {};
const cssVar = (v) => cssVars[v] ?? (cssVars[v] = getComputedStyle(document.documentElement).getPropertyValue(v).trim());
// Short number: 12.3, 4012, 15.2k. Four-digit values stay whole, so
// close ticks such as 3950 and 4000 (battery mV) don't both read "4.0k".
const fmtN = (v) => (v === null || v === undefined ? "-" : Math.abs(v) >= 10000 ? (v / 1000).toFixed(Math.abs(v) >= 100000 ? 0 : 1) + "k"
  : Math.abs(v) >= 100 ? String(Math.round(v)) : String(Math.round(v * 10) / 10));
function hhmm(t) { return new Date(t * 1000).toTimeString().slice(0, 5); }
function mmdd(t) { const d = new Date(t * 1000); return `${d.getMonth() + 1}-${d.getDate()}`; }
// Mixes two #rrggbb colours (k = 0..1), for the heatmap steps.
function mix(a, b, k) {
  const p = (c, i) => parseInt(c.slice(1 + 2 * i, 3 + 2 * i), 16);
  return "#" + [0, 1, 2].map((i) => Math.round(p(a, i) + (p(b, i) - p(a, i)) * k).toString(16).padStart(2, "0")).join("");
}

// Width in CSS pixels to draw a chart at: the wrapper's own width once it
// is on the page, else an estimate from the main column (the first draw
// happens before the wrapper is attached; a ResizeObserver redraws it at
// the real width right after).
function chartW(wrap) {
  let w = wrap && wrap.clientWidth;
  if (!w) { const m = $("main"); w = m ? m.clientWidth - 48 : 640; }
  return clampW(w);
}
const clampW = (w) => Math.max(240, Math.min(960, Math.floor(w)));

// Received-signal section of the Homes tab (homes_signal and
// signal_model in homehub.py). Main charts: reception vs normal per home
// (node-relative index, smoothed line, faint raw bucket points, 90 %
// bootstrap band), the nodes heard directly per bucket, and the first
// selected home against each other one on packets both heard. The raw
// percentile charts sit in a collapsed "Raw" block below.
function signalPanels(sg, names, days, marks) {
  const xf = days > 3 ? mmdd : days > 1 ? (t) => `${mmdd(t)} ${hhmm(t)}` : hhmm;
  const md = sg.model, P = md.params;
  const per = sg.step === 300 ? "5 minutes" : sg.step === 3600 ? "hour" : "day";
  const none = (t) => el("div", { class: "empty small" }, t);
  const note = (t) => el("div", { class: "meta" }, t);
  const leg = () => legend(names.map((n) => [n, homeColor(n)]));
  const base = { linOnly: true, xfmt: xf, step: sg.step, x0: sg.x[0], x1: sg.x[sg.x.length - 1], vlines: marks };
  const equal = [{ y: 0, label: "equal", color: cssVar("--muted") }];
  const sgn = (v) => (v === null || v === undefined ? "-" : `${v > 0 ? "+" : ""}${(+v).toFixed(1)} dB`);
  const out = [];

  // Reception vs normal.
  const vsNormal = (k) => names.flatMap((n) => {
    const m = md.per_home[n][k], col = homeColor(n), faint = mix(col, cssVar("--s1"), 0.55);
    const tips = (i) => { const v = m.est[i]; return v === null ? null : `${n} ${xf(sg.x[i])}: ${sgn(v)} vs normal` +
      (m.lo[i] !== null ? ` (90 % ${sgn(m.lo[i])}..${sgn(m.hi[i])})` : " (no band, too few nodes)") +
      `, ${m.n[i]} node${m.n[i] === 1 ? "" : "s"}; smoothed ${sgn(m.smooth[i])}`; };
    return [
      { name: `${n} 90 % band`, legend: n, color: mix(col, cssVar("--s1"), 0.75), kind: "band", tips,
        pts: sg.x.map((x, i) => [x, m.lo[i], m.hi[i]]) },
      { name: `${n} bucket`, legend: n, color: faint, kind: "dots", tips, pts: sg.x.map((x, i) => [x, m.est[i]]) },
      { name: n, color: col, kind: "line", tips, weak: m.n.map((c) => c > 0 && c < P.min_nodes),
        pts: sg.x.map((x, i) => [x, m.smooth[i]]) }];
  });
  const hasM = (k) => names.some((n) => md.per_home[n][k].est.some((v) => v !== null));
  const zero = [{ y: 0, label: "normal", color: cssVar("--muted") }];
  out.push(panel("RECEPTION VS NORMAL (SNR, dB)", leg(),
    hasM("snr") ? chart(Object.assign({ label: "Reception vs normal (SNR)", yfmt: (v) => sgn(v).replace(" dB", ""), hlines: zero, series: vsNormal("snr") }, base))
      : none(`Not enough history yet: a node counts once a home heard it directly at least ${P.base_min} times in the ${P.base_days} days before.`),
    el("div", { class: "section sub" }, "RSSI"),
    hasM("rssi") ? chart(Object.assign({ label: "Reception vs normal (RSSI)", yfmt: (v) => sgn(v).replace(" dB", ""), hlines: zero, series: vsNormal("rssi") }, base)) : none("No RSSI history."),
    el("div", { class: "section sub" }, "NODES HEARD DIRECTLY"),
    chart(Object.assign({ label: "Nodes heard directly", ymin: 0, series: names.map((n) => ({ name: n, color: homeColor(n), kind: "line",
      pts: sg.x.map((x, i) => [x, md.per_home[n].nodes[i] || null]) })) }, base)),
    note(`Each packet is compared with what the same home normally hears from the same node (median of its last ${P.base_days} days, ` +
      `at least ${P.base_min} samples), so a weak or chatty node does not move the line. Per ${per}: one deviation per node, averaged with ` +
      `weight sqrt(packets) capped at ${P.w_cap}. Shaded: 90 % band from ${P.boot} resamples of the nodes; dotted and without band below ` +
      `${P.min_nodes} nodes. Line: Kalman-smoothed (process noise ${P.q_per_h} dB\u00b2 per hour), dots: the raw bucket values. ` +
      `A lasting change fades into "normal" over ${P.base_days} days. Weak packets that were not received at all are missing, so on a ` +
      `bad day the line is too optimistic; the node count shows how many were heard.`)));

  // Home vs home.
  for (const p of md.pairs) {
    const ca = homeColor(p.a);
    const ser = (k) => {
      const m = p[k];
      const tips = (i) => { const v = m.med[i]; return v === null ? null : `${xf(sg.x[i])}: ${p.a} ${sgn(v)} vs ${p.b}` +
        (m.lo[i] !== null ? ` (90 % ${sgn(m.lo[i])}..${sgn(m.hi[i])})` : "") + `, ${m.n[i]} packet${m.n[i] === 1 ? "" : "s"}`; };
      return [{ name: "90 % band", legend: `${p.a} - ${p.b}`, color: mix(ca, cssVar("--s1"), 0.75), kind: "band", tips, pts: sg.x.map((x, i) => [x, m.lo[i], m.hi[i]]) },
        { name: `${p.a} - ${p.b}`, color: ca, kind: "line", tips, weak: m.n.map((c) => c > 0 && c < P.pair_min_n), pts: sg.x.map((x, i) => [x, m.med[i]]) }];
    };
    const summ = (k) => { const a = p[k].all; return a ? `${sgn(a.med)}${a.lo !== undefined ? ` (90 % ${sgn(a.lo)}..${sgn(a.hi)})` : ""} over ${a.n} packets` : "no shared packets"; };
    const has = p.snr.all || p.rssi.all;
    out.push(panel(`${p.a.toUpperCase()} VS ${p.b.toUpperCase()} (SAME PACKETS)`, legend([[`${p.a} - ${p.b}`, ca]]),
      has ? [chart(Object.assign({ label: `${p.a} vs ${p.b} (SNR)`, yfmt: (v) => sgn(v).replace(" dB", ""), hlines: equal, series: ser("snr") }, base)),
        el("div", { class: "section sub" }, "RSSI"),
        chart(Object.assign({ label: `${p.a} vs ${p.b} (RSSI)`, yfmt: (v) => sgn(v).replace(" dB", ""), hlines: equal, series: ser("rssi") }, base))]
        : none(`No packet in this window was heard directly by both ${p.a} and ${p.b}.`),
      note(`Packets both homes heard directly, matched by packet id. Above zero: ${p.a} heard them stronger. Median per ${per} with a 90 % ` +
        `band from ${P.boot} resamples of the packets; dotted below ${P.pair_min_n} packets. Window: SNR ${summ("snr")}, RSSI ${summ("rssi")}.`)));
  }

  // Raw percentiles (PR #682), collapsed.
  const has = (k) => names.some((n) => sg.per_home[n][k].some((v) => v));
  const unit = { snr: " dB", rssi: " dBm", margin: " dB" };
  const ser = (k) => names.flatMap((n) => {
    const b = sg.per_home[n][k], col = homeColor(n);
    const f = (v) => fmtN(v) + unit[k];
    const tips = (i) => { const v = b[i]; return v && `${n} ${xf(sg.x[i])}: median ${f(v.med)}, p10-p90 ${f(v.p10)}..${f(v.p90)}, ${v.n} sample${v.n === 1 ? "" : "s"}`; };
    const ok = (v) => v && v.n >= sg.min_n;
    return [
      { name: `${n} p10-p90`, legend: n, color: mix(col, cssVar("--s1"), 0.7), kind: "band", tips,
        pts: sg.x.map((x, i) => ok(b[i]) ? [x, b[i].p10, b[i].p90] : [x, null, null]) },
      { name: n, color: col, kind: "line", tips, weak: b.map((v) => !!v && !ok(v)),
        pts: sg.x.map((x, i) => [x, b[i] ? b[i].med : null]) }];
  });
  const ch = (label, k) => chart(Object.assign({ label, yfmt: (v) => fmtN(v), series: ser(k) }, base));
  const raw = el("details", { class: "raw", open: !!S.rawSignal }, el("summary", { class: "section" }, "RAW RECEIVED SIGNAL (DIRECT)"),
    note(`All packets heard directly (0 hops, not over the LAN) pooled per ${per}: median with the p10-p90 band, dotted below ${sg.min_n} samples. ` +
      "Moves when the mix of heard nodes changes; use the charts above to compare days."),
    panel("RECEIVED SNR (DIRECT, dB)", leg(), has("snr") ? ch("Received SNR (direct)", "snr") : none("No directly heard packets with SNR in this window.")),
    panel("RECEIVED RSSI (DIRECT, dBm)", leg(), has("rssi") ? ch("Received RSSI (direct)", "rssi") : none("No directly heard packets with RSSI in this window.")),
    panel("MARGIN OVER NOISE (dB)", leg(), has("margin") ? ch("Margin over noise", "margin") : none("No direct packets in buckets with a noise reading."),
      note("Median of RSSI minus the noise floor the same home node reported for the same bucket.")));
  raw.addEventListener("toggle", () => { S.rawSignal = raw.open; if (raw.open) drawVisibleCharts(raw); });
  out.push(raw);
  return out;
}

// opts: { series: [{ name, color, kind: "line"|"bar"|"band"|"dash"|"dots", pts: [[x, y]] | [[x, lo, hi]],
//     tips: (i) => text (optional hover text of point i), weak: [bool per point] (line: drawn dotted) }],
//   x0, x1, step, xfmt, yfmt, ymin, ymax, hlines: [{ y, label, color }],
//   vlines: [{ x, label, color }], h, stacked, log, W, yx: [x0, x1] }
// Draws the chart on the canvas cv at W x h CSS pixels and returns its
// geometry (scales, the drawn series, marker positions) for zoom, pan
// and hover.
//
// A canvas, not SVG: a 3-day window is 864 buckets per series, and as
// SVG the packets-per-type chart alone had about 4000 elements and the
// Homes page 12000, which made every redraw, scroll and refresh slow. The backing
// store is sized for the device pixel ratio and every axis line, bar
// and band is snapped to device pixels, so edges stay crisp; only the
// data lines are antialiased.
const CHART_H = 200;
const STROKE_RUN = 24;
function chartPaint(cv, opts) {
  const W = opts.W, H = opts.h || CHART_H, L = 52, R = 10, T = 10, B = 22;
  const log = !!opts.log, tf = log ? CL.LOG.t : (v) => v;
  // Only points inside the shown window (opts.yx) set the y range.
  const yx0 = opts.yx ? opts.yx[0] : -Infinity, yx1 = opts.yx ? opts.yx[1] : Infinity;
  const sums = opts.stacked ? new Map() : null;
  let lo = Infinity, hi = -Infinity;
  for (const s of opts.series) {
    if (s._sorted === undefined) s._sorted = CL.sorted(s.pts);
    for (const p of s.pts) {
      if (p[0] < yx0 || p[0] > yx1) continue;
      for (let k = 1; k < p.length; k++) { const v = p[k]; if (v !== null && v !== undefined) { if (v < lo) lo = v; if (v > hi) hi = v; } }
      if (sums) sums.set(p[0], (sums.get(p[0]) || 0) + (p[1] || 0));
    }
  }
  for (const h of opts.hlines || []) { if (h.y < lo) lo = h.y; if (h.y > hi) hi = h.y; }
  let ymin = opts.ymin ?? lo, ymax = opts.ymax ?? hi;
  if (lo === Infinity) { ymin = opts.ymin ?? 0; ymax = opts.ymax ?? 1; }
  if (sums) { ymax = Math.max(ymax, 1); for (const v of sums.values()) if (v > ymax) ymax = v; }
  let ticks;
  if (log) {
    ymin = 0; ymax = Math.max(1, ymax);
    ticks = CL.logTicks(ymax);
  } else {
    if (ymax === ymin) { ymax += 1; ymin -= opts.ymin === 0 ? 0 : 1; }
    const pad = (ymax - ymin) * 0.06;
    if (opts.ymin === undefined) ymin -= pad;
    if (opts.ymax === undefined) ymax += pad;
    ticks = CL.niceTicks(ymin, ymax, Math.max(2, Math.floor((H - T - B) / 40)));
  }
  const t0 = tf(ymin), t1 = log ? tf(ymax) * 1.04 : tf(ymax);
  const x0 = opts.x0, x1 = opts.x1;
  const PW = W - L - R, PH = H - T - B;
  const X = (x) => L + (x - x0) / (x1 - x0 || 1) * PW;
  const Y = (y) => T + (t1 - tf(y)) / (t1 - t0 || 1) * PH;

  const dpr = Math.min(3, window.devicePixelRatio || 1);
  const cw = Math.round(W * dpr), chh = Math.round(H * dpr);
  if (cv.width !== cw || cv.height !== chh) { cv.width = cw; cv.height = chh; }
  cv.style.width = W + "px"; cv.style.height = H + "px";
  cv.setAttribute("aria-label", (opts.label || "chart") + (log ? " (log scale)" : ""));
  const c = cv.getContext("2d", { alpha: false });
  c.setTransform(dpr, 0, 0, dpr, 0, 0);
  // sn: a coordinate moved onto the device pixel grid. hair: one CSS
  // pixel as a whole number of device pixels.
  const sn = (v) => Math.round(v * dpr) / dpr, hair = Math.max(1, Math.round(dpr)) / dpr;
  const rect = (x, y, w, h) => { const xa = sn(x), ya = sn(y); c.fillRect(xa, ya, Math.max(hair, sn(x + w) - xa), Math.max(hair, sn(y + h) - ya)); };
  const hline = (xa, xb, y, dash) => { const yy = sn(Math.round(y)); if (!dash) return c.fillRect(xa, yy, xb - xa, hair); for (let x = xa; x < xb; x += 8) c.fillRect(x, yy, Math.min(4, xb - x), hair); };
  const vline = (x, ya, yb, dash) => { const xx = sn(Math.round(x)); if (!dash) return c.fillRect(xx, ya, hair, yb - ya); for (let y = ya; y < yb; y += 8) c.fillRect(xx, y, hair, Math.min(4, yb - y)); };
  const muted = cssVar("--muted"), line = cssVar("--line");
  c.fillStyle = cssVar("--s1"); c.fillRect(0, 0, W, H);
  c.font = `11px ${MONO_FONT}`; c.textBaseline = "alphabetic";
  const texts = [];   // [text, x, y, align, color], drawn last
  const yf = opts.yfmt || fmtN;
  let lastTick = Infinity;
  c.fillStyle = line;
  for (const v of ticks) {
    const y = Math.round(Y(v));
    if (y < T - 1 || y > H - B + 1) continue;
    // Skip a tick crowding the one below it (log1p squeezes 0, 1 and 2).
    if (lastTick - y < 14) continue;
    lastTick = y;
    hline(L, W - R, y);
    texts.push([yf(v), L - 6, y + 4.5, "right", muted]);
  }
  // Time ticks: one label per ~120 px, first and last pinned to the edges.
  const xf = opts.xfmt || hhmm, nx = Math.max(2, Math.floor(PW / 120));
  for (let i = 0; i <= nx; i++) {
    const x = x0 + (x1 - x0) * i / nx;
    vline(X(x), H - B, H - B + 4);
    texts.push([xf(x), Math.round(X(x)), H - 5, i === 0 ? "left" : i === nx ? "right" : "center", muted]);
  }
  c.fillStyle = muted; c.globalAlpha = 0.6; hline(L, W - R, H - B); c.globalAlpha = 1;
  for (const h of opts.hlines || []) {
    const y = Math.round(Y(h.y));
    c.fillStyle = h.color; hline(L, W - R, y, true);
    texts.push([h.label, W - R - 2, y - 4, "right", h.color]);
  }
  // Dashed vertical markers (recorded changes); outside the x range = skipped.
  const vl = [];
  for (const v of opts.vlines || []) {
    if (v.x < x0 || v.x > x1) continue;
    c.fillStyle = v.color; vline(X(v.x), T, H - B, true);
    vl.push({ px: Math.round(X(v.x)), label: v.label, color: v.color });
  }

  // Series are clipped to the plot area; only the points the window can
  // show are visited (binary search on the time-ordered points).
  const step = opts.step || 1, perStep = PW * step / (x1 - x0 || 1);
  const bw = Math.max(1, Math.floor(perStep) - (perStep > 3 ? 1 : 0));
  const range = (s) => (s._sorted ? CL.visibleRange(s.pts, x0 - step, x1 + step) : [0, s.pts.length]);
  const gap = step * 3.5;
  c.save();
  c.beginPath(); c.rect(L, 0, PW, H - B); c.clip();
  const series = opts.lite ? [] : opts.series;
  // Bars and bands first, lines and points over them. Buckets narrower
  // than a pixel overdraw each other, which leaves the tallest bar and
  // the widest band of each pixel column.
  const base = new Map();
  for (const s of series) {
    if (s.kind !== "bar" && s.kind !== "band") continue;
    const [i0, i1] = range(s);
    c.fillStyle = s.color;
    for (let i = i0; i < i1; i++) {
      const p = s.pts[i], x = Math.round(X(p[0]) - bw / 2);
      if (s.kind === "bar") {
        if (!p[1]) continue;
        const b0 = opts.stacked ? (base.get(p[0]) || 0) : Math.max(0, ymin), top = b0 + p[1];
        if (opts.stacked) base.set(p[0], top);
        const yt = Math.round(Y(top));
        rect(x, yt, bw, Math.max(1, Math.round(Y(b0)) - yt));
      } else {
        if (p[1] === null || p[2] === null || p[1] === undefined || p[2] === undefined) continue;
        const yt = Math.round(Y(p[2]));
        rect(x, yt, bw, Math.max(1, Math.round(Y(p[1])) - yt));
      }
    }
  }
  const dot = (x, y, r) => { c.beginPath(); c.arc(x, y, r, 0, 6.2832); c.fill(); };
  c.lineWidth = 1.5; c.lineJoin = "round"; c.lineCap = "round";
  for (const s of series) {
    if (s.kind === "bar" || s.kind === "band") continue;
    c.fillStyle = c.strokeStyle = s.color;
    if (s.kind === "dots") {
      // Unconnected points (raw bucket estimates under a smoothed line).
      const [i0, i1] = range(s);
      for (let i = i0; i < i1; i++) { const p = s.pts[i]; if (p[1] !== null && p[1] !== undefined) dot(X(p[0]), Y(p[1]), 2); }
    } else if (s.kind === "dash") {
      // Straight dashed segment from pts[0] to pts[1] (a projection).
      const [[ax, ay], [bx, by]] = s.pts;
      c.setLineDash([6, 4]);
      c.beginPath(); c.moveTo(X(ax), Y(ay)); c.lineTo(X(bx), Y(by)); c.stroke();
      c.setLineDash([]);
    } else {
      // Polyline; a gap (null or a jump of more than 3 steps) starts a new run.
      // A segment touching a weak point (s.weak) is drawn dotted; a point
      // with no neighbours gets a small dot. A window with many points
      // per pixel draws each pixel column's first, lowest, highest and
      // last point only (ChartLogic.thin), which looks the same.
      // The line is stroked STROKE_RUN segments at a time: the cost of
      // stroking one path grows faster than its length (800 jagged
      // segments in one path took three times as long as in pieces),
      // and with round caps the pieces join without a seam.
      const [i0, i1] = range(s);
      const idx = s._sorted ? CL.thin(s.pts, i0, i1, X, PW) : null, n = idx ? idx.length : i1 - i0;
      const weak = new Path2D(), lone = [];
      let solid = new Path2D(), segs = 0;
      let has = false, px = 0, py = 0, pxv = 0, pwk = false, run = 0, anyWeak = false;
      const endRun = () => { if (run === 1) lone.push([px, py, pwk ? 1.5 : 0.75]); };
      for (let k = 0; k < n; k++) {
        const i = idx ? idx[k] : i0 + k, p = s.pts[i];
        if (p[1] === null || p[1] === undefined) { if (has) endRun(); has = false; run = 0; continue; }
        const qx = X(p[0]), qy = Y(p[1]), wk = !!(s.weak && s.weak[i]);
        if (has && p[0] - pxv <= gap) {
          if (wk || pwk) { weak.moveTo(px, py); weak.lineTo(qx, qy); solid.moveTo(qx, qy); anyWeak = true; } else {
            solid.lineTo(qx, qy);
            if (++segs >= STROKE_RUN) { c.stroke(solid); solid = new Path2D(); solid.moveTo(qx, qy); segs = 0; }
          }
          run++;
        } else {
          if (has) endRun();
          solid.moveTo(qx, qy); run = 1;
        }
        has = true; px = qx; py = qy; pxv = p[0]; pwk = wk;
      }
      if (has) endRun();
      c.stroke(solid);
      if (anyWeak) { c.setLineDash([1, 3]); c.stroke(weak); c.setLineDash([]); }
      for (const [x, y, r] of lone) dot(x, y, r);
    }
  }
  c.restore();
  for (const [t, x, y, align, color] of texts) { c.fillStyle = color; c.textAlign = align; c.fillText(t, x, y); }
  if (!opts.series.length) { c.fillStyle = muted; c.textAlign = "center"; c.fillText("All series hidden", W / 2, H / 2); }
  return { W, H, L, R, T, B, x0, x1, X, Y, bw, xf, series, vl, dpr };
}

// What the pointer at (mx, my) (CSS pixels inside the canvas) is over:
// { px, lines: [[colour, text]] } with one line per series that has a
// value at the nearest time, the label of a change marker under the
// pointer and the projection's note, or null. Each series is searched
// by binary search, so hovering costs the same for any window length.
function chartHit(g, mx, my) {
  if (mx < g.L - 6 || mx > g.W - g.R + 6 || my < 0 || my > g.H - g.B + 6) return null;
  const xd = g.x0 + (mx - g.L) / (g.W - g.L - g.R) * (g.x1 - g.x0);
  const cands = [], lines = new Map();
  let best = Infinity, bestPx = mx;
  for (const s of g.series) {
    if (s.kind === "dash") {
      const [[ax, ay], [bx, by]] = s.pts;
      if (xd >= ax && xd <= bx && Math.abs(g.Y(ay + (by - ay) * (xd - ax) / (bx - ax || 1)) - my) <= 8)
        lines.set(s.name, [s.color, `${s.name}: 0 % at ${g.xf(bx)}`]);
      continue;
    }
    if (!s._sorted) continue;
    const i = CL.nearest(s.pts, xd);
    if (i < 0) continue;
    const p = s.pts[i];
    if (p[1] === null || p[1] === undefined || (s.kind === "bar" && !p[1]) || (s.kind === "band" && (p[2] === null || p[2] === undefined))) continue;
    const px = g.X(p[0]), d = Math.abs(px - mx);
    cands.push([s, i, d]);
    if (d < best) { best = d; bestPx = px; }
  }
  const near = best <= Math.max(10, g.bw / 2 + 2);
  if (near) for (const [s, i, d] of cands) {
    if (d - best > 1) continue;
    const p = s.pts[i];
    const text = s.tips ? s.tips(i) : s.kind === "band" ? `${s.name} ${g.xf(p[0])}: ${fmtN(p[1])}..${fmtN(p[2])}` : `${s.name} ${g.xf(p[0])}: ${fmtN(p[1])}`;
    // Band, points and line of one home share a text: one row, in the line's colour.
    if (text && (!lines.has(text) || s.kind === "line")) lines.set(text, [s.color, text]);
  }
  for (const v of g.vl) if (Math.abs(v.px - mx) <= 5) lines.set(v.label, [v.color, v.label]);
  if (!lines.size) return null;
  return { px: near ? bestPx : mx, lines: [...lines.values()] };
}

// Hover read-out: one tooltip element for all charts and a guide line
// inside the hovered chart, updated once per animation frame. The native
// title tooltips it replaces took a second to appear and never showed on
// touch; a tap on a chart shows this one for a few seconds.
const HOVER = { wrap: null, cv: null, x: 0, y: 0, raf: 0, timer: 0, el: null, key: "", rect: null };
function hoverAt(wrap, x, y, ms) {
  if (HOVER.wrap !== wrap) { if (HOVER.wrap) HOVER.wrap._guide.hidden = true; HOVER.rect = null; HOVER.key = ""; }
  HOVER.wrap = wrap; HOVER.x = x; HOVER.y = y;
  clearTimeout(HOVER.timer);
  if (ms) HOVER.timer = setTimeout(hoverOff, ms);
  if (!HOVER.raf) HOVER.raf = requestAnimationFrame(() => { HOVER.raf = 0; hoverUpdate(); });
}
function hoverOff(wrap) {
  if (wrap && wrap.nodeType && HOVER.wrap !== wrap) return;
  if (HOVER.wrap) HOVER.wrap._guide.hidden = true;
  HOVER.wrap = null; HOVER.cv = null; HOVER.key = ""; HOVER.rect = null;
  if (HOVER.el) HOVER.el.hidden = true;
}
function hoverUpdate() {
  const wrap = HOVER.wrap;
  if (!wrap) return;
  if (!wrap.isConnected || wrap._stale || !wrap._geo.X) return hoverOff();
  const g = wrap._geo;
  // The canvas position is read once per hover: it only moves on a
  // scroll or a redraw, and both end the hover or clear this.
  const r = HOVER.rect || (HOVER.rect = { box: wrap._cv.getBoundingClientRect(), top: wrap._cv.offsetTop });
  const hit = chartHit(g, (HOVER.x - r.box.left) * g.W / r.box.width, (HOVER.y - r.box.top) * g.H / r.box.height);
  if (!hit) { wrap._guide.hidden = true; tipAt(0, 0, null); return; }
  const gd = wrap._guide;
  gd.style.transform = `translate(${Math.round(hit.px)}px, ${r.top + g.T}px)`;
  gd.style.height = (g.H - g.T - g.B) + "px";
  gd.hidden = false;
  tipAt(HOVER.x, HOVER.y, hit.lines);
}
// Shows the shared tooltip beside the pointer at (x, y) with one row
// per [colour, text] of lines; null hides it.
function tipAt(x, y, lines) {
  const tipEl = HOVER.el || (HOVER.el = document.body.appendChild(el("div", { class: "ctip", "aria-hidden": "true", hidden: true })));
  if (!lines || !lines.length) { tipEl.hidden = true; HOVER.key = ""; return; }
  const key = lines.map((l) => l[1]).join("\n");
  if (key !== HOVER.key) {
    HOVER.key = key;
    // Rows are reused: only the text (and colour) of each changes.
    while (tipEl.childElementCount > lines.length) tipEl.lastChild.remove();
    lines.forEach(([color, text], i) => {
      const row = tipEl.children[i] || tipEl.appendChild(el("div", {}, el("span", { class: "sw" }), ""));
      row.firstChild.style.background = color;
      row.lastChild.nodeValue = text;
    });
    tipEl.hidden = false;
  }
  // Placed beside the pointer, on the side with more room (app.css
  // limits its width to under half the window), or across the window on
  // a narrow screen. The percent translations flip it by its own size,
  // so its size is never read (reading it would force a layout on every
  // pointer move).
  const narrow = innerWidth < 640, left = !narrow && x > innerWidth / 2, up = y > innerHeight * 0.7;
  tipEl.style.transform = `translate(${narrow ? 4 : Math.round(x + (left ? -14 : 14))}px, ${Math.round(y + (up ? -12 : 16))}px)` +
    ` translate(${left ? "-100%" : "0"}, ${up ? "-100%" : "0"})`;
}

// Small fixed drawings (the heatmaps, the per-row sparklines) on a
// canvas sized for the device pixel ratio, like the charts: one element
// each, where the SVG versions had one per cell or bar (a Chattiness tab
// was 1500 elements of sparkline bars).
//   paint(c, px, W, H)  draws with the 2D context c; px(v) moves a
//                       coordinate onto the device pixel grid
//   hit(mx, my)         [[colour, text], ...] for the pointer at (mx, my)
//                       in CSS pixels, or null; shown in the chart tooltip
//                       on hover, and for a few seconds after a tap
// cv._draw(W) redraws it, at a new width when W is given.
function pixCanvas(W, H, label, paint, hit) {
  const cv = el("canvas", { class: "pix", role: "img", "aria-label": label });
  cv._draw = (w) => {
    W = w || W;
    const dpr = Math.min(3, window.devicePixelRatio || 1);
    cv._dpr = dpr; cv._w = W;
    cv.width = Math.round(W * dpr); cv.height = Math.round(H * dpr);
    cv.style.width = W + "px"; cv.style.height = H + "px";
    const c = cv.getContext("2d");
    c.setTransform(dpr, 0, 0, dpr, 0, 0);
    paint(c, (v) => Math.round(v * dpr) / dpr, W, H);
  };
  cv._draw();
  if (hit) {
    const show = (e, ms) => {
      const r = cv.getBoundingClientRect(), lines = hit(e.clientX - r.left, e.clientY - r.top);
      HOVER.key = HOVER.cv === cv ? HOVER.key : "";
      HOVER.cv = cv;
      tipAt(e.clientX, e.clientY, lines);
      clearTimeout(HOVER.timer);
      if (ms && lines) HOVER.timer = setTimeout(hoverOff, ms);
    };
    cv.addEventListener("pointermove", (e) => { if (e.pointerType === "mouse") show(e); });
    cv.addEventListener("pointerleave", (e) => { if (e.pointerType === "mouse") hoverOff(); });
    cv.addEventListener("pointerup", (e) => { if (e.pointerType !== "mouse") show(e, 5000); });
  }
  return cv;
}
// Browser zoom or a move to another screen changes the pixel ratio.
window.addEventListener("resize", () => {
  const dpr = Math.min(3, window.devicePixelRatio || 1);
  for (const cv of document.querySelectorAll("canvas.pix")) if (cv._dpr !== dpr) cv._draw();
});
document.addEventListener("scroll", hoverOff, true);

// Interactive chart: chartPaint() redrawn for the shown time window and
// the series the legend leaves visible.
//
// Zoom and pan act on the time axis only and stay inside the loaded
// window (nothing is fetched). One window (CH.zoom, unix seconds) is
// shared by every chart of the page, so zooming one zooms them all;
// each chart clips it to its own range. A view change resets it.
// Mouse: wheel / trackpad pinch zooms around the cursor, drag pans,
// double-click resets. Touch: pinch zooms, a clearly horizontal
// one-finger drag pans (touch-action: pan-y leaves vertical scrolling
// to the page). Keyboard on a focused chart: + / - zoom, arrows pan,
// 0 resets, l switches lin / log.
//
// Hidden series: a legend item toggles the series it names (by name, or
// by colour when no series has that name, e.g. "total (sum)") in every
// chart of its panel. Kept per chart label in localStorage.
//
// Scale: each chart has a lin / log toggle above it. opts.log is the
// default (log for counts that span decades, linear for percentages,
// voltages and dBm); a choice the user made is kept per chart label in
// localStorage, like the hidden series.
// CH.follow: the window touches the newest data, so after a refresh it
// slides along with new data; a window in the past stays put.
// CH.busy: a drag or pinch is in progress; the periodic refresh waits.
const CH = { zoom: null, page: null, follow: false, busy: false };
// Both maps are read on every chart redraw, so the parsed value is kept
// until it is written.
const HIDDEN_KEY = "homehub.hidden", SCALE_KEY = "homehub.scale";
const stored = {};
function storedMap(key) {
  if (!stored[key]) { try { stored[key] = JSON.parse(localStorage.getItem(key)) || {}; } catch (e) { stored[key] = {}; } }
  return stored[key];
}
function storeMap(key, m) {
  stored[key] = m;
  try { localStorage.setItem(key, JSON.stringify(m)); } catch (e) { /* private mode */ }
}
function hiddenMap() { return storedMap(HIDDEN_KEY); }
function hiddenFor(label) { return new Set(hiddenMap()[label] || []); }
function setHidden(label, set) {
  const m = hiddenMap();
  if (set.size) m[label] = [...set]; else delete m[label];
  storeMap(HIDDEN_KEY, m);
}

function scaleMap() { return storedMap(SCALE_KEY); }
function isLog(wrap) { const v = scaleMap()[wrap._key]; return v ? v === "log" : !!wrap._opts.log; }
function setLog(wrap, on) {
  const m = scaleMap();
  if (on === !!wrap._opts.log) delete m[wrap._key]; else m[wrap._key] = on ? "log" : "lin";
  storeMap(SCALE_KEY, m);
}

// Redraws a chart when its width or the device pixel ratio changes
// (window resize, sidebar, browser zoom, first attach), since the canvas
// is drawn at its pixel size.
const chartRO = typeof ResizeObserver === "function" ? new ResizeObserver((es) => {
  for (const e of es) {
    const w = e.target;
    if (!w._geo || !w.isConnected || w._stale) continue;
    const W = clampW(e.contentRect.width);
    if (W !== w._geo.W || Math.min(3, window.devicePixelRatio || 1) !== w._geo.dpr) drawChart(w, W);
  }
}) : null;

const CHART_HINT = "Wheel or pinch to zoom, drag to pan, double-click to reset";
function chart(opts) {
  const wrap = el("div", { class: "chartwrap", tabindex: 0, "aria-description": CHART_HINT });
  wrap._opts = opts;
  wrap._key = opts.label || "chart";
  // The row above the chart is built once and updated in place, so a
  // focused button keeps the focus across redraws.
  const sc = (on, t) => el("button", { type: "button", class: "seg", title: on ? "Logarithmic y axis" : "Linear y axis",
    onclick: (e) => { e.stopPropagation(); if (isLog(wrap) !== on) { setLog(wrap, on); drawChart(wrap); } } }, t);
  wrap._lin = sc(false, "lin"); wrap._log = sc(true, "log");
  wrap._reset = el("button", { type: "button", class: "btn ghost zreset", hidden: true, onclick: (e) => { e.stopPropagation(); setZoom(null); } }, "Reset zoom");
  wrap._cv = el("canvas", { class: "chart", role: "img" });
  wrap._guide = el("div", { class: "cguide", hidden: true });
  wrap.append(el("div", { class: "cbar", title: CHART_HINT },
    opts.linOnly ? null : el("span", { class: "segs", role: "group", "aria-label": "Y axis scale" }, wrap._lin, wrap._log), wrap._reset),
    wrap._cv, wrap._guide);
  chartInput(wrap);
  // Not painted until the chart is on screen (swapIn / chartIO draw it),
  // so a chart further down the page costs no canvas memory or time.
  drawChart(wrap, 0, !!chartIO);
  if (chartRO) chartRO.observe(wrap);
  if (chartIO) chartIO.observe(wrap);
  requestAnimationFrame(() => syncLegend(wrap.closest(".panel")));
  return wrap;
}

// Full time range of a chart's data (or its x0 / x1 options).
// Cached on the options object, which a chart never changes after chart().
function chartRange(o) {
  if (o._range) return o._range;
  let a = Infinity, b = -Infinity;
  for (const s of o.series) for (const p of s.pts) { if (p[0] < a) a = p[0]; if (p[0] > b) b = p[0]; }
  const x0 = o.x0 ?? a;
  return (o._range = [x0, o.x1 ?? Math.max(b, x0 + 1)]);
}

// W: width when the caller already knows it. Reading clientWidth right
// after another chart changed forces a layout per chart.
// lite: only the size is set, for a chart that is not on screen yet;
// it stays _stale until it is painted.
function drawChart(wrap, W, lite) {
  wrap._stale = !!lite;
  const o = wrap._opts, page = S._mainView;
  if (CH.page !== page) { CH.page = page; CH.zoom = null; }
  const [f0, f1] = chartRange(o);
  let v0 = f0, v1 = f1;
  if (CH.zoom && CH.follow) { const w = CH.zoom[1] - CH.zoom[0]; CH.zoom = [Math.max(f0, f1 - w), f1]; }
  if (CH.zoom) {
    const a = Math.max(f0, CH.zoom[0]), b = Math.min(f1, CH.zoom[1]);
    if (b - a > 0 && (a > f0 || b < f1)) { v0 = a; v1 = b; }
  }
  const zoomed = v0 > f0 || v1 < f1, log = !o.linOnly && isLog(wrap);
  for (const [b, on] of [[wrap._lin, !log], [wrap._log, log]]) { b.classList.toggle("on", on); b.setAttribute("aria-pressed", String(on)); }
  wrap._reset.hidden = !zoomed;
  W = W || chartW(wrap);
  if (lite) {
    wrap._cv.style.width = W + "px";
    wrap._geo = { W, H: o.h || CHART_H, L: 52, R: 10, x0: v0, x1: v1, f0, f1 };
    return;
  }
  const hidden = hiddenFor(wrap._key);
  wrap._painted = true;
  wrap._geo = Object.assign(chartPaint(wrap._cv, Object.assign({}, o, { series: o.series.filter((s) => !hidden.has(s.name)), log, W,
    x0: v0, x1: v1, yx: zoomed ? [v0, v1] : null, step: o.step || (f1 - f0) / 100 })), { f0, f1 });
  if (HOVER.wrap === wrap) { HOVER.rect = null; hoverUpdate(); }
}

// Charts on screen redraw once per animation frame however many wheel
// or pointer events arrive in it; charts scrolled out of view keep their
// old drawing and are redrawn when they come into view (chartIO).
// Redrawing every chart of the Homes page for each pointermove made a
// 2 s drag take half a minute.
//
// Charts that scroll into view (or near it) are painted a few per
// frame: one always, more while the frame has spent under 6 ms
// on them. A fast scroll over a page of charts then never holds a frame
// for all of them at once; on a slow phone that was a visible hitch.
const paintQueue = new Set();
let paintQueued = false;
// Called while a frame is being prepared (observer or animation frame
// callback): paints queued charts for this frame and leaves the rest to
// the next one.
function paintPump() {
  const t0 = performance.now();
  for (const w of paintQueue) {
    paintQueue.delete(w);
    if (w.isConnected && w._stale) drawChart(w);
    if (performance.now() - t0 > 6) break;
  }
  if (paintQueue.size && !paintQueued) {
    paintQueued = true;
    requestAnimationFrame(() => { paintQueued = false; paintPump(); });
  }
}
const chartIO = typeof IntersectionObserver === "function" ? new IntersectionObserver((es) => {
  for (const e of es) {
    e.target._vis = e.isIntersecting;
    if (e.isIntersecting && e.target._stale) paintQueue.add(e.target);
  }
  paintPump();
}, { rootMargin: "200px 0px" }) : null;
// The observer's margin does not reach into a scrolling element (the
// page scrolls inside .scroll), so on its own it reports a chart only
// when its first pixel is showing. While something scrolls, charts
// within 300 px of the window are painted ahead, so they are ready when
// they arrive.
let aheadQueued = false;
document.addEventListener("scroll", () => {
  if (aheadQueued) return;
  aheadQueued = true;
  requestAnimationFrame(() => {
    aheadQueued = false;
    const vh = window.innerHeight;
    for (const w of document.querySelectorAll(".chartwrap")) {
      if (!w._stale) continue;
      const r = w.getBoundingClientRect();
      if (r.width && r.bottom >= -300 && r.top <= vh + 300) paintQueue.add(w);
    }
    paintPump();
  });
}, { capture: true, passive: true });
// Charts further down the page are painted one per idle period once
// the page has been still for a moment, nearest to the window first, so
// scrolling to them later finds them drawn: painting a chart in the
// frame it scrolls into view cost that frame on a slow phone. Bounded by
// PRE_MAX_PX canvas pixels in all (32 MB of backing store); past that,
// charts are painted when they come near the window, as before.
const PRE_MAX_PX = 8e6;
const idle = window.requestIdleCallback ? (f) => window.requestIdleCallback(f, { timeout: 1500 }) : (f) => setTimeout(f, 60);
let preTimer = 0;
function prepaintSoon() {
  clearTimeout(preTimer);
  preTimer = setTimeout(() => idle(prepaint), 300);
}
function prepaint() {
  if (document.hidden || CH.busy) return;
  const stale = [];
  let px = 0;
  for (const w of document.querySelectorAll("#main .chartwrap")) {
    if (w._stale) stale.push(w);
    if (w._painted) px += w._cv.width * w._cv.height;
  }
  if (!stale.length || px >= PRE_MAX_PX) return;
  const mid = window.innerHeight / 2;
  let best = null, dist = Infinity;
  for (const w of stale) {
    const r = w.getBoundingClientRect(), d = Math.abs((r.top + r.bottom) / 2 - mid);
    if (r.width && d < dist) { dist = d; best = w; }   // no width: inside a closed <details>
  }
  if (!best) return;
  drawChart(best);
  idle(prepaint);
}

let redrawQueued = false;
function redrawCharts() {
  if (redrawQueued) return;
  redrawQueued = true;
  requestAnimationFrame(() => {
    redrawQueued = false;
    // Widths first, then draw: no layout between the redraws.
    const todo = [];
    for (const w of document.querySelectorAll(".chartwrap")) {
      if (!chartIO || w._vis !== false) todo.push([w, chartW(w)]);
      else w._stale = true;
    }
    for (const [w, W] of todo) drawChart(w, W);
    prepaintSoon();
  });
}

// Sets the shared window; null, or one covering the whole range, resets.
function setZoom(z, wrap) {
  if (z && wrap) {
    const g = wrap._geo, full = g.f1 - g.f0, min = Math.max((wrap._opts.step || full / 100) * 4, full / 500);
    let [a, b] = z;
    if (b - a < min) { const c = (a + b) / 2; a = c - min / 2; b = c + min / 2; }
    if (b - a >= full) z = null;
    else {
      if (a < g.f0) { b += g.f0 - a; a = g.f0; }
      if (b > g.f1) { a -= b - g.f1; b = g.f1; }
      z = [a, b];
      CH.follow = b >= g.f1;
    }
  }
  CH.zoom = z;
  redrawCharts();
}

// Data x under a client x coordinate.
function chartX(wrap, clientX) {
  const g = wrap._geo, r = wrap._cv.getBoundingClientRect();
  const px = (clientX - r.left) * g.W / r.width;
  return g.x0 + (px - g.L) / (g.W - g.L - g.R) * (g.x1 - g.x0);
}

function zoomAt(wrap, c, f) {
  const g = wrap._geo;
  setZoom([c - (c - g.x0) * f, c + (g.x1 - c) * f], wrap);
}

function panBy(wrap, dx) {
  const g = wrap._geo;
  if (g.x0 <= g.f0 && g.x1 >= g.f1) return;
  setZoom([g.x0 + dx, g.x1 + dx], wrap);
}

function chartInput(wrap) {
  wrap.addEventListener("wheel", (e) => {
    e.preventDefault();
    zoomAt(wrap, chartX(wrap, e.clientX), Math.exp(Math.max(-100, Math.min(100, e.deltaY)) * (e.ctrlKey ? 0.01 : 0.002)));
  }, { passive: false });
  wrap.addEventListener("dblclick", () => setZoom(null));
  wrap.addEventListener("keydown", (e) => {
    const g = wrap._geo, span = g.x1 - g.x0, c = (g.x0 + g.x1) / 2;
    if (e.key === "+" || e.key === "=") zoomAt(wrap, c, 0.7);
    else if (e.key === "-" || e.key === "_") zoomAt(wrap, c, 1 / 0.7);
    else if (e.key === "ArrowLeft") panBy(wrap, -span * 0.2);
    else if (e.key === "ArrowRight") panBy(wrap, span * 0.2);
    else if (e.key === "0") setZoom(null);
    else if ((e.key === "l" || e.key === "L") && !wrap._opts.linOnly) { setLog(wrap, !isLog(wrap)); drawChart(wrap); }
    else return;
    e.preventDefault();
    // The redraw replaced the svg, not the wrapper, so focus stays.
  });
  // Pointers: one drags (a touch only once it moves clearly sideways),
  // two pinch.
  const pts = new Map();
  let drag = null, pinch = null;
  const end = (e) => {
    // A tap (touch or pen) shows the hover read-out for a few seconds.
    const p0 = pts.get(e.pointerId);
    if (e.type === "pointerup" && e.pointerType !== "mouse" && p0 && pts.size === 1 && !(drag && drag.cap) &&
      Math.abs(e.clientX - p0.x0) < 10 && Math.abs(e.clientY - p0.y0) < 10) hoverAt(wrap, e.clientX, e.clientY, 5000);
    if (e.type === "pointerleave" && e.pointerType === "mouse") hoverOff(wrap);
    pts.delete(e.pointerId);
    if (pts.size < 2) pinch = null;
    if (!pts.size) { drag = null; CH.busy = false; wrap.classList.remove("panning"); }
  };
  wrap.addEventListener("pointerdown", (e) => {
    if (e.button || e.target.closest("button")) return;
    pts.set(e.pointerId, { x: e.clientX, y: e.clientY, x0: e.clientX, y0: e.clientY });
    CH.busy = true;
    if (pts.size === 1) drag = { x: e.clientX, y: e.clientY, z: [wrap._geo.x0, wrap._geo.x1], on: e.pointerType === "mouse", id: e.pointerId };
    else if (pts.size === 2) {
      const [p, q] = [...pts.values()];
      pinch = { d: Math.abs(p.x - q.x) || 1, c: chartX(wrap, (p.x + q.x) / 2), z: [wrap._geo.x0, wrap._geo.x1] };
      drag = null;
    }
  });
  wrap.addEventListener("pointermove", (e) => {
    if (!pts.has(e.pointerId)) { if (e.pointerType === "mouse" && !e.target.closest("button")) hoverAt(wrap, e.clientX, e.clientY); return; }
    Object.assign(pts.get(e.pointerId), { x: e.clientX, y: e.clientY });
    if (pinch && pts.size === 2) {
      const [p, q] = [...pts.values()], f = pinch.d / (Math.abs(p.x - q.x) || 1), [a, b] = pinch.z;
      setZoom([pinch.c - (pinch.c - a) * f, pinch.c + (b - pinch.c) * f], wrap);
      e.preventDefault();
      return;
    }
    if (!drag || drag.id !== e.pointerId) return;
    const dx = e.clientX - drag.x, dy = e.clientY - drag.y;
    if (!drag.on) {
      if (Math.abs(dx) < 10 && Math.abs(dy) < 10) return;
      if (Math.abs(dx) <= Math.abs(dy) * 1.5) { drag = null; return; }   // vertical: page scroll
      drag.on = true;
    }
    if (!drag.cap) { drag.cap = true; hoverOff(); try { wrap.setPointerCapture(e.pointerId); } catch (x) { /* gone */ } wrap.classList.add("panning"); }
    const r = wrap._cv.getBoundingClientRect(), g = wrap._geo;
    const per = (drag.z[1] - drag.z[0]) / ((g.W - g.L - g.R) * r.width / g.W);
    const [a, b] = drag.z;
    if (a > g.f0 || b < g.f1) setZoom([a - dx * per, b - dx * per], wrap);
  });
  for (const t of ["pointerup", "pointercancel", "pointerleave"]) wrap.addEventListener(t, end);
}

// Marks the legend items of a panel whose series are hidden in every
// chart of the panel that has them.
function legendTargets(item, charts) {
  const name = item.dataset.name, color = item.dataset.color;
  return charts.map((w) => {
    let ss = w._opts.series.filter((s) => s.name === name || s.legend === name);
    if (!ss.length) ss = w._opts.series.filter((s) => s.color === color);
    return [w, ss.map((s) => s.name)];
  }).filter(([, n]) => n.length);
}

function syncLegend(panelEl) {
  if (!panelEl) return;
  const charts = [...panelEl.querySelectorAll(".chartwrap")];
  for (const it of panelEl.querySelectorAll(".legend .lg")) {
    const t = legendTargets(it, charts);
    it.disabled = !t.length;
    const off = t.length > 0 && t.every(([w, n]) => { const h = hiddenFor(w._key); return n.every((x) => h.has(x)); });
    it.classList.toggle("off", off);
    it.setAttribute("aria-pressed", String(!off));
  }
}

function toggleLegend(item) {
  const panelEl = item.closest(".panel");
  if (!panelEl) return;
  const t = legendTargets(item, [...panelEl.querySelectorAll(".chartwrap")]);
  const show = item.classList.contains("off");
  for (const [w, n] of t) {
    const h = hiddenFor(w._key);
    for (const x of n) if (show) h.delete(x); else h.add(x);
    setHidden(w._key, h);
    drawChart(w);
  }
  syncLegend(panelEl);
}

function legend(items) {
  return el("div", { class: "legend meta" }, items.map(([name, color]) => {
    const sw = el("span", { class: "sw" }); sw.style.background = color;
    const b = el("button", { class: "lg", type: "button", "aria-pressed": "true", title: "Show / hide", onclick: (e) => toggleLegend(e.currentTarget) }, sw, name);
    b.dataset.name = name; b.dataset.color = color;
    return b;
  }));
}

// 7 x 24 heatmap, rows = weekdays (Mon first), columns = local hours.
// Drawn at the width of its panel and redrawn when that changes.
const heatRO = typeof ResizeObserver === "function" ? new ResizeObserver((es) => {
  for (const e of es) {
    const cv = e.target.firstChild, W = clampW(e.contentRect.width);
    if (cv && e.target.isConnected && W !== cv._w) cv._draw(W);
  }
}) : null;
function heatmap(grid, label) {
  const L = 40, T = 4, H = T + 7 * 18 + 18;
  const max = Math.max(1, ...grid.flat());
  const s2 = cssVar("--s2"), deep = cssVar("--accent-deep"), acc = cssVar("--accent"), muted = cssVar("--muted");
  const steps = [s2, mix(s2, deep, 0.5), deep, mix(deep, acc, 0.5), acc];
  const days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"], hh = (h) => String(h).padStart(2, "0");
  const cellW = (W) => Math.floor((W - L - 4) / 24);
  let top = [0, 0, 0];
  grid.forEach((row, d) => row.forEach((v, h) => { if (v > top[0]) top = [v, d, h]; }));
  const cv = pixCanvas(chartW(), H, top[0] ? `${label}; busiest ${days[top[1]]} ${hh(top[2])}:00 (${top[0]})` : label, (c, px, W) => {
    const cw = cellW(W);
    c.fillStyle = cssVar("--s1"); c.fillRect(0, 0, W, H);
    c.font = `11px ${MONO_FONT}`; c.textBaseline = "alphabetic";
    grid.forEach((row, d) => {
      c.fillStyle = muted; c.textAlign = "right"; c.fillText(days[d], L - 6, T + d * 18 + 13);
      row.forEach((v, h) => {
        const x = px(L + h * cw), y = px(T + d * 18);
        c.fillStyle = steps[CL.heatStep(v, max)];
        c.fillRect(x, y, px(L + h * cw + cw - 2) - x, px(T + d * 18 + 16) - y);
      });
    });
    c.fillStyle = muted; c.textAlign = "left";
    for (const h of [0, 6, 12, 18, 23]) c.fillText(hh(h), L + h * cw, H - 2);
  }, (mx, my) => {
    const cw = cellW(cv._w), d = Math.floor((my - T) / 18), h = Math.floor((mx - L) / cw);
    if (d < 0 || d > 6 || h < 0 || h > 23 || mx < L) return null;
    const v = grid[d][h];
    return [[steps[CL.heatStep(v, max)], `${days[d]} ${hh(h)}:00 ${v}`]];
  });
  const wrap = el("div", { class: "heat" }, cv);
  if (heatRO) heatRO.observe(wrap);
  return wrap;
}

function panel(title, ...kids) {
  return el("div", { class: "card box panel" }, el("div", { class: "section" }, title), ...kids);
}
const SERIES = () => [cssVar("--accent"), cssVar("--amber"), cssVar("--text"), cssVar("--red"), cssVar("--muted"), cssVar("--accent-deep")];
const dayX = (days) => days.map((d) => Date.parse(d + "T12:00:00") / 1000);
const pct = (v) => (v === null || v === undefined ? "-" : `${(+v).toFixed(v < 1 ? 2 : 1)}%`);

// ---------------------------------------------------------------- stats views

async function renderStatsList(list) {
  list.append(el("div", { class: "section" }, "STATISTICS"));
  list.append(rowBtn({ stats: "overview" }, "Overview", "mesh nodes per day"));
  list.append(rowBtn({ stats: "traffic" }, "Traffic", "messages per channel, busy hours"));
  list.append(rowBtn({ stats: "talkers" }, "Chattiness", "top talkers, frequent ADVERTs"));
  list.append(rowBtn({ stats: "scope" }, "Region scope", "scoped vs unscoped, far nodes"));
  list.append(el("div", { class: "meta" }, "Noise floor, duty cycle and battery of the home nodes are on the Homes tab."));
}

async function renderStats(main, sel) {
  const days = S.statDays || 30;
  const pick = el("select", { "aria-label": "Window", onchange: (e) => { S.statDays = +e.target.value; renderMain(); } },
    [7, 30, 90, 365].map((d) => el("option", { value: d, selected: days === d }, `${d} days`)));
  const j = await api("/api/stats?days=" + days);
  const tb = el("div", { class: "toolbar" }, el("span", { class: "meta" }, "Window"), pick,
    el("span", { class: "meta" }, j.limit.duty_pct ? `${j.limit.mhz} MHz: EU ${j.limit.band}, ${j.limit.duty_pct}% duty cycle` : j.limit.band));
  const body = el("div", { class: "scroll" });
  main.append(tb, body);
  if (sel.stats === "traffic") return statsTraffic(body, j);
  if (sel.stats === "talkers") return statsTalkers(body, j, tb);
  if (sel.stats === "scope") return statsScope(body, j);
  return statsOverview(body, j);
}

// Stats > Overview: mesh-wide counts. Home node health (duty cycle,
// noise, packet mix per home) is on the Homes tab.
function statsOverview(body, j) {
  $("title").textContent = "Statistics";
  const xs = dayX(j.days), col = SERIES();
  body.append(panel("MESH NODES PER DAY", legend([["active", col[0]], ["new", col[1]]]),
    chart({ label: "Active and new nodes per day", log: true, xfmt: mmdd, step: 86400, ymin: 0,
      series: [{ name: "active", color: col[0], kind: "bar", pts: j.nodes.map((d, k) => [xs[k], d.active]) },
        { name: "new", color: col[1], kind: "line", pts: j.nodes.map((d, k) => [xs[k], d.new]) }] })));
}

function statsTraffic(body, j) {
  $("title").textContent = "Traffic";
  const xs = dayX(j.days), col = SERIES();
  const top = j.channels.slice(0, 6);
  body.append(panel("MESSAGES PER DAY",
    top.length ? [legend(top.map((c, i) => [c.channel, col[i % col.length]])),
      chart({ label: "Messages per day per channel", log: true, xfmt: mmdd, step: 86400, ymin: 0, stacked: true,
        series: top.map((c, i) => ({ name: c.channel, color: col[i % col.length], kind: "bar", pts: c.days.map((v, k) => [xs[k], v]) })) })]
      : el("div", { class: "empty small" }, "No messages in this window.")));
  const t = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {}, el("th", {}, "Channel"), el("th", {}, "Messages"), el("th", {}, "Per day"))));
  const tb = el("tbody");
  for (const c of j.channels) {
    const n = c.days.reduce((a, b) => a + b, 0);
    tb.append(el("tr", {}, el("td", {}, c.channel), el("td", {}, String(n)), el("td", { class: "meta" }, (n / j.days.length).toFixed(1))));
  }
  t.append(tb);
  body.append(panel("CHANNELS", t));
  body.append(panel("BUSIEST HOURS: MESSAGES", heatmap(j.msg_heat, "Messages by weekday and hour")));
  body.append(panel("BUSIEST HOURS: PACKETS RECEIVED", heatmap(j.rx_heat, "Packets received by weekday and hour"),
    el("div", { class: "meta" }, "All home nodes together, local time.")));
}

// Observed time a rate was computed over, e.g. "3 h 12 m" or "2 d 4 h".
function spanText(sec) {
  const m = Math.floor((sec || 0) / 60), h = Math.floor(m / 60), d = Math.floor(h / 24);
  return d ? `${d} d ${h % 24} h` : h ? `${h} h ${m % 60} m` : `${m} m`;
}
const rateText = (r) => (r == null ? "not enough data" : r.toFixed(2));

// Per-hour bars, oldest first, scaled to the row's own peak so a burst
// stands out even on a quiet row. Hover shows the hour and count.
function sparkline(vals, hour0) {
  const W = 96, H = 16, n = vals.length || 1, bw = Math.max(1, Math.floor(W / n));
  const max = Math.max(1, ...vals);
  const nz = vals.filter((v) => v), avg = nz.reduce((x, y) => x + y, 0) / (nz.length || 1);
  const burst = max > 2 && max >= 2 * avg;
  const acc = cssVar("--accent"), amber = cssVar("--amber");
  const color = (v) => (burst && v === max ? amber : acc);
  return pixCanvas(bw * n, H, `per hour, peak ${max}`, (c, px) => {
    c.clearRect(0, 0, bw * n, H);
    c.fillStyle = cssVar("--line"); c.fillRect(0, px(H - 1), bw * n, H - px(H - 1));
    const w = Math.max(1, bw - (bw > 2 ? 1 : 0));
    vals.forEach((v, i) => {
      if (!v) return;
      const h = Math.max(1, Math.round((H - 1) * v / max)), x = px(i * bw), y = px(H - h);
      c.fillStyle = color(v);
      c.fillRect(x, y, Math.max(px(i * bw + w) - x, px(1)), H - y);
    });
  }, (mx) => {
    const i = Math.floor(mx / bw), v = vals[i];
    return v ? [[color(v), `${hhmm(hour0 + i * 3600)} ${v}`]] : null;
  });
}

// Likely node for a 1-byte hash: a link when exactly one known node fits,
// otherwise "one of N" that lists the candidates on click (and on hover).
function likelyNode(r) {
  if (r.name && r.key) return nodeLink({ key: r.key, name: r.name });
  if (!r.n_cands) return el("span", { class: "meta" }, "unknown");
  const names = r.cands.map((c) => `${c.name || c.key.slice(0, 12)} (${ROLES[c.role] || "?"})`);
  const list = el("div", { class: "chips", hidden: true }, r.cands.map((c) => nodeLink(c)));
  const b = el("button", { class: "link meta", title: names.join("\n"), "aria-expanded": "false",
    onclick: () => { list.hidden = !list.hidden; b.setAttribute("aria-expanded", String(!list.hidden)); } },
    `one of ${r.n_cands}`);
  return el("span", {}, b, list);
}

const byNodeText = (o) => Object.entries(o || {}).map(([k, v]) => `${k} ${v}`).join(", ");
const kvText = (o) => Object.entries(o || {}).filter(([, v]) => v).sort((a, b) => b[1] - a[1]).map(([k, v]) => `${k} ${v}`).join(", ");

function trafficTable(head, rows, cells, t) {
  if (!rows.length) return el("div", { class: "empty small" }, "Nothing counted in this window yet.");
  const tbl = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {}, [...head, "Packets", "Per hour", "Per hour, last " + t.hours + " h"].map((h) => el("th", {}, h)))));
  const tb = el("tbody");
  for (const r of rows) tb.append(el("tr", { title: r.by_node ? "heard by: " + byNodeText(r.by_node) : null }, ...cells(r),
    el("td", {}, String(r.n)), el("td", { class: r.per_hour == null ? "meta" : "" }, rateText(r.per_hour)),
    el("td", {}, sparkline(r.spark, t.hour0))));
  tbl.append(tb);
  return tbl;
}

const TRAFFIC_TABS = [
  ["adverts", "ADVERTs"], ["dms", "DMs"], ["reqs", "Requests"], ["resps", "Responses"], ["channels", "Channels"],
  ["other", "Other types"], ["entry", "Entry repeaters"], ["chatty", "Chatty repeaters"]];

async function statsTalkers(body, j, tb) {
  $("title").textContent = "Chattiness";
  const hours = S.trafficHours || 24;
  tb.append(el("span", { class: "meta" }, "Packets"), el("select", { "aria-label": "Packet window",
    onchange: (e) => { S.trafficHours = +e.target.value; renderMain(); } },
    [[24, "24 h"], [72, "3 days"], [168, "7 days"], [336, "14 days"]].map(([v, l]) => el("option", { value: v, selected: hours === v }, l))));
  const tab = S.trafficTab || "adverts";
  body.append(el("div", { class: "tabs", role: "tablist" }, TRAFFIC_TABS.map(([id, label]) =>
    el("button", { class: "tab", role: "tab", "aria-selected": String(tab === id),
      onclick: () => { S.trafficTab = id; renderMain(); } }, label))));
  if (tab === "adverts") return statsAdverts(body, j);
  const t = await api("/api/stats/traffic?hours=" + hours);
  const note = (txt) => el("div", { class: "meta" }, txt);
  const spanNote = `Rates use the ${spanText(t.span_s)} the home nodes reported stats in this window; under 1 h shows "not enough data".`;
  const rateNote = `${spanNote} A packet heard by two home nodes counts once (the higher count per hour); hover a row for each home node's count.`;
  const hashCell = (r) => el("td", { class: "meta" }, r.hash);
  const src = (title, rows, what) => body.append(panel(title, trafficTable(["Source", "Likely node"], rows, (r) => [hashCell(r), el("td", {}, likelyNode(r))], t),
    note(`${what} by the 1-byte source hash in the packet header. The likely node is named when exactly one known node's key starts with that byte; otherwise "one of N" lists the candidates. ${rateNote}`)));
  if (tab === "dms") src("DIRECT MESSAGES (TXT_MSG)", t.dms, "DMs");
  else if (tab === "reqs") {
    src("REQUESTS (REQ)", t.reqs, "Requests");
    const an = t.anon;
    const senderCell = (r) => el("td", {}, r.key ? nodeLink({ key: r.key, name: r.name }) : el("span", { class: "meta" }, r.pub));
    body.append(panel("ANONYMOUS REQUESTS (LOGINS): BY SENDER", trafficTable(["Sender", "Heard by", "Targets", ""], an.senders, (r) => [
      senderCell(r), el("td", { class: "meta small" }, byNodeText(r.by_node)),
      el("td", { class: "meta small", title: kvText(r.targets) }, `${r.n_targets}: ${kvText(r.targets)}`),
      el("td", { class: "amber small" }, r.retrying.length ? `likely retrying (${r.retrying.join(", ")})` : "")], t),
      note(`ANON_REQ carries the sender's public key, so senders are exact (first 8 bytes shown when the node is unknown). Targets are 1-byte destination hashes. "Likely retrying" means ${an.retry_per_hour}/h or more to the same target. ${rateNote}`)));
    body.append(panel("ANONYMOUS REQUESTS (LOGINS): BY TARGET", trafficTable(["Target", "Likely repeater / room", "Senders"], an.targets, (r) => [
      hashCell(r), el("td", {}, likelyNode(r)), el("td", {}, String(r.n_senders))], t),
      note("Repeaters and room servers are preferred when several known nodes share the hash. ANON_REQ is also in the Other types totals.")));
  }
  else if (tab === "resps") src("RESPONSES (RESPONSE)", t.resps, "Responses");
  else if (tab === "channels") {
    body.append(panel("CHANNEL MESSAGES", trafficTable(["Channel", "Hash", "Type"], t.channels, (r) => [
      el("td", { class: r.names.length ? "" : "meta" }, r.names.length ? r.names.join(" / ") : "not on our nodes"),
      el("td", { class: "meta" }, r.hash), el("td", { class: "meta" }, r.type)], t),
      note(`Per channel only, no senders. Channels none of the home nodes has are listed by their channel hash. ${rateNote}`)));
  } else if (tab === "other") {
    body.append(panel("OTHER PACKET TYPES", trafficTable(["Home node", "Type"], t.other, (r) => [el("td", {}, r.node), el("td", {}, r.type)], t),
      note(`Every packet each home node received of the types not broken down elsewhere (PATH, ACK, TRACE, CONTROL, ...), from the 5-minute stats, so duplicates count. ${spanNote}`)));
  } else if (tab === "entry") {
    body.append(panel("ENTRY REPEATERS", trafficTable(["Hash", "Likely repeater", "By type"], t.entry, (r) => [
      hashCell(r), el("td", {}, likelyNode(r)), el("td", { class: "meta small" }, kvText(r.types))], t),
      note(`The first hop in a flood packet's path: the repeater that relayed it first, so roughly where traffic enters the mesh. Repeaters are preferred when several known nodes share the hash. ${rateNote}`)));
  } else {
    body.append(panel("MOST RELAYING (ANY POSITION IN THE PATH)", trafficTable(["Hash", "Likely repeater"], t.relays, (r) => [
      hashCell(r), el("td", {}, likelyNode(r))], t),
      note("How often each repeater appears anywhere in the path of flood packets our home nodes heard.")));
    body.append(panel("MOST TRANSMITTING THEMSELVES", trafficTable(["Hash", "Likely node", "Made of"], t.tx, (r) => [
      hashCell(r), el("td", {}, likelyNode(r)), el("td", { class: "meta small" }, kvText(r.parts))], t),
      note(`Own ADVERTs, packets we heard directly from it as the last hop, and 0-hop packets it sent. ${rateNote}`)));
  }
  if (t.overflow) body.append(note(`${t.overflow} packets did not fit a home node's per-interval table and are not attributed.`));
}

function statsAdverts(body, j) {
  const a = j.adverts;
  const t = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {},
    ["Node", "Role", "ADVERTs", "Per hour", "Over", ""].map((h) => el("th", {}, h)))));
  const tb = el("tbody");
  for (const n of a.nodes) {
    tb.append(el("tr", {}, el("td", {}, nodeLink({ key: n.key, name: n.name })), el("td", { class: "meta" }, ROLES[n.role] || "?"),
      el("td", {}, String(n.adverts)), el("td", { class: n.chatty ? "amber" : n.per_hour == null ? "meta" : "" }, rateText(n.per_hour)),
      el("td", { class: "meta" }, spanText(n.span_s)),
      el("td", { class: "amber small" }, n.chatty ? "advertises often" : "")));
  }
  t.append(tb);
  body.append(panel(`ADVERTS PER HOUR (LAST ${a.days} DAYS)`, a.nodes.length ? t : el("div", { class: "empty small" }, "No heard nodes. Turn on `log nodes on`."),
    el("div", { class: "meta" }, `Flagged at ${a.threshold}/h or more. A home node reports a node at most once per 5 minutes, so 12/h is the most this can show. An ADVERT heard by two home nodes counts once. Rates use only the time the observing home nodes were reporting stats ("Over"); under 1 h shows "not enough data".`)));
  const tt = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {}, el("th", {}, "Sender"), el("th", {}, "Messages"))));
  const tbb = el("tbody");
  for (const r of j.talkers) tbb.append(el("tr", {}, el("td", {}, r.sender), el("td", {}, String(r.n))));
  tt.append(tbb);
  body.append(panel(`TOP TALKERS (${j.days.length} DAYS)`, j.talkers.length ? tt : el("div", { class: "empty small" }, "No messages logged.")));
}

// Share bar: one segment per [label, count, colour], widths by share.
function shareBar(parts) {
  const tot = parts.reduce((a, p) => a + p[1], 0);
  const bar = el("div", { class: "share" });
  for (const [label, n, color] of parts) {
    if (!n) continue;
    const seg = el("span", { title: `${label} ${n}` });
    seg.style.width = (100 * n / tot).toFixed(2) + "%";
    seg.style.background = color;
    bar.append(seg);
  }
  return tot ? bar : el("div", { class: "empty small" }, "no data");
}
const share = (n, tot) => (tot ? `${n} (${(100 * n / tot).toFixed(0)}%)` : String(n));

function statsScope(body, j) {
  $("title").textContent = "Region scope";
  const s = j.scope, col = SERIES();
  const parts = (b) => [["unscoped", b.none, cssVar("--muted")], ["known region", b.known, col[0]], ["unknown code", b.unknown, cssVar("--amber")]];
  const cards = el("div", { class: "cards" });
  for (const f of s.floods) {
    const tot = f.none + f.known + f.unknown;
    cards.append(el("div", { class: "card box" }, el("div", { class: "section" }, f.node.toUpperCase()),
      shareBar(parts(f)),
      el("dl", { class: "kv" },
        el("dt", {}, "Unscoped"), el("dd", {}, share(f.none, tot)),
        el("dt", {}, "Known region"), el("dd", { class: "acc" }, share(f.known, tot)),
        el("dt", {}, "Unknown code"), el("dd", { class: "amber" }, share(f.unknown, tot)))));
  }
  body.append(panel("FLOODS HEARD BY SCOPE", legend(parts({}).map((p) => [p[0], p[2]])),
    s.floods.some((f) => f.none + f.known + f.unknown) ? cards : el("div", { class: "empty small" }, "No tagged stats yet (needs `log stats on` and firmware with region tagging)."),
    el("div", { class: "meta" }, "RF floods first heard per home node, from the 5-minute stats.")));

  const g = s.groups;
  const gt = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {},
    ["ADVERTs from", "", "Unscoped", "Known", "Unknown", "Regions", "Not tagged"].map((h) => el("th", {}, h)))));
  const gb = el("tbody");
  for (const [k, label] of [["far_km", `> ${s.far_km_limit} km`], ["far_hops", `>= ${s.far_hops_limit} hops`], ["near", "near, fewer hops"], ["all", "all nodes"]]) {
    const b = g[k], tot = b.none + b.known + b.unknown;
    const bar = shareBar(parts(b)); bar.classList.add("narrow");
    gb.append(el("tr", {}, el("td", {}, label), el("td", {}, bar), el("td", {}, share(b.none, tot)),
      el("td", { class: "acc" }, share(b.known, tot)), el("td", { class: "amber" }, share(b.unknown, tot)),
      el("td", { class: "meta" }, Object.entries(b.regions).map(([r, n]) => `${r} ${n}`).join(", ") || "-"),
      el("td", { class: "meta" }, String(b.untagged))));
  }
  gt.append(gb);
  const homes = Object.keys(s.homes);
  body.append(panel("FAR AWAY OR MANY HOPS", gt,
    el("div", { class: "meta" }, homes.length
      ? `Distance from the nearest home node (${homes.join(", ")}). Counts pushed ADVERT observations, not nodes; LAN copies are left out.`
      : "No home node position (set lat / lon in its homehub.ini section, or let it advertise one): only the hop rule applies.")));

  const nt = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {},
    ["Node", "Role", "Km", "Max hops", "Last scope", "Unscoped", "Known", "Unknown"].map((h) => el("th", {}, h)))));
  const nb = el("tbody");
  for (const n of s.nodes) {
    nb.append(el("tr", {}, el("td", {}, nodeLink({ key: n.key, name: n.name })), el("td", { class: "meta" }, ROLES[n.role] || "?"),
      el("td", {}, n.km === null ? "-" : String(Math.round(n.km))), el("td", {}, String(n.max_hops)),
      scopeEl("td", n.last_scope, null, 0), el("td", {}, String(n.none)), el("td", { class: "acc" }, String(n.known)),
      el("td", { class: "amber" }, String(n.unknown))));
  }
  nb.childElementCount || nb.append(el("tr", {}, el("td", { class: "meta", colspan: 8 }, "No far nodes in this window.")));
  nt.append(nb);
  body.append(panel(`FAR NODES (${s.nodes.length} of ${s.far_nodes})`, nt));
}

// RSSI / SNR of one mesh node over time per home node, with the margin
// over that home node's noise floor.
async function signalPanel(key) {
  const days = S.sigDays || 7;
  const [j, chg] = await Promise.all([api(`/api/stats/node?key=${encodeURIComponent(key)}&days=${days}`),
    api("/api/changes").catch(() => ({ changes: [] }))]);
  const pick = el("select", { "aria-label": "Window", onchange: (e) => { S.sigDays = +e.target.value; renderMain(); } },
    [1, 7, 30, 365].map((d) => el("option", { value: d, selected: days === d }, `${d} day${d > 1 ? "s" : ""}`)));
  const obs = Object.keys(j.observers).sort(), col = SERIES();
  const out = el("div", { class: "stack" }, el("div", { class: "toolbar" }, el("span", { class: "meta" }, "Signal over"), pick,
    el("span", { class: j.per_hour != null && j.per_hour >= j.threshold ? "amber" : "meta" },
      j.per_hour == null ? `${j.adverts} ADVERTs, not enough data for a rate (${spanText(j.span_s)} observed)`
        : `${j.adverts} ADVERTs, ${j.per_hour}/h over ${spanText(j.span_s)}${j.per_hour >= j.threshold ? " (advertises often)" : ""}`)));
  if (!obs.length) { out.append(el("div", { class: "empty small" }, "No hourly signal data in this window.")); return out; }
  const xf = days > 1 ? mmdd : hhmm;
  const ser = [];
  obs.forEach((o, i) => {
    ser.push({ name: `${o} rssi`, color: homeColor(o), kind: "line", pts: j.observers[o].map((r) => [r.hour, r.rssi]) });
    if (j.observers[o].some((r) => r.noise !== null))
      ser.push({ name: `${o} noise`, color: mix(homeColor(o), cssVar("--s1"), 0.55), kind: "line", pts: j.observers[o].map((r) => [r.hour, r.noise]) });
  });
  out.append(panel("RSSI AND NOISE FLOOR (dBm, HOURLY)",
    legend(obs.flatMap((o, i) => [[`${o} rssi`, homeColor(o)], [`${o} noise floor`, mix(homeColor(o), cssVar("--s1"), 0.55)]])),
    chart({ label: "RSSI per home node", xfmt: xf, step: 3600, vlines: changeLines(chg.changes.filter((c) => obs.includes(c.home))), series: ser })));
  out.append(panel("SNR AND MARGIN OVER NOISE FLOOR (dB)", legend(obs.flatMap((o, i) => [[`${o} snr`, homeColor(o)], [`${o} margin`, mix(homeColor(o), cssVar("--text"), 0.5)]])),
    chart({ label: "SNR and margin", xfmt: xf, step: 3600, vlines: changeLines(chg.changes.filter((c) => obs.includes(c.home))),
      series: obs.flatMap((o, i) => [
        { name: `${o} snr`, color: homeColor(o), kind: "line", pts: j.observers[o].map((r) => [r.hour, r.snr]) },
        { name: `${o} margin`, color: mix(homeColor(o), cssVar("--text"), 0.5), kind: "line", pts: j.observers[o].map((r) => [r.hour, r.margin]) }]) }),
    el("div", { class: "meta" }, "Margin = average RSSI minus the home node's average noise floor in the same hour.")));
  return out;
}

// ---------------------------------------------------------------- keys

// ------------------------------------------------------------- alert settings

// Short-lived message in the corner (role=status, read by screen readers).
// kind: "ok" or "err"; errors stay until the next toast or a click.
function toast(text, kind) {
  let t = $("toast");
  if (!t) { t = el("div", { id: "toast", role: "status", "aria-live": "polite", onclick: () => t.classList.remove("show") });
    document.body.append(t); }
  t.textContent = text; t.className = "toast show " + (kind || "ok");
  clearTimeout(toast.timer);
  if (kind !== "err") toast.timer = setTimeout(() => t.classList.remove("show"), 2500);
}

const ALERT_UNITS = { minutes: "min", pct: "%", count: "msgs", db: "dB", hops: "hops", hours: "h", per_hour: "/h", free_pct: "% free", at: "", reports: "reports", rearm_min: "min re-arm", hold_mv: "mV hold" };

async function renderAlerts(main) {
  $("title").textContent = "Discord alerts";
  const j = await api("/api/alerts");
  const msg = el("div", { class: "small", role: "status" });
  const inputs = {};
  const tbl = el("table", { class: "grid-t" },
    el("tr", {}, el("th", {}, "On"), el("th", {}, "Alert"), el("th", {}, "Setting"), el("th", {}, "")));
  for (const [id, t] of Object.entries(j.types)) {
    const on = el("input", { type: "checkbox", "aria-label": t.label });
    on.checked = t.enabled;
    const ps = {};
    const cell = el("td", {});
    for (const [k, v] of Object.entries(t.params)) {
      const [lo, hi] = t.limits[k];
      const inp = k === "at" ? el("input", { value: v, size: "5", pattern: "[0-2][0-9]:[0-5][0-9]", "aria-label": t.label + " time" })
        : el("input", { type: "number", min: lo, max: hi, value: v, style: null, "aria-label": `${t.label} ${k}` });
      if (k !== "at") inp.style.width = "5em";
      ps[k] = inp; cell.append(inp, " ", ALERT_UNITS[k] || k, " ");
    }
    inputs[id] = { on, ps };
    tbl.append(el("tr", {}, el("td", {}, on), el("td", {}, t.label, t.override ? el("span", { class: "meta" }, " (own webhook)") : null),
      cell, el("td", {}, el("button", { class: "ghost btn", title: "Send a test through this type's webhook",
        onclick: () => test(id) }, "Test"))));
  }
  const g = j.global;
  const cd = el("input", { type: "number", min: 0, max: 1440, value: g.cooldown_min, "aria-label": "Cooldown minutes" });
  const qs = el("input", { value: g.quiet_start, size: "5", placeholder: "22:00", "aria-label": "Quiet hours start" });
  const qe = el("input", { value: g.quiet_end, size: "5", placeholder: "07:00", "aria-label": "Quiet hours end" });
  // Every change is saved right away (debounced for typing), so a toggle
  // cannot be lost by leaving the page without pressing Save.
  let saveTimer = null;
  const autosave = () => { clearTimeout(saveTimer); saveTimer = setTimeout(save, 600); };
  async function save() {
    clearTimeout(saveTimer);
    const types = {};
    for (const [id, x] of Object.entries(inputs)) {
      const params = {};
      for (const [k, inp] of Object.entries(x.ps)) params[k] = k === "at" ? inp.value : +inp.value;
      types[id] = { enabled: x.on.checked, params };
    }
    try {
      await api("/api/alerts/settings", { method: "POST", body: JSON.stringify({
        global: { cooldown_min: +cd.value, quiet_start: qs.value.trim(), quiet_end: qe.value.trim() }, types }) });
      msg.className = "small acc"; msg.textContent = "Saved.";
      toast("Alert settings saved", "ok");
    } catch (e) {
      msg.className = "small red"; msg.textContent = "Not saved: " + e.message;
      toast("Alert settings not saved: " + e.message, "err");
    }
  }
  async function test(type) {
    msg.className = "small meta"; msg.textContent = "Sending...";
    try { await api("/api/alerts/test", { method: "POST", body: JSON.stringify(type ? { type } : {}) });
      msg.className = "small acc"; msg.textContent = "Test alert sent."; }
    catch (e) { msg.className = "small red"; msg.textContent = (e.body && e.body.detail) || e.message; }
  }
  const log = el("table", { class: "grid-t" },
    el("tr", {}, el("th", {}, "When"), el("th", {}, "Alert"), el("th", {}, "Kind"), el("th", {}, "Result")));
  for (const r of j.log) log.append(el("tr", {}, el("td", { class: "meta" }, when(r.t)), el("td", {}, r.title),
    el("td", { class: "meta" }, r.kind), el("td", { class: r.status === "sent" ? "acc" : r.status === "failed" ? "red" : "amber" },
      r.status + (r.detail ? ": " + r.detail : ""))));
  for (const x of Object.values(inputs)) { x.on.addEventListener("change", save);
    for (const inp of Object.values(x.ps)) inp.addEventListener("change", autosave); }
  for (const inp of [cd, qs, qe]) inp.addEventListener("change", autosave);
  main.append(el("div", { class: "scroll" },
    panel("WEBHOOK",
      el("div", { class: j.webhook ? "acc" : "amber" }, j.webhook ? "Webhook configured." : "No webhook configured."),
      el("div", { class: "meta" }, "The URL lives in the secret file discord_webhook in secrets_dir (one per type: discord_webhook.<type>). "
        + `It is never shown here. Message text in alerts: ${j.include_text ? "on" : "off"} ([alerts] discord_include_text). `
        + `Rate limit: ${j.rate.max} posts per ${j.rate.minutes} min.`),
      el("div", { class: "toolbar" }, el("button", { class: "btn", onclick: () => test(null) }, "Send test alert"))),
    panel("ALERT TYPES", tbl,
      el("div", { class: "toolbar" }, el("span", { class: "meta" }, "Cooldown"), cd, el("span", { class: "meta" }, "min | Quiet hours"),
        qs, el("span", { class: "meta" }, "to"), qe, el("button", { class: "btn", onclick: save }, "Save")), msg),
    panel(`OPEN CONDITIONS (${j.active.length})`, j.active.length
      ? el("ul", {}, j.active.map((a) => el("li", {}, `${a.key} since ${when(a.since)}${a.notified ? "" : " (not sent yet)"}`)))
      : el("div", { class: "meta" }, "None.")),
    panel("RECENT ALERTS", j.log.length ? log : el("div", { class: "meta" }, "No alerts yet."))));
}

// ---------------------------------------------------------------- coverage
// Coverage-walk logs a T-Deck uploaded. Colours match the T-Deck Map
// overlay: reply with 0 hops = accent, reply through repeaters = amber,
// lost = red; better results are drawn on top. Home nodes are never
// drawn here (the hub also strips positions near them at upload).

const COV_PRIO = (p) => (!p.ok ? 1 : p.hops ? 2 : 3);
const covColor = (p) => (!p.ok ? cssVar("--red") : p.hops ? cssVar("--amber") : cssVar("--accent"));
const covNum = (v, unit) => (v === null || v === undefined ? "-" : `${Math.round(v * 10) / 10}${unit}`);

function covTip(p) {
  const t = p.time ? new Date(p.time * 1000).toISOString().slice(0, 19).replace("T", " ") : "no time";
  return [`${t}  ${p.mode}  ${p.ok ? "reply" : "lost"}`,
    `down ${covNum(p.rssi, " dBm")} / ${covNum(p.snr, " dB")}  hops ${p.hops ?? "-"}${p.path ? "  " + p.path : ""}`,
    `up   ${covNum(p.up_rssi, " dBm")} / ${covNum(p.up_snr, " dB")}  hops ${p.up_hops ?? "-"}${p.up_path ? "  " + p.up_path : ""}`,
    p.rtt_ms ? `rtt ${p.rtt_ms} ms` : "", S.cov && S.cov.logs.length > 1 ? p.log : ""].filter(Boolean).join("\n");
}

async function renderCoverage(main, sel) {
  const all = sel.cov === "*";
  $("title").textContent = all ? "Coverage: all logs" : "Coverage: " + sel.cov;
  const logs = (S.cov && S.cov.logs) || [];
  if (!logs.length) { main.append(el("div", { class: "empty" }, "No coverage logs uploaded yet.")); return; }
  const j = await api("/api/coverage/points" + (all ? "" : "?name=" + encodeURIComponent(sel.cov)));
  const pts = j.points.filter((p) => ML.validPos(p.lat, p.lon));
  const shown = all ? logs : logs.filter((l) => l.name === sel.cov);
  const tot = shown.reduce((a, l) => ({ rows: a.rows + l.rows, ok: a.ok + l.ok, lost: a.lost + l.lost, stripped: a.stripped + l.stripped }),
    { rows: 0, ok: 0, lost: 0, stripped: 0 });
  const bar = el("div", { class: "toolbar meta" },
    legend([["reply, 0 hops", cssVar("--accent")], ["reply via repeaters", cssVar("--amber")], ["lost", cssVar("--red")]]),
    `${tot.rows} rows: ${tot.ok} ok, ${tot.lost} lost, ${pts.length} drawn` + (tot.stripped ? `, ${tot.stripped} near a home not drawn` : "") + ".");
  if (!all) {
    bar.append(el("button", { class: "btn ghost", onclick: async () => {
      if (!confirm(`Delete coverage log ${sel.cov}?`)) return;
      await api("/api/coverage/delete", { method: "POST", body: JSON.stringify({ name: sel.cov }) });
      S.sel = { cov: "*" }; await renderList(); renderMain();
    } }, "Delete log"));
  }
  main.append(bar);
  if (!pts.length) { main.append(el("div", { class: "empty" }, "No row of this log has a usable position.")); return; }
  // One map widget per selection, so switching logs fits the new points
  // while a refresh of the same log keeps pan and zoom.
  if (!S.covMap || S.covMapSel !== sel.cov) { S.covMap = mapWidget(); S.covMapSel = sel.cov; }
  const m = S.covMap;
  m.setData({ nodes: pts, fitTo: pts, color: covColor, prio: COV_PRIO, label: () => null, cluster: false, dot: 3,
    tip: covTip, onClick: () => {} });
  main.append(m.root);
  requestAnimationFrame(() => m.layout());
}

function setView(v) { S.view = v; S.sel = null; S.mesh = null; renderList().then(renderMain); }

document.addEventListener("keydown", (e) => {
  const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement.tagName);
  if (e.altKey && /^[1-8]$/.test(e.key)) { e.preventDefault(); setView(["chan", "dm", "mesh", "nodes", "stats", "search", "settings", "cov"][+e.key - 1]); return; }
  if (typing) { if (e.key === "Escape") document.activeElement.blur(); return; }
  // Escape leaves the focus of the network graph, wherever the keyboard focus is.
  if (e.key === "Escape" && S.graphW && S.graphW.root.isConnected && S.graphW.focusId) { e.preventDefault(); S.graphW.setFocus(-1); return; }
  if (e.key === "/") { e.preventDefault(); setView("search"); setTimeout(() => $("q") && $("q").focus(), 0); }
  else if (e.key === "c") { const c = $("compose"); if (c) { e.preventDefault(); c.focus(); } }
  else if (e.key === "j" || e.key === "k") {
    const rows = [...document.querySelectorAll("#list .row")];
    if (!rows.length) return;
    let i = rows.indexOf(document.activeElement);
    i = e.key === "j" ? Math.min(rows.length - 1, i + 1) : Math.max(0, i - 1);
    rows[i].focus();
  }
});

// One refresh of the open view, unless the user is typing or dragging a chart.
function refreshView() {
  const a = document.activeElement;
  if (a && /^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName) && !a.classList.contains("vfind")) return;
  if (CH.busy) return;   // a chart drag / pinch is in progress
  if (S.view === "settings") return;   // keep unsaved alert settings
  renderList(true).then(() => renderMain(true)).catch(() => {});
}

// The server answered from an expired cache entry (X-Stale) and is
// recomputing the rollup in the background: the view is refreshed again
// shortly after, at most three times between two periodic refreshes.
const STALE = { timer: 0, tries: 0 };
function staleSoon() {
  if (STALE.timer || STALE.tries >= 3) return;
  STALE.tries++;
  STALE.timer = setTimeout(() => { STALE.timer = 0; refreshView(); }, 2500);
}

async function boot() {
  S.icons = await fetch("/static/pixel_icons.json").then((r) => r.json()).catch(() => ({}));
  paintIcons(document);
  const me = await api("/api/me"); S.csrf = me.csrf; S.myNames = me.my_names || []; S.mapTiles = me.map_tiles || "";
  S.nodes = await api("/api/nodes"); battWarn();
  setHomes(S.homes); renderHomeFilter();
  document.querySelectorAll(".tab").forEach((t) => t.addEventListener("click", () => setView(t.dataset.view)));
  $("logout").addEventListener("click", async () => { await api("/logout", { method: "POST", body: "{}" }); location.href = "/login"; });
  $("menu").addEventListener("click", () => document.body.classList.toggle("nav-open"));
  if (matchMedia("(max-width: 760px)").matches) document.body.classList.add("nav-open");
  await renderList(); await renderMain();
  // Refresh the open conversation unless the user is typing.
  setInterval(() => {
    $("clock").textContent = new Date().toTimeString().slice(0, 5);
    // Stats change every 5 minutes; redraw the charts once a minute only.
    S.tick = (S.tick || 0) + 1;
    if ((S.view === "stats" || S.view === "nodes") && S.tick % 4) return;
    STALE.tries = 0;
    refreshView();
  }, 15000);
}
boot();
