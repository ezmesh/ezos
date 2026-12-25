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

function seenText(m) {
  return (m.seen || []).map((s) => s.rssi === null || s.rssi === undefined ? s.node
    : `${s.node} ${s.rssi}dBm ${(+s.snr).toFixed(1)}dB ${s.hops}h`).join(" | ");
}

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
      el("div", { class: "meta" }, seenText(m))));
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
      el("dt", {}, "Identities"), el("dd", {}, n.identities.join(", ") || "-"),
      el("dt", {}, "Channels"), el("dd", {}, n.channels.join(", ") || "-"));
    cards.append(el("div", { class: "card box" }, el("div", { class: "section" }, n.name.toUpperCase()), dl));
  }
  main.append(cards);
}

// ---------------------------------------------------------------- keys

function setView(v) { S.view = v; S.sel = null; renderList(); renderMain(); }

document.addEventListener("keydown", (e) => {
  const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement.tagName);
  if (e.altKey && /^[1-4]$/.test(e.key)) { e.preventDefault(); setView(["chan", "dm", "nodes", "search"][+e.key - 1]); return; }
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
