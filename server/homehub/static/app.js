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

async function api(path, opts) {
  const o = Object.assign({ headers: {} }, opts || {});
  if (o.method === "POST") { o.headers["X-CSRF"] = S.csrf; o.headers["Content-Type"] = "application/json"; }
  const r = await fetch(path, o);
  if (r.status === 401 && path.startsWith("/api/")) { location.href = "/login"; throw new Error("login"); }
  const j = await r.json().catch(() => ({}));
  if (!r.ok) { const e = new Error(j.error || ("error " + r.status)); e.status = r.status; e.body = j; throw e; }
  return j;
}

function when(t) {
  if (!t) return "";
  const d = new Date(t * 1000), now = new Date();
  const hm = d.toTimeString().slice(0, 5);
  return d.toDateString() === now.toDateString() ? hm : d.toISOString().slice(0, 10) + " " + hm;
}

// Which home nodes heard a message, each with its own signal.
function seenText(m) {
  const seen = m.seen || [];
  return el("span", { class: "chips" }, seen.map((s) => el("span", { class: "chip" },
    s.rssi === null || s.rssi === undefined ? s.node : `${s.node} ${s.rssi}dBm ${(+s.snr).toFixed(1)}dB ${s.hops}h`)));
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

async function renderList() {
  const list = $("list"); list.replaceChildren();
  document.querySelectorAll(".tab").forEach((t) => t.setAttribute("aria-selected", t.dataset.view === S.view));
  if (S.view === "chan") {
    const rows = await api("/api/channels");
    list.append(el("div", { class: "section" }, "CHANNELS"));
    if (!rows.length) list.append(el("div", { class: "empty small" }, "No channel messages yet."));
    for (const r of rows) list.append(rowBtn({ channel: r.channel }, r.channel, `${r.n} msg ${when(r.last)}`));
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
    list.append(rowBtn({ mesh: "diff" }, "Compare homes", "only A / only B / both"));
    list.append(rowBtn({ mesh: "map" }, "Map", `${j.nodes.filter((n) => n.lat !== null).length} with a location`));
    list.append(el("div", { class: "section" }, "BY LAST HEARD"));
    if (!j.nodes.length) list.append(el("div", { class: "empty small" }, "No nodes yet. Turn on `log nodes on` on a home node."));
    for (const n of j.nodes) list.append(rowBtn({ key: n.key }, n.name || n.key.slice(0, 12),
      `${ROLES[n.role] || "?"} | ${heardBy(n)} | best ${dbm(n.best_rssi)} | ${ago(n.last_seen)}`));
  } else if (S.view === "nodes") {
    list.append(el("div", { class: "section" }, "HOME NODES"));
    for (const n of S.nodes) list.append(rowBtn({ node: n.name }, n.name, n.api ? "log + send API" : "log only"));
  } else {
    list.append(el("div", { class: "section" }, "SEARCH"));
    const inp = el("input", { id: "q", type: "search", placeholder: "text or sender", "aria-label": "Search", style: null });
    inp.style.width = "100%";
    inp.addEventListener("keydown", (e) => { if (e.key === "Enter") { S.sel = { q: inp.value }; renderMain(); } });
    list.append(inp, el("div", { class: "meta" }, "Enter to search all stored messages."));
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

// ---------------------------------------------------------------- main

async function renderMain() {
  const main = $("main"); main.replaceChildren();
  const sel = S.sel;
  if (S.view === "nodes") return renderNodes(main, sel);
  if (S.view === "mesh") return renderMesh(main, sel || { mesh: "all" });
  if (!sel) {
    main.append(el("div", { class: "empty" }, S.view === "search" ? "Type a search on the left." : "Pick a conversation."));
    $("title").textContent = "Home hub";
    return;
  }
  let qs, title;
  if (sel.channel) { qs = "channel=" + encodeURIComponent(sel.channel); title = sel.channel; }
  else if (sel.ident) { qs = `ident=${encodeURIComponent(sel.ident)}&peer=${encodeURIComponent(sel.peer)}`; title = `${sel.ident} <- ${sel.peer}`; }
  else { qs = "q=" + encodeURIComponent(sel.q || ""); title = "Search: " + (sel.q || ""); }
  $("title").textContent = title;
  const msgs = (await api("/api/messages?limit=200&" + qs)).reverse();
  const tl = el("div", { class: "timeline", tabindex: "0", "aria-label": "Messages", role: "log" });
  if (!msgs.length) tl.append(el("div", { class: "empty" }, "Nothing here yet."));
  for (const m of msgs) {
    const where = sel.q ? (m.channel || `${m.ident} <-> ${m.peer_key}`) + " | " : "";
    const who = m.type === "out" ? `${m.sender} (sent from hub)` : (m.sender || "?");
    tl.append(el("div", { class: "msg box" + (m.type === "out" ? " out" : "") },
      el("div", { class: "meta" }, el("span", { class: "who" }, who), "  ", where, when(m.ts || m.received)),
      el("div", { class: "text" }, m.text),
      seenText(m)));
  }
  main.append(tl);
  tl.scrollTop = tl.scrollHeight;
  if (!sel.q) main.append(composer(sel));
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

async function renderNodes(main, sel) {
  $("title").textContent = "Nodes";
  const nodes = await api("/api/nodes"); S.nodes = nodes;
  const cards = el("div", { class: "cards" });
  if (!nodes.length) cards.append(el("div", { class: "empty" }, "No nodes in homehub.ini."));
  for (const n of nodes) {
    if (sel && sel.node && sel.node !== n.name) continue;
    const st = n.stats || {}, ps = n.status;
    let poll = "no api_url";
    let cls = "meta";
    if (ps) {
      if (ps.code === 200) { const b = ps.body; poll = `ok: send queue ${b.queue}, log queue ${b.log_queue}, ${b.idents} identities, ${b.sent} sent`; cls = "acc"; }
      else { poll = `${ps.code || "no answer"}: ${ps.body && ps.body.error || ""}`; cls = "red"; }
      poll += ` (${when(ps.at)})`;
    }
    const dl = el("dl", { class: "kv" },
      el("dt", {}, "Name on air"), el("dd", {}, st.reported_name || "-"),
      el("dt", {}, "Last log POST"), el("dd", {}, st.last_post ? when(st.last_post) : "never"),
      el("dt", {}, "Posts"), el("dd", {}, `${st.posts || 0} (${st.events || 0} new, ${st.dups || 0} dup, ${st.rejected || 0} rejected)`),
      el("dt", {}, "GET /status"), el("dd", { class: cls }, poll),
      el("dt", {}, "Push feed"), el("dd", { class: n.feed && n.feed.last_error ? "amber" : "" }, feedText(n.feed)),
      el("dt", {}, "Identities"), el("dd", {}, n.identities.join(", ") || "-"),
      el("dt", {}, "Channels"), el("dd", {}, n.channels.join(", ") || "-"));
    cards.append(el("div", { class: "card box" }, el("div", { class: "section" }, n.name.toUpperCase()), dl));
  }
  main.append(cards);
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
  if (sel.mesh === "diff") return renderDiff(main, obs);
  if (sel.mesh === "map") return renderMap(main, j);
  $("title").textContent = "Heard nodes";
  const days = el("select", { "aria-label": "Window", onchange: (e) => { S.days = +e.target.value; S.mesh = null; renderList().then(renderMain); } },
    [1, 7, 30, 365].map((d) => el("option", { value: d, selected: (S.days || 7) === d }, `${d} day${d > 1 ? "s" : ""}`)));
  const t = el("table", { class: "grid-t" },
    el("thead", {}, el("tr", {}, el("th", {}, "Node"), el("th", {}, "Role"), ...obs.map((o) => el("th", {}, o)),
      el("th", {}, "Last heard"))));
  const tb = el("tbody");
  for (const n of j.nodes) {
    const by = Object.fromEntries(n.seen.map((s) => [s.observer, s]));
    tb.append(el("tr", {}, el("td", {}, nodeLink(n)), el("td", { class: "meta" }, ROLES[n.role] || "?"),
      ...obs.map((o) => sigCell(by[o])), el("td", { class: "meta" }, ago(n.last_seen))));
  }
  t.append(tb);
  main.append(el("div", { class: "toolbar" }, el("span", { class: "meta" }, `${j.nodes.length} nodes heard in`), days),
    el("div", { class: "scroll" }, j.nodes.length ? t : el("div", { class: "empty" }, "No heard nodes in this window.")));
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
        el("dt", {}, "Source"), el("dd", { class: "meta" }, s.source === "pull" ? "node table (pull)" : "push"))));
  }
  const t = el("table", { class: "grid-t" }, el("thead", {}, el("tr", {},
    ["When", "Home", "RSSI", "SNR", "Hops", "Path", "Via"].map((h) => el("th", {}, h)))));
  const tb = el("tbody");
  for (const h of n.history) {
    tb.append(el("tr", {}, el("td", { class: "meta" }, when(h.received)), el("td", {}, h.observer),
      el("td", {}, dbm(h.rssi)), el("td", {}, db(h.snr)), el("td", {}, String(h.hops ?? "-")),
      el("td", {}, pathText(h.path, 1)), el("td", { class: "meta" }, h.via_lan ? "LAN" : h.source)));
  }
  t.append(tb);
  main.append(el("div", { class: "scroll" }, el("div", { class: "card box" }, head), cards,
    el("div", { class: "section" }, "HISTORY"), t));
}

async function renderDiff(main, obs) {
  $("title").textContent = "Compare homes";
  S.diffA = S.diffA || obs[0]; S.diffB = S.diffB || obs[1] || obs[0];
  const pick = (v, set) => el("select", { "aria-label": "Home node", onchange: (e) => { set(e.target.value); renderMain(); } },
    obs.map((o) => el("option", { value: o, selected: o === v }, o)));
  const d = await api(`/api/mesh/diff?days=${S.days || 7}&a=${encodeURIComponent(S.diffA)}&b=${encodeURIComponent(S.diffB)}`);
  const col = (title, rows, fn) => el("div", { class: "card box col" },
    el("div", { class: "section" }, `${title} (${rows.length})`),
    rows.length ? rows.map(fn) : el("div", { class: "empty small" }, "none"));
  const one = (side) => (r) => el("div", { class: "drow" }, nodeLink(r),
    el("span", { class: "meta" }, `${dbm(r[side].best_rssi)} ${r[side].hops ?? "-"}h ${ago(r[side].last_seen)}`));
  const both = (r) => {
    const better = r.delta === null ? "" : r.delta > 0 ? d.a : r.delta < 0 ? d.b : "equal";
    return el("div", { class: "drow" }, nodeLink(r),
      el("span", { class: "meta" }, `${d.a} ${dbm(r.a_side.best_rssi)} | ${d.b} ${dbm(r.b_side.best_rssi)}`),
      r.delta === null ? null : el("span", { class: r.delta === 0 ? "meta" : "small acc" },
        r.delta === 0 ? " equal" : ` ${better} +${Math.abs(r.delta)}dB`));
  };
  main.append(el("div", { class: "toolbar" }, pick(S.diffA, (v) => { S.diffA = v; }), el("span", { class: "meta" }, "vs"),
    pick(S.diffB, (v) => { S.diffB = v; })),
  el("div", { class: "diff scroll" }, col("Only " + d.a, d.only_a, one("a_side")),
    col("Both", d.both, both), col("Only " + d.b, d.only_b, one("b_side"))));
}

// Plain plot of the nodes with a location: equirectangular, scaled to the
// bounding box, no map tiles. Square pixel markers, no antialiasing.
function renderMap(main, j) {
  $("title").textContent = "Map";
  const pts = j.nodes.filter((n) => n.lat !== null && n.lon !== null);
  if (!pts.length) { main.append(el("div", { class: "empty" }, "No heard node has sent a location.")); return; }
  const css = getComputedStyle(document.documentElement);
  const C = (v) => css.getPropertyValue(v).trim();
  const [a, b] = j.observers;
  const color = (n) => {
    const o = n.seen.map((s) => s.observer);
    return o.includes(a) && o.includes(b) ? C("--accent") : o.includes(a) ? C("--amber") : C("--text");
  };
  const W = 640, H = 420, pad = 24;
  const cv = el("canvas", { width: W, height: H, class: "map", "aria-label": "Plot of node locations" });
  const g = cv.getContext("2d"); g.imageSmoothingEnabled = false;
  let x0 = Math.min(...pts.map((p) => p.lon)), x1 = Math.max(...pts.map((p) => p.lon));
  let y0 = Math.min(...pts.map((p) => p.lat)), y1 = Math.max(...pts.map((p) => p.lat));
  const k = Math.cos(((y0 + y1) / 2) * Math.PI / 180);
  const span = Math.max((x1 - x0) * k, y1 - y0, 0.01);
  const sc = Math.min(W - 2 * pad, H - 2 * pad) / span;
  const cx = (x0 + x1) / 2, cy = (y0 + y1) / 2;
  const px = (p) => [Math.round(W / 2 + (p.lon - cx) * k * sc), Math.round(H / 2 - (p.lat - cy) * sc)];
  g.fillStyle = C("--s1"); g.fillRect(0, 0, W, H);
  g.fillStyle = C("--line");
  for (let x = 0; x < W; x += 40) g.fillRect(x, 0, 1, H);
  for (let y = 0; y < H; y += 40) g.fillRect(0, y, W, 1);
  g.font = "12px 'Ark Pixel 12', monospace"; g.textBaseline = "top";
  const hits = [];
  for (const p of pts) {
    const [x, y] = px(p);
    g.fillStyle = color(p); g.fillRect(x - 3, y - 3, 6, 6);
    g.fillStyle = C("--muted"); g.fillText(p.name || p.key.slice(0, 6), x + 6, y - 6);
    hits.push([x, y, p]);
  }
  cv.addEventListener("click", (e) => {
    const r = cv.getBoundingClientRect(), mx = (e.clientX - r.left) * W / r.width, my = (e.clientY - r.top) * H / r.height;
    const h = hits.find(([x, y]) => Math.abs(x - mx) < 8 && Math.abs(y - my) < 8);
    if (h) { S.sel = { key: h[2].key }; markCurrent(); renderMain(); }
  });
  const km = (span * 111).toFixed(span * 111 < 10 ? 1 : 0);
  main.append(el("div", { class: "toolbar meta" },
    el("span", { class: "amber" }, `# only ${a}`), el("span", {}, `# only ${b || "-"}`), el("span", { class: "acc" }, "# both"),
    `${pts.length} nodes, view about ${km} km across. Click a marker.`), el("div", { class: "scroll" }, cv));
}

// ---------------------------------------------------------------- keys

function setView(v) { S.view = v; S.sel = null; S.mesh = null; renderList().then(renderMain); }

document.addEventListener("keydown", (e) => {
  const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement.tagName);
  if (e.altKey && /^[1-5]$/.test(e.key)) { e.preventDefault(); setView(["chan", "dm", "mesh", "nodes", "search"][+e.key - 1]); return; }
  if (typing) { if (e.key === "Escape") document.activeElement.blur(); return; }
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

async function boot() {
  S.icons = await fetch("/static/pixel_icons.json").then((r) => r.json()).catch(() => ({}));
  paintIcons(document);
  const me = await api("/api/me"); S.csrf = me.csrf;
  S.nodes = await api("/api/nodes");
  document.querySelectorAll(".tab").forEach((t) => t.addEventListener("click", () => setView(t.dataset.view)));
  $("logout").addEventListener("click", async () => { await api("/logout", { method: "POST", body: "{}" }); location.href = "/login"; });
  $("menu").addEventListener("click", () => document.body.classList.toggle("nav-open"));
  if (matchMedia("(max-width: 760px)").matches) document.body.classList.add("nav-open");
  await renderList(); await renderMain();
  // Refresh the open conversation unless the user is typing.
  setInterval(() => {
    $("clock").textContent = new Date().toTimeString().slice(0, 5);
    const a = document.activeElement;
    if (a && /^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName)) return;
    renderList().then(renderMain).catch(() => {});
  }, 15000);
}
boot();
