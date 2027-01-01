/* rusp.js -- Rusp's browser client (part of Rusp, same license).
 * - Live views: [rusp-live] roots joined over the cable WebSocket; events from
 *   rusp-click / rusp-submit / rusp-change / rusp-blur / rusp-focus / rusp-keydown /
 *   rusp-keyup (+ rusp-value-*, rusp-debounce, rusp-throttle, rusp-target);
 *   the server's diffs merged into a copy of the template, the DOM morphed;
 *   live patch and navigation links, streams, JS commands, hooks, reconnects.
 * - Turbo Streams without Turbo: <turbo-stream> elements, <turbo-cable-stream-source>,
 *   and forms with data-rusp-stream submitted with fetch. (With Turbo loaded, Turbo does these.)
 * Speaks the actioncable-v1-json subprotocol on <meta name="action-cable-url"> or /cable. */
(() => {
  "use strict";
  const subs = new Map();
  let ws = null, open = false, queue = [], retry = 0, everOpen = false;
  let latency = +(sessionStorage.getItem("rusp:latency") || 0);

  function cableURL() {
    const m = document.querySelector('meta[name="action-cable-url"]');
    const u = m ? m.content : "/cable";
    if (/^wss?:/.test(u)) return u;
    return (location.protocol === "https:" ? "wss://" : "ws://") + location.host + u;
  }
  function rawSend(s) { if (latency) setTimeout(() => ws && ws.readyState === 1 && ws.send(s), latency); else ws.send(s); }
  function send(obj) {
    const s = JSON.stringify(obj);
    if (open) rawSend(s); else queue.push(s);
  }
  function connect() {
    ws = new WebSocket(cableURL(), ["actioncable-v1-json", "actioncable-unsupported"]);
    ws.onmessage = (e) => {
      const m = JSON.parse(e.data);
      if (m.type === "welcome") {
        const again = everOpen;
        open = true; retry = 0; everOpen = true;
        for (const [id, s] of subs) { ws.send(JSON.stringify({ command: "subscribe", identifier: id })); if (s.joined) s.joined(again); }
        queue.forEach((q) => ws.send(q)); queue = [];
        return;
      }
      if (m.type) return; // ping, confirm_subscription, reject_subscription, disconnect
      const s = subs.get(m.identifier);
      if (!s) return;
      if (latency) setTimeout(() => s.handler(m.message), latency); else s.handler(m.message);
    };
    ws.onclose = () => {
      if (open) for (const s of subs.values()) if (s.lost) s.lost();
      open = false;
      setTimeout(connect, Math.min(5000, 200 * 2 ** retry++));
    };
  }
  function subscribe(identifier, handler, joined, lost) {
    const id = typeof identifier === "string" ? identifier : JSON.stringify(identifier);
    subs.set(id, { handler, joined, lost });
    if (!ws) connect(); else if (open) { ws.send(JSON.stringify({ command: "subscribe", identifier: id })); if (joined) joined(false); }
    return id;
  }
  function unsubscribe(id) {
    if (subs.delete(id) && open) ws.send(JSON.stringify({ command: "unsubscribe", identifier: id }));
  }
  function perform(id, data) { send({ command: "message", identifier: id, data: JSON.stringify(data) }); }
  // a live view's messages go in the short form [n, data] (the server
  // routes it to the subscription {"channel":"Live","n":n})
  function performLive(n, data) {
    const s = "[" + n + "," + JSON.stringify(data) + "]";
    if (open) rawSend(s); else queue.push(s);
  }

  // ---- morphing: patch the live DOM to match new server HTML ---------------
  let streamOps = [];
  function same(a, b) {
    return a.nodeType === b.nodeType && a.nodeName === b.nodeName && (a.nodeType !== 1 || (a.id || "") === (b.id || ""));
  }
  function keyed(parent, n) {
    if (n.nodeType !== 1 || !n.id) return null;
    for (let c = parent.firstChild; c; c = c.nextSibling) if (c.nodeType === 1 && c.id === n.id) return c;
    return null;
  }
  function morphChildren(to, from) {
    let cur = to.firstChild;
    for (const n of Array.from(from.childNodes)) {
      if (cur && same(cur, n)) { morphNode(cur, n); cur = cur.nextSibling; continue; }
      const k = keyed(to, n); // an element with the same id further on: moved
      if (k && k !== cur) { to.insertBefore(k, cur); morphNode(k, n); continue; }
      to.insertBefore(n, cur); added(n);
    }
    while (cur) { const next = cur.nextSibling; removed(cur); to.removeChild(cur); cur = next; }
  }
  // rusp-update="stream" (a stream's container), "append" or "prepend":
  // children stay; new ones (by id) go in, known ones are morphed in place
  function morphStream(a, b, mode) {
    const marker = b.querySelector(":scope > template[rusp-stream]");
    const op = marker ? streamOps[+marker.getAttribute("rusp-stream")] : null;
    if (marker) marker.remove();
    if (!op && mode === "stream") return;
    const [ats, dels, reset, limit] = op || [[], [], 0, 0];
    const dflt = mode === "prepend" ? 0 : -1;
    if (reset) while (a.firstChild) { removed(a.firstChild); a.removeChild(a.firstChild); }
    dels.forEach((id) => { const el = document.getElementById(id); if (el && a.contains(el)) { removed(el); el.remove(); } });
    Array.from(b.children).forEach((c, i) => {
      const old = c.id ? keyed(a, c) : null;
      if (old) { morphNode(old, c); return; }
      const at = ats[i] == null ? dflt : ats[i];
      if (at === -1) a.appendChild(c); else a.insertBefore(c, a.children[at] || null);
      added(c);
    });
    if (limit > 0) while (a.children.length > limit) { removed(a.lastElementChild); a.lastElementChild.remove(); }
    if (limit < 0) while (a.children.length > -limit) { removed(a.firstElementChild); a.firstElementChild.remove(); }
  }
  function morphNode(a, b) {
    if (a.nodeType !== 1) { if (a.nodeValue !== b.nodeValue) a.nodeValue = b.nodeValue; return; }
    if (a.hasAttribute("rusp-ignore")) return;
    const changed = attrs(a, b);
    const tag = a.tagName, focused = a === document.activeElement;
    if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") {
      if (focused && tag !== "SELECT") { if (changed) updated(a); return; } // never fight the user's typing
      if (a.type === "checkbox" || a.type === "radio") a.checked = b.hasAttribute("checked");
      else if (tag === "INPUT") a.value = b.getAttribute("value") || "";
      else if (tag === "TEXTAREA") a.value = b.textContent;
      if (tag === "INPUT") { if (changed) updated(a); return; }
    }
    const up = a.getAttribute("rusp-update");
    if (up === "stream" || up === "append" || up === "prepend") morphStream(a, b, up);
    else if (up !== "ignore") morphChildren(a, b);
    if (tag === "SELECT" && !focused) Array.from(a.options).forEach((o) => { o.selected = o.hasAttribute("selected"); });
    if (changed || a.hasAttribute("rusp-hook")) updated(a);
  }
  // JS commands' classes and styles stay as the client set them
  const KEEP = new Set(["style", "class"]);
  function attrs(a, b) {
    let changed = false;
    const kept = a.ruspJs; // attributes a JS command set
    for (const at of Array.from(a.attributes)) if (!b.hasAttribute(at.name) && !(kept && kept.has(at.name))) { a.removeAttribute(at.name); changed = true; }
    for (const at of Array.from(b.attributes)) {
      if (a.getAttribute(at.name) === at.value) continue;
      if (kept && KEEP.has(at.name) && kept.has(at.name)) continue;
      a.setAttribute(at.name, at.value); changed = true;
    }
    return changed;
  }
  function fragment(html) { const t = document.createElement("template"); t.innerHTML = html; return t.content; }

  // ---- hooks: Rusp.hooks.Name = { mounted() {}, updated() {}, destroyed() {} } ---
  const hooks = {};
  function hookOf(el) {
    if (el.ruspHook) return el.ruspHook;
    const def = hooks[el.getAttribute("rusp-hook")];
    if (!def) return null;
    const root = el.closest("[rusp-live]");
    const h = Object.create(def);
    h.el = el;
    h.pushEvent = (event, value = {}, done) => { if (root) live(root).push(event, value, null, done); };
    h.pushEventTo = (target, event, value = {}) => { const t = typeof target === "string" ? document.querySelector(target) : target; if (t) pushFrom(t, event, value); };
    h.handleEvent = (name, cb) => { if (root) root.addEventListener("rusp:" + name, (e) => cb(e.detail)); };
    h.js = () => ({ exec: (cmd) => runJS(el, cmd) });
    el.ruspHook = h;
    return h;
  }
  function call(el, name) { const h = hookOf(el); if (h && h[name]) try { h[name](); } catch (e) { console.error(e); } }
  function added(n) {
    if (n.nodeType !== 1) return;
    if (n.hasAttribute("rusp-hook")) call(n, "mounted");
    n.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "mounted"));
    feedback(n);
  }
  function removed(n) {
    if (n.nodeType !== 1) return;
    if (n.hasAttribute("rusp-hook")) call(n, "destroyed");
    n.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "destroyed"));
  }
  function updated(el) { if (el.hasAttribute("rusp-hook")) call(el, "updated"); }

  // ---- the template copy: statics + slots -> HTML ----------------------------
  // A tree is {s: tid, 0: slot, 1: slot, ...}; a loop {s: tid, d: [[slots], ...]};
  // a stream's loop also has st: [[at...], [deleted ids], reset, limit].
  function merge(old, d) {
    if (typeof d === "string" || typeof d === "number") return d;
    if (d.s != null) return d; // rendered in full
    if (old == null || typeof old !== "object") return d;
    if (d.k || d.n != null) { // a loop's changes
      const items = old.d || [], k = d.k || {}, n = d.n == null ? items.length : d.n, out = new Array(n);
      for (let i = 0; i < n; i++) {
        const e = k[i];
        if (e === undefined) out[i] = items[i];
        else if (typeof e === "number") out[i] = items[e];
        else if (Array.isArray(e)) out[i] = e;
        else { const it = items[i].slice(); for (const x in e) it[x] = merge(it[x], e[x]); out[i] = it; }
      }
      return { s: old.s, d: out };
    }
    const t = Object.assign({}, old);
    for (const x in d) t[x] = merge(old[x], d[x]);
    return t;
  }
  // a slot "\u0001<id>" holds live component <id>, rendered from its own tree
  function render(v, st, comps) {
    if (v == null) return "";
    if (typeof v !== "object") {
      if (typeof v === "string" && v.charCodeAt(0) === 1 && comps) {
        const id = v.slice(1);
        return '<div rusp-component="' + id + '">' + render(comps[id], st, comps) + "</div>";
      }
      return String(v);
    }
    const s = st[v.s];
    if (!s) throw new Error("rusp: statics " + v.s + " missing");
    let out = "";
    if (v.d) {
      if (v.st) { streamOps.push(v.st); out += '<template rusp-stream="' + (streamOps.length - 1) + '"></template>'; }
      for (const item of v.d) {
        out += s[0];
        for (let i = 1; i < s.length; i++) out += render(item[i - 1], st, comps) + s[i];
      }
      return out;
    }
    out = s[0];
    for (let i = 1; i < s.length; i++) out += render(v[i - 1], st, comps) + s[i];
    return out;
  }
  // a stream's items are in the DOM once applied: the copy forgets them
  function dropStreams(v) {
    if (v == null || typeof v !== "object") return v;
    if (v.st) return { s: v.s, d: [] };
    if (v.d) return v;
    const t = Object.assign({}, v);
    for (const x in t) if (x !== "s") t[x] = dropStreams(t[x]);
    return t;
  }

  // ---- live views -------------------------------------------------------------
  let seq = 0;
  const lives = new Map(); // subscription id -> view
  class LiveView {
    constructor(root) {
      this.root = root; this.tree = null; this.statics = {}; this.comps = {}; this.pending = []; this.joinedOnce = false;
      root.ruspView = this;
      const ident = { channel: "Live", n: ++seq };
      this.n = ident.n;
      this.id = subscribe(ident, (m) => this.reply(m), (again) => this.join(again), () => this.lost());
      lives.set(this.id, this);
      this.timers();
    }
    join(again) {
      this.pending = [{ join: true }];
      this.statics = {}; this.tree = null; this.comps = {};
      performLive(this.n, { action: "j", t: this.root.getAttribute("rusp-token"), u: location.href });
      if (again) this.root.classList.remove("rusp-disconnected");
      this.recover = again;
    }
    lost() {
      this.root.classList.add("rusp-disconnected");
      this.root.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "disconnected"));
      this.pending.forEach((p) => done(p));
      this.pending = [];
    }
    timers() {
      (this.ticks || []).forEach(clearInterval);
      const every = this.root.getAttribute("rusp-every");
      this.ticks = every ? every.split(",").map((spec) => {
        const [ms, ev] = spec.split(":");
        return setInterval(() => { if (open) this.push(ev, {}); }, +ms);
      }) : [];
    }
    push(event, value, el, cb, target) {
      const msg = { action: "e", e: event };
      if (value && Object.keys(value).length) msg.v = value;
      if (target != null) msg.c = target;
      this.send(msg, el, cb);
    }
    send(msg, el, cb, kind) {
      if (el) loading(el, kind || "click", true);
      this.pending.push({ el, cb, kind: kind || "click" });
      performLive(this.n, msg);
    }
    reply(m) {
      // [diff]: pushed (handle_info on the server), the answer to no message
      const pushed = Array.isArray(m);
      if (pushed) m = m[0] || {};
      if (m.type) return;
      const p = pushed ? null : this.pending.shift();
      if (m.err) overlay(m.err); else if (window.__ruspErr) overlay(null);
      if (m.redirect) { location.href = m.redirect; return; }
      if (m.t) Object.assign(this.statics, m.t);
      let html = null;
      if (m.tok) this.comps = {};
      if (m.c) for (const id in m.c) this.comps[id] = merge(this.comps[id], m.c[id]);
      if (m.s != null || m.c || Object.keys(m).some((k) => /^\d+$/.test(k))) {
        const d = {};
        for (const k in m) if (k === "s" || /^\d+$/.test(k)) d[k] = m[k];
        this.tree = merge(this.tree, d);
        streamOps = [];
        try { html = render(this.tree, this.statics, this.comps); } catch (e) { console.error(e); }
      }
      if (m.tok) { // a live navigation mounted another view
        this.root.setAttribute("rusp-token", m.tok);
        if (m.lv) this.root.setAttribute("rusp-live", m.lv);
        if (m.ev) this.root.setAttribute("rusp-every", m.ev); else this.root.removeAttribute("rusp-every");
        this.timers();
        const mode = this.navMode || "push";
        this.navMode = null;
        if (mode !== "none") history[mode === "replace" ? "replaceState" : "pushState"](hstate(this.root, "nav"), "", m.nav);
        if (mode !== "none") window.scrollTo(0, 0);
      }
      if (html != null) {
        morphChildren(this.root, fragment(html));
        this.tree = dropStreams(this.tree);
        for (const id in this.comps) this.comps[id] = dropStreams(this.comps[id]);
        feedback(this.root);
        scan();
      }
      if (m.p) history.pushState(hstate(this.root, "patch"), "", m.p);
      if (m.pr) history.replaceState(hstate(this.root, "patch"), "", m.pr);
      if (m.title != null) document.title = m.title;
      if (m.nav && !m.tok) navigate(this, m.nav, "push");
      if (m.navr) navigate(this, m.navr, "replace");
      (m.e || []).forEach(([name, detail]) => this.root.dispatchEvent(new CustomEvent("rusp:" + name, { bubbles: true, detail })));
      if (p) done(p, m);
      if (p && p.join && this.recover) { this.recover = false; recoverForms(this); }
      if (p && p.join && this.joinedOnce) this.root.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "reconnected"));
      if (p && p.join) this.joinedOnce = true;
    }
    destroy() {
      (this.ticks || []).forEach(clearInterval);
      lives.delete(this.id); unsubscribe(this.id);
    }
  }
  function live(root) { return root.ruspView || new LiveView(root); }
  function done(p, m) {
    if (p.el) loading(p.el, p.kind, false);
    if (p.cb) try { p.cb(m || {}); } catch (e) { console.error(e); }
  }
  function loading(el, kind, on) {
    el.classList.toggle("rusp-" + kind + "-loading", on);
    const dw = el.getAttribute("rusp-disable-with");
    if (on) {
      if (kind === "submit") el.querySelectorAll("[type=submit],button:not([type])").forEach((b) => { b.ruspWas = b.disabled; b.disabled = true; });
      if (dw != null) { el.ruspText = el.innerText; el.innerText = dw; }
    } else {
      if (kind === "submit") el.querySelectorAll("[type=submit],button:not([type])").forEach((b) => { b.disabled = !!b.ruspWas; });
      if (dw != null && el.ruspText != null) { el.innerText = el.ruspText; el.ruspText = null; }
    }
  }
  function navigate(view, url, mode) {
    view.navMode = mode;
    view.send({ action: "nav", u: new URL(url, location.href).href });
  }
  // after a reconnect, forms with rusp-change send what the user typed
  function recoverForms(view) {
    view.root.querySelectorAll("form[rusp-change]").forEach((f) => {
      if (f.getAttribute("rusp-auto-recover") === "ignore") return;
      const ev = f.getAttribute("rusp-auto-recover") || f.getAttribute("rusp-change");
      view.push(ev, Object.assign(formValues(f), values(f), { _target: "" }));
    });
  }
  function scan() {
    document.querySelectorAll("[rusp-live]").forEach(live);
    for (const [, v] of lives) if (!v.root.isConnected) v.destroy();
  }

  // ---- development: errors over the page, and Rusp.enableLatencySim(ms) -------
  function overlay(text) {
    let o = document.getElementById("rusp-error-overlay");
    window.__ruspErr = !!text;
    if (!text) { if (o) o.remove(); return; }
    if (!o) {
      o = document.createElement("div");
      o.id = "rusp-error-overlay";
      o.style.cssText = "position:fixed;inset:auto 1rem 1rem 1rem;max-height:50vh;overflow:auto;z-index:2147483647;" +
        "background:#1d1f21;color:#f8d7da;font:13px/1.45 ui-monospace,monospace;padding:1rem 1.25rem;border-radius:8px;" +
        "box-shadow:0 8px 32px rgba(0,0,0,.4);white-space:pre-wrap;border-left:4px solid #e5534b";
      o.onclick = () => o.remove();
      document.body.appendChild(o);
    }
    o.textContent = text + "\n\n(click to dismiss)";
  }

  // ---- events -------------------------------------------------------------------
  function values(el) {
    const v = {};
    for (const at of el.attributes) if (at.name.startsWith("rusp-value-")) v[at.name.slice(11)] = at.value;
    return v;
  }
  function formValues(form) {
    const v = {};
    new FormData(form).forEach((val, k) => { if (typeof val === "string") v[k] = k in v ? v[k] + "," + val : val; });
    return v;
  }
  // rusp-target: a component's id (@myself) or a selector inside one
  function targetOf(el) {
    const t = el.getAttribute("rusp-target");
    if (t == null) return null;
    if (/^\d+$/.test(t)) return +t;
    const n = document.querySelector(t);
    const c = n && n.closest("[rusp-component]");
    return c ? +c.getAttribute("rusp-component") : null;
  }
  function pushFrom(el, event, value, kind) {
    const root = el.closest("[rusp-live]");
    if (!root) return;
    if (event.charAt(0) === "[") { runJS(el, event); return; }
    const v = live(root);
    const msg = { action: "e", e: event };
    if (value && Object.keys(value).length) msg.v = value;
    const t = targetOf(el);
    if (t != null) msg.c = t;
    v.send(msg, el, null, kind);
  }

  // JS commands: rusp-click='[["toggle",{"to":"#menu"}],["push",{"event":"opened"}]]'
  // (Rusp::JS in Ruby writes them), run in the browser without a round trip.
  function runJS(el, cmd) {
    let ops;
    try { ops = typeof cmd === "string" ? JSON.parse(cmd) : cmd; } catch (e) { console.error("rusp: bad JS command", cmd); return; }
    for (const [op, a = {}] of ops) {
      const els = a.to ? (a.to === "closest" ? [el] : Array.from(document.querySelectorAll(a.to))) : [el];
      const keep = (n, name) => { (n.ruspJs || (n.ruspJs = new Set())).add(name); };
      const time = a.time == null ? 200 : a.time;
      const trans = (n, list, after) => {
        if (!list || !list.length) { after && after(); return; }
        const [run, start, end] = list.map((x) => (x || "").split(/\s+/).filter(Boolean));
        n.classList.add(...run, ...start); keep(n, "class");
        requestAnimationFrame(() => { n.classList.remove(...start); n.classList.add(...end); });
        setTimeout(() => { n.classList.remove(...run, ...end); after && after(); }, time);
      };
      els.forEach((n) => {
        switch (op) {
          case "show": n.style.display = a.display || ""; if (getComputedStyle(n).display === "none") n.style.display = a.display || "block"; keep(n, "style"); trans(n, a.transition); break;
          case "hide": trans(n, a.transition, () => { n.style.display = "none"; }); keep(n, "style"); break;
          case "toggle": runJS(n, [[getComputedStyle(n).display === "none" ? "show" : "hide", Object.assign({}, a, { to: null })]]); break;
          case "add_class": n.classList.add(...a.names.split(/\s+/)); keep(n, "class"); break;
          case "remove_class": n.classList.remove(...a.names.split(/\s+/)); keep(n, "class"); break;
          case "toggle_class": a.names.split(/\s+/).forEach((c) => n.classList.toggle(c)); keep(n, "class"); break;
          case "transition": trans(n, a.transition); break;
          case "set_attr": n.setAttribute(a.attr[0], a.attr[1]); keep(n, a.attr[0]); break;
          case "remove_attr": n.removeAttribute(a.attr); keep(n, a.attr); break;
          case "toggle_attr": if (n.getAttribute(a.attr[0]) === a.attr[1]) n.removeAttribute(a.attr[0]); else n.setAttribute(a.attr[0], a.attr[1]); keep(n, a.attr[0]); break;
          case "focus": n.focus(); break;
          case "focus_first": { const f = n.querySelector("input,button,select,textarea,a[href],[tabindex]"); if (f) f.focus(); break; }
          case "dispatch": n.dispatchEvent(new CustomEvent(a.event, { bubbles: true, detail: a.detail || {} })); break;
          case "exec": { const c = n.getAttribute(a.attr); if (c) runJS(n, c); break; }
        }
      });
      if (op === "push") { const src = a.target ? document.querySelector(a.target) || el : el; pushFrom(src, a.event, Object.assign(values(el), a.value || {})); }
      if (op === "navigate" || op === "patch") linkTo(el, a.href, op, a.replace);
    }
  }
  function linkTo(el, href, kind, replace) {
    const root = document.querySelector("[rusp-live][rusp-main]") || el.closest("[rusp-live]") || document.querySelector("[rusp-live]");
    if (!root) { location.href = href; return; }
    const v = live(root), url = new URL(href, location.href).href;
    if (kind === "patch") { history[replace ? "replaceState" : "pushState"](hstate(root, "patch"), "", url); v.send({ action: "p", u: url }); }
    else navigate(v, url, replace ? "replace" : "push");
  }

  // live uploads: <input type="file" rusp-upload="avatar"> (live_file_input);
  // each file announced, then sent in 64 KiB chunks, one reply each
  const CHUNK = 65536;
  function b64(buf) {
    const b = new Uint8Array(buf);
    let s = "";
    for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode.apply(null, b.subarray(i, i + 0x8000));
    return btoa(s);
  }
  async function upload(input) {
    const root = input.closest("[rusp-live]");
    if (!root) return;
    const v = live(root), name = input.getAttribute("rusp-upload");
    const ask = (msg) => new Promise((res) => v.send(msg, null, res));
    for (const file of Array.from(input.files)) {
      const m = await ask({ action: "u", n: name, f: file.name, s: file.size, t: file.type || "" });
      if (!m.u) { input.dispatchEvent(new CustomEvent("rusp:upload-error", { bubbles: true, detail: { file: file.name, error: m.uerr } })); continue; }
      for (let off = 0; off < file.size; off += CHUNK) {
        const r = await ask({ action: "uc", r: m.u, d: b64(await file.slice(off, off + CHUNK).arrayBuffer()) });
        if (r.uerr) break;
      }
    }
    input.value = "";
  }
  document.addEventListener("change", (e) => {
    const input = e.target.closest && e.target.closest("input[type=file][rusp-upload]");
    if (input) upload(input);
  });

  // rusp-debounce="300" (or "blur") and rusp-throttle="300" on any event element
  const timers = new WeakMap();
  function rate(el, fire, textual) {
    const db = el.getAttribute("rusp-debounce"), th = el.getAttribute("rusp-throttle");
    if (db === "blur") { el.ruspOnBlur = fire; return; }
    if (th != null) {
      const now = Date.now(), last = el.ruspLast || 0;
      if (now - last >= +th) { el.ruspLast = now; fire(); }
      else { clearTimeout(timers.get(el)); timers.set(el, setTimeout(() => { el.ruspLast = Date.now(); fire(); }, +th - (now - last))); }
      return;
    }
    const delay = +(db || (textual ? 150 : 0));
    clearTimeout(timers.get(el));
    if (delay) timers.set(el, setTimeout(fire, delay)); else fire();
  }

  document.addEventListener("click", (e) => {
    const a = e.target.closest("a[rusp-patch],a[rusp-navigate]");
    if (a && !e.metaKey && !e.ctrlKey && !e.shiftKey && e.button === 0) {
      e.preventDefault();
      const patch = a.hasAttribute("rusp-patch");
      linkTo(a, a.href, patch ? "patch" : "navigate", (a.getAttribute(patch ? "rusp-patch" : "rusp-navigate") || "") === "replace");
      return;
    }
    const el = e.target.closest("[rusp-click]");
    if (el) { e.preventDefault(); pushFrom(el, el.getAttribute("rusp-click"), values(el), "click"); }
    document.querySelectorAll("[rusp-click-away]").forEach((n) => {
      if (!n.contains(e.target) && n.offsetParent !== null) pushFrom(n, n.getAttribute("rusp-click-away"), values(n), "click");
    });
  });
  document.addEventListener("submit", (e) => {
    const form = e.target.closest("form[rusp-submit]");
    if (form && e.defaultPrevented) return; // its onsubmit said no (a confirm)
    if (form) {
      e.preventDefault();
      form.querySelectorAll("[name]").forEach((i) => used(form, i.name));
      feedback(form);
      pushFrom(form, form.getAttribute("rusp-submit"), Object.assign(formValues(form), values(form)), "submit");
      return;
    }
    const remote = e.target.closest("form[data-rusp-stream]");
    if (remote && !window.Turbo) { e.preventDefault(); submitStream(remote); }
  });
  // which fields the user touched: rusp-feedback-for="name" hides an
  // element (errors) until its field was used
  function used(form, name) { (form.ruspUsed || (form.ruspUsed = new Set())).add(name); }
  function feedback(scope) {
    scope.querySelectorAll && scope.querySelectorAll("[rusp-feedback-for]").forEach((el) => {
      const name = el.getAttribute("rusp-feedback-for");
      const form = el.closest("form");
      const u = form && form.ruspUsed && (form.ruspUsed.has(name) || form.ruspUsed.has(name.replace(/\[\]$/, "")));
      el.classList.toggle("rusp-no-feedback", !u);
    });
  }
  document.addEventListener("input", (e) => {
    const t = e.target;
    const el = t.closest("[rusp-change]");
    if (!el) return;
    const form = t.form || t.closest("form");
    if (form && t.name) used(form, t.name);
    const fire = () => {
      const v = el.tagName === "FORM" ? formValues(el)
        : { [t.name || "value"]: t.type === "checkbox" ? (t.checked ? "1" : "0") : t.value };
      if (el.tagName === "FORM") v._target = t.name || "";
      pushFrom(el, el.getAttribute("rusp-change"), Object.assign(v, values(el)), "change");
    };
    const textual = t.tagName === "TEXTAREA" || (t.tagName === "INPUT" && !/^(checkbox|radio|range|color|file)$/.test(t.type));
    rate(t.hasAttribute("rusp-debounce") || t.hasAttribute("rusp-throttle") ? t : el, fire, textual);
  });
  document.addEventListener("focusout", (e) => {
    const t = e.target;
    if (t.ruspOnBlur) { const f = t.ruspOnBlur; t.ruspOnBlur = null; f(); }
    const form = t.form;
    if (form && t.name && form.hasAttribute("rusp-change")) { used(form, t.name); feedback(form); }
    const el = t.closest && t.closest("[rusp-blur]");
    if (el === t) pushFrom(el, el.getAttribute("rusp-blur"), Object.assign({ value: t.value || "" }, values(el)), "blur");
  });
  document.addEventListener("focusin", (e) => {
    const el = e.target.closest && e.target.closest("[rusp-focus]");
    if (el === e.target) pushFrom(el, el.getAttribute("rusp-focus"), Object.assign({ value: el.value || "" }, values(el)), "focus");
  });
  ["keydown", "keyup"].forEach((kind) => {
    document.addEventListener(kind, (e) => {
      const fire = (el) => {
        const want = el.getAttribute("rusp-key");
        if (want && want.toLowerCase() !== e.key.toLowerCase()) return;
        rate(el, () => pushFrom(el, el.getAttribute("rusp-" + kind) || el.getAttribute("rusp-window-" + kind),
          Object.assign({ key: e.key, value: e.target.value || "" }, values(el)), kind), false);
      };
      const el = e.target.closest && e.target.closest("[rusp-" + kind + "]");
      if (el) fire(el);
      document.querySelectorAll("[rusp-window-" + kind + "]").forEach(fire);
    });
  });
  // history entries name the view they belong to: going back to a patch of
  // the view on screen patches it, anything else mounts the URL's view
  function hstate(root, kind) { return { rusp: kind, lv: root ? root.getAttribute("rusp-live") : null }; }
  window.addEventListener("popstate", (e) => {
    const root = document.querySelector("[rusp-live][rusp-main]");
    if (!root || !e.state || !e.state.rusp) { if (e.state && e.state.rusp) location.reload(); return; }
    const v = live(root);
    if (e.state.rusp === "patch" && e.state.lv === root.getAttribute("rusp-live")) v.send({ action: "p", u: location.href });
    else navigate(v, location.href, "none");
  });

  // ---- Turbo Streams fallback (only when Turbo is not on the page) --------------
  function streamElements() {
    if (customElements.get("turbo-stream")) return;
    customElements.define("turbo-stream", class extends HTMLElement {
      connectedCallback() { try { this.perform(); } finally { this.remove(); } }
      perform() {
        const action = this.getAttribute("action"), tpl = this.querySelector("template");
        const content = () => (tpl ? tpl.content.cloneNode(true) : document.createDocumentFragment());
        const sel = this.getAttribute("targets");
        const targets = sel ? Array.from(document.querySelectorAll(sel)) : [document.getElementById(this.getAttribute("target"))].filter(Boolean);
        if (action === "refresh") { location.reload(); return; }
        targets.forEach((t) => {
          const c = content();
          if (action === "append" || action === "prepend") c.querySelectorAll("[id]").forEach((n) => { const old = document.getElementById(n.id); if (old && t.contains(old)) old.remove(); });
          switch (action) {
            case "append": t.append(c); break;
            case "prepend": t.prepend(c); break;
            case "replace": t.replaceWith(c); break;
            case "update": t.replaceChildren(c); break;
            case "remove": t.remove(); break;
            case "before": t.before(c); break;
            case "after": t.after(c); break;
          }
        });
      }
    });
    customElements.define("turbo-cable-stream-source", class extends HTMLElement {
      connectedCallback() {
        this.sub = subscribe({ channel: this.getAttribute("channel"), signed_stream_name: this.getAttribute("signed-stream-name") },
          (html) => document.body.insertAdjacentHTML("beforeend", html));
      }
      disconnectedCallback() { if (this.sub) unsubscribe(this.sub); }
    });
  }
  async function submitStream(form) {
    const token = document.querySelector('meta[name="csrf-token"]');
    const res = await fetch(form.action, {
      method: (form.getAttribute("method") || "post").toUpperCase(),
      body: new URLSearchParams(new FormData(form)),
      headers: { Accept: "text/vnd.turbo-stream.html, text/html", "X-CSRF-Token": token ? token.content : "" },
    });
    if ((res.headers.get("content-type") || "").includes("turbo-stream")) {
      document.body.insertAdjacentHTML("beforeend", await res.text());
      form.reset();
    } else if (res.redirected) location.href = res.url;
  }

  // After DOMContentLoaded, so a Turbo loaded on the page (deferred or module
  // scripts run before it) has defined its elements first.
  let started = false;
  function start() {
    if (started) return;
    started = true;
    Object.assign(hooks, window.RuspHooks || {});
    const css = document.createElement("style");
    css.textContent = ".rusp-no-feedback{display:none!important}";
    document.head.appendChild(css);
    streamElements(); scan();
    document.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "mounted"));
    feedback(document);
    const main = document.querySelector("[rusp-live][rusp-main]");
    // (a tool's page, Rusp::ToolLive: the first entry is a patch of the same view)
    if (main && !history.state) history.replaceState(hstate(main, main.hasAttribute("rusp-tool") ? "patch" : "nav"), "", location.href);
    new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true });
  }
  if (document.readyState === "complete") start();
  else { document.addEventListener("DOMContentLoaded", start); window.addEventListener("load", start); }
  window.Rusp = {
    subscribe, unsubscribe, perform, morph: morphChildren, hooks, merge, render, exec: runJS,
    enableLatencySim(ms) { latency = +ms; sessionStorage.setItem("rusp:latency", String(latency)); console.log("rusp: latency simulator on, " + ms + " ms each way"); },
    disableLatencySim() { latency = 0; sessionStorage.removeItem("rusp:latency"); },
  };
})();
