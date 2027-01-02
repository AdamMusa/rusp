/* rusp.js -- Rusp's browser client (part of Rusp, same license).
 * - Live views: [rusp-live] roots joined over the cable WebSocket; events from
 *   rusp-click / rusp-click-away / rusp-submit / rusp-change / rusp-blur / rusp-focus /
 *   rusp-window-focus / rusp-window-blur / rusp-keydown / rusp-keyup (and their
 *   rusp-window- forms; + rusp-key, rusp-value-*, rusp-debounce, rusp-throttle,
 *   rusp-target, rusp-page-loading), rusp-viewport-top / -bottom; the server's
 *   diffs merged into a copy of the template, the DOM morphed; loading classes;
 *   live patch and navigation links, streams, JS commands (patch-aware: what a
 *   command set stays across the server's patches), rusp-mounted / rusp-remove /
 *   rusp-connected / rusp-disconnected, hooks, form recovery, reconnects.
 * - Turbo Streams without Turbo: <turbo-stream> elements, <turbo-cable-stream-source>,
 *   and forms with data-rusp-stream submitted with fetch. (With Turbo loaded, Turbo does these.)
 * Speaks the actioncable-v1-json subprotocol on <meta name="action-cable-url"> or /cable. */
(() => {
  "use strict";
  const subs = new Map();
  let ws = null, open = false, queue = [], retry = 0, everOpen = false, stopped = false;
  let latency = +(sessionStorage.getItem("rusp:latency") || 0);
  let debug = sessionStorage.getItem("rusp:debug") === "1";
  function log(dir, data) { if (debug) console.debug("rusp " + dir, data); }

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
      // a live view's reply in the short form its join asked for: [n, data]
      const short = Array.isArray(m);
      if (!short && m.type) return; // ping, confirm_subscription, reject_subscription, disconnect
      const s = subs.get(short ? '{"channel":"Live","n":' + m[0] + "}" : m.identifier);
      if (!s) return;
      const data = short ? m[1] : m.message;
      if (latency) setTimeout(() => s.handler(data), latency); else s.handler(data);
    };
    ws.onclose = () => {
      if (open) for (const s of subs.values()) if (s.lost) s.lost();
      open = false;
      if (!stopped) setTimeout(connect, Math.min(5000, 200 * 2 ** retry++));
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
    log("out", data);
    const s = "[" + n + "," + JSON.stringify(data) + "]";
    if (open) rawSend(s); else queue.push(s);
  }

  // ---- morphing: patch the live DOM to match new server HTML ---------------
  let streamOps = [];
  const dom = {}; // Rusp.dom.onBeforeElUpdated(from, to): before each element's patch
  function same(a, b) {
    return a.nodeType === b.nodeType && a.nodeName === b.nodeName && (a.nodeType !== 1 || (a.id || "") === (b.id || ""));
  }
  function keyed(parent, n) {
    if (n.nodeType !== 1 || !n.id) return null;
    for (let c = parent.firstChild; c; c = c.nextSibling) if (c.nodeType === 1 && c.id === n.id && !c.ruspRemoving) return c;
    return null;
  }
  function skipGone(c) { while (c && c.ruspRemoving) c = c.nextSibling; return c; }
  function morphChildren(to, from) {
    let cur = skipGone(to.firstChild);
    for (const n of Array.from(from.childNodes)) {
      if (cur && same(cur, n)) { morphNode(cur, n); cur = skipGone(cur.nextSibling); continue; }
      const k = keyed(to, n); // an element with the same id further on: moved
      if (k && k !== cur) { to.insertBefore(k, cur); morphNode(k, n); continue; }
      to.insertBefore(n, cur); added(n);
    }
    while (cur) { const next = skipGone(cur.nextSibling); drop(cur); cur = next; }
  }
  // an element leaves the DOM: its rusp-remove commands run first, and it
  // stays (out of the patch) until their transitions end
  function drop(n) {
    if (n.ruspRemoving) return;
    removed(n);
    const cmd = n.nodeType === 1 && n.getAttribute("rusp-remove");
    if (!cmd) { n.remove(); return; }
    n.ruspRemoving = true;
    const wait = runJS(n, cmd, { kind: "remove" });
    setTimeout(() => n.remove(), wait);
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
    if (reset) Array.from(a.children).forEach(drop);
    dels.forEach((id) => { const el = document.getElementById(id); if (el && a.contains(el)) drop(el); });
    Array.from(b.children).forEach((c, i) => {
      const old = c.id ? keyed(a, c) : null;
      if (old) { morphNode(old, c); return; }
      const at = ats[i] == null ? dflt : ats[i];
      const kids = Array.from(a.children).filter((x) => !x.ruspRemoving);
      if (at === -1) a.appendChild(c); else a.insertBefore(c, kids[at] || null);
      added(c);
    });
    const live = () => Array.from(a.children).filter((x) => !x.ruspRemoving);
    if (limit > 0) { const l = live(); while (l.length > limit) drop(l.pop()); }
    if (limit < 0) { const l = live(); while (l.length > -limit) drop(l.shift()); }
  }
  function morphNode(a, b) {
    if (a.nodeType !== 1) { if (a.nodeValue !== b.nodeValue) a.nodeValue = b.nodeValue; return; }
    if (a.hasAttribute("rusp-ignore")) return;
    if (dom.onBeforeElUpdated) try { dom.onBeforeElUpdated(a, b); } catch (e) { console.error(e); }
    if (a.ruspHook && a.ruspHook.beforeUpdate) try { a.ruspHook.beforeUpdate(b); } catch (e) { console.error(e); }
    const up = a.getAttribute("rusp-update");
    if (up === "ignore") { dataAttrs(a, b); return; } // contents and attributes stay, data-* merge
    const changed = attrs(a, b);
    const tag = a.tagName, focused = a === document.activeElement && !a.hasAttribute("rusp-patch-focused");
    if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") {
      if (focused && tag !== "SELECT") { if (changed) updated(a); return; } // never fight the user's typing
      if (a.type === "checkbox" || a.type === "radio") a.checked = b.hasAttribute("checked");
      else if (tag === "INPUT") a.value = b.getAttribute("value") || "";
      else if (tag === "TEXTAREA") a.value = b.textContent;
      if (tag === "INPUT") { if (changed) updated(a); return; }
    }
    if (up === "stream" || up === "append" || up === "prepend") morphStream(a, b, up);
    else morphChildren(a, b);
    if (tag === "SELECT" && !focused) Array.from(a.options).forEach((o) => { o.selected = o.hasAttribute("selected"); });
    if (changed || a.hasAttribute("rusp-hook")) updated(a);
  }
  // What JS commands set on an element (n.ruspJs) outlives the server's
  // patches: classes added or removed, attributes set or removed, the
  // display of show/hide, classes of a running transition; and attributes
  // named by ignore_attributes are left as the client has them.
  function sticky(n) { return n.ruspJs || (n.ruspJs = { add: new Set(), remove: new Set(), attrs: new Map(), display: null, trans: new Set() }); }
  function ignored(n, name) {
    const ig = n.ruspIgnore;
    return !!ig && ig.some((p) => p === "*" || p === name || (p.endsWith("*") && name.startsWith(p.slice(0, -1))));
  }
  function attrs(a, b) {
    let changed = false;
    const st = a.ruspJs;
    for (const at of Array.from(a.attributes)) {
      const name = at.name;
      if (b.hasAttribute(name) || ignored(a, name) || (st && st.attrs.has(name))) continue;
      a.removeAttribute(name); changed = true;
    }
    for (const at of Array.from(b.attributes)) {
      if (ignored(a, at.name) || (st && st.attrs.has(at.name))) continue;
      if (a.getAttribute(at.name) === at.value) continue;
      a.setAttribute(at.name, at.value); changed = true;
    }
    if (st) reapply(a, st);
    return changed;
  }
  function reapply(a, st) {
    st.add.forEach((c) => a.classList.add(c));
    st.remove.forEach((c) => a.classList.remove(c));
    st.trans.forEach((c) => a.classList.add(c));
    if (st.display != null) a.style.display = st.display;
    st.attrs.forEach((v, k) => { if (v == null) a.removeAttribute(k); else if (a.getAttribute(k) !== v) a.setAttribute(k, v); });
    if (!a.getAttribute("class") && a.hasAttribute("class")) a.removeAttribute("class");
  }
  function dataAttrs(a, b) {
    for (const at of Array.from(b.attributes)) if (at.name.startsWith("data-") && a.getAttribute(at.name) !== at.value) a.setAttribute(at.name, at.value);
  }
  function fragment(html) { const t = document.createElement("template"); t.innerHTML = html; return t.content; }

  // ---- hooks: Rusp.hooks.Name = { mounted() {}, updated() {}, destroyed() {} } ---
  // (also beforeUpdate(toEl), disconnected(), reconnected())
  const hooks = {};
  function hookOf(el) {
    if (el.ruspHook) return el.ruspHook;
    const def = hooks[el.getAttribute("rusp-hook")];
    if (!def) return null;
    const root = el.closest("[rusp-live]");
    const h = Object.create(def);
    const refs = new Map();
    let nref = 0;
    h.el = el;
    h.liveSocket = window.Rusp;
    // the reply's payload (the server's `reply(...)`) to cb, or a promise of it
    h.pushEvent = (event, value = {}, cb) => {
      const p = new Promise((res) => { if (root) live(root).push(event, value, null, (m) => res(m.r || {})); else res({}); });
      if (cb) p.then((r) => cb(r, nref)); else return p;
    };
    h.pushEventTo = (target, event, value = {}, cb) => {
      const els = typeof target === "string" ? Array.from(document.querySelectorAll(target)) : [target];
      const p = Promise.allSettled(els.filter(Boolean).map((t) => new Promise((res) => pushFrom(t, event, value, "click", { cb: (m) => res(m.r || {}) }))));
      if (cb) p.then((r) => cb(r)); else return p;
    };
    h.handleEvent = (name, cb) => {
      const fn = (e) => cb(e.detail);
      const ref = ++nref;
      refs.set(ref, ["rusp:" + name, fn]);
      (root || window).addEventListener("rusp:" + name, fn);
      return ref;
    };
    h.removeHandleEvent = (ref) => { const r = refs.get(ref); if (r) { (root || window).removeEventListener(r[0], r[1]); refs.delete(ref); } };
    h.upload = (name, files) => uploadFiles(el, name, files);
    h.uploadTo = (target, name, files) => { const t = typeof target === "string" ? document.querySelector(target) : target; if (t) uploadFiles(t, name, files); };
    h.js = () => jsApi(el);
    el.ruspHook = h;
    return h;
  }
  function call(el, name) { const h = hookOf(el); if (h && h[name]) try { h[name](); } catch (e) { console.error(e); } }
  // rusp-mounted runs its commands once the element is in a joined view
  // (or, outside live views, once the page has loaded)
  function mountedCmd(el) {
    if (el.ruspMountedRan) return;
    const root = el.closest("[rusp-live]");
    if (root && !(root.ruspView && root.ruspView.joinedOnce)) return; // (the join runs it)
    el.ruspMountedRan = true;
    runJS(el, el.getAttribute("rusp-mounted"), { kind: "mounted" });
  }
  function added(n) {
    if (n.nodeType !== 1) return;
    if (n.hasAttribute("rusp-hook")) call(n, "mounted");
    n.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "mounted"));
    if (n.hasAttribute("rusp-mounted")) mountedCmd(n);
    n.querySelectorAll("[rusp-mounted]").forEach(mountedCmd);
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
  // blocking transitions and dispatches hold every view's patches until
  // they end (the replies wait, in order)
  let holds = 0;
  const held = [];
  function hold() { holds++; let done = false; return () => { if (done) return; done = true; if (--holds === 0) while (held.length && holds === 0) { const [v, m] = held.shift(); v.reply(m); } }; }
  function pageLoading(on, kind, el) {
    window.dispatchEvent(new CustomEvent("rusp:page-loading-" + (on ? "start" : "stop"), { detail: { kind, to: el || null } }));
  }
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
      // (events queued before the socket opened go after the join: their
      // replies come after its own)
      this.pending.unshift({ join: true, page: this.joinedOnce ? null : "initial" });
      // (a reconnect keeps the statics: the server reuses them when they are
      // of its build, h below)
      const held = this.joinedOnce ? Object.keys(this.statics).join(",") : "";
      if (!held) this.statics = {};
      this.tree = null; this.comps = {};
      // (s: replies in the short form, [n, data])
      const msg = { action: "j", t: this.root.getAttribute("rusp-token"), u: location.href, s: 1 };
      // (the page's flash, for the first join only: rusp-flash)
      const fl = this.root.getAttribute("rusp-flash");
      if (fl && !this.joinedOnce) msg.f = fl;
      if (held) msg.h = held;
      const cp = typeof connectParams === "function" ? connectParams(this.root) : connectParams;
      if (cp && Object.keys(cp).length) msg.cp = cp;
      if (!this.joinedOnce) pageLoading(true, "initial", this.root);
      performLive(this.n, msg);
      if (again) this.root.classList.remove("rusp-disconnected");
      this.recover = again;
    }
    lost() {
      this.root.classList.add("rusp-disconnected");
      this.root.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "disconnected"));
      lifecycle(this.root, "rusp-disconnected");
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
    // opts: loading (more elements with the loading class), page (page
    // loading events of this kind), form (the submitting form)
    send(msg, el, cb, kind, opts) {
      kind = kind || "click";
      const o = opts || {};
      const els = [];
      if (el) els.push(el);
      if (o.loading) document.querySelectorAll(o.loading).forEach((x) => els.push(x));
      if (o.also) els.push(o.also);
      els.forEach((x) => loading(x, kind, true));
      if (o.page) pageLoading(true, o.page, el);
      this.pending.push({ els, cb, kind, page: o.page, el });
      performLive(this.n, msg);
    }
    reply(m) {
      if (holds > 0) { held.push([this, m]); return; }
      log("in", m);
      // [diff]: pushed (handle_info on the server), the answer to no message
      const pushed = Array.isArray(m);
      if (pushed) m = m[0] || {};
      if (m.type) return;
      const p = pushed ? null : this.pending.shift();
      if (m.err) overlay(m.err); else if (window.__ruspErr) overlay(null);
      if (m.redirect) {
        // (the view's flash: the next page's, through a short-lived cookie)
        if (m.rf) document.cookie = "_rusp_flash=" + m.rf + "; path=/; max-age=60; SameSite=Lax";
        location.href = m.redirect; return;
      }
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
      const first = p && p.join && !this.joinedOnce;
      if (p && p.join) { this.joinedOnce = true; this.root.removeAttribute("rusp-flash"); }
      if (html != null) {
        morphChildren(this.root, fragment(html));
        this.tree = dropStreams(this.tree);
        for (const id in this.comps) this.comps[id] = dropStreams(this.comps[id]);
        feedback(this.root);
        scan();
      }
      if (first) this.root.querySelectorAll("[rusp-mounted]").forEach(mountedCmd);
      if (p && p.join) lifecycle(this.root, "rusp-connected");
      if (m.p) history.pushState(hstate(this.root, "patch"), "", m.p);
      if (m.pr) history.replaceState(hstate(this.root, "patch"), "", m.pr);
      if (m.title != null) document.title = m.title;
      if (m.nav && !m.tok) navigate(this, m.nav, "push");
      if (m.navr) navigate(this, m.navr, "replace");
      (m.e || []).forEach(([name, detail]) => {
        if (name.charCodeAt(0) === 1) { // exec_js: commands for the elements a selector names (none: the root)
          const to = name.slice(1);
          (to ? Array.from(document.querySelectorAll(to)) : [this.root]).forEach((el) => runJS(el, detail, { kind: "server" }));
        } else this.root.dispatchEvent(new CustomEvent("rusp:" + name, { bubbles: true, detail }));
      });
      if (typeof m.r === "string") try { m.r = JSON.parse(m.r); } catch (e) { m.r = {}; }
      if (p) done(p, m);
      if (p && p.join && this.recover) { this.recover = false; recoverForms(this); }
      if (p && p.join && !first) this.root.querySelectorAll("[rusp-hook]").forEach((el) => call(el, "reconnected"));
      if (html != null) triggerAction(this.root);
    }
    destroy() {
      (this.ticks || []).forEach(clearInterval);
      lives.delete(this.id); unsubscribe(this.id);
    }
  }
  function live(root) { return root.ruspView || new LiveView(root); }
  function done(p, m) {
    (p.els || []).forEach((x) => loading(x, p.kind, false));
    if (p.page) pageLoading(false, p.page, p.el);
    if (p.cb) try { p.cb(m || {}); } catch (e) { console.error(e); }
  }
  // rusp-connected / rusp-disconnected: commands run on the view's elements
  // (the root included) when its socket joins or drops
  function lifecycle(root, attr) {
    const els = Array.from(root.querySelectorAll("[" + attr + "]"));
    if (root.hasAttribute(attr)) els.unshift(root);
    els.forEach((el) => runJS(el, el.getAttribute(attr), { kind: attr }));
  }
  // rusp-trigger-action on a form (rendered once the server wants it): the
  // form is submitted to its action over HTTP, as a plain form
  function triggerAction(root) {
    root.querySelectorAll("form[rusp-trigger-action]").forEach((f) => {
      const v = f.getAttribute("rusp-trigger-action");
      if (v === "false" || f.ruspTriggered) return;
      f.ruspTriggered = true;
      f.submit();
    });
  }
  // the loading classes (rusp-click-loading, rusp-submit-loading,
  // rusp-change-loading, ...) while the event's reply is pending; a
  // submitting form's inputs are read-only and its buttons disabled
  function loading(el, kind, on) {
    if (!el || !el.classList) return;
    el.classList.toggle("rusp-" + kind + "-loading", on);
    const disable = (b) => {
      const dw = b.getAttribute("rusp-disable-with");
      if (on) {
        if (b.ruspText == null && dw) { b.ruspText = b.innerText; b.innerText = dw; }
        if (b.ruspWas == null && (dw != null || kind === "submit") && "disabled" in b) { b.ruspWas = b.disabled; b.disabled = true; }
      } else {
        if (b.ruspText != null) { b.innerText = b.ruspText; b.ruspText = null; }
        if (b.ruspWas != null) { b.disabled = b.ruspWas; b.ruspWas = null; }
      }
    };
    if (kind === "submit" && el.tagName === "FORM") {
      el.querySelectorAll("[type=submit],button:not([type])").forEach(disable);
      el.querySelectorAll("input,textarea").forEach((i) => {
        if (/^(submit|button|hidden|checkbox|radio|file)$/.test(i.type)) return;
        if (on) { if (i.ruspRo == null) { i.ruspRo = i.readOnly; i.readOnly = true; } } else if (i.ruspRo != null) { i.readOnly = i.ruspRo; i.ruspRo = null; }
      });
    } else if (el.hasAttribute("rusp-disable-with")) disable(el);
  }
  function navigate(view, url, mode) {
    view.navMode = mode;
    view.send({ action: "nav", u: new URL(url, location.href).href }, null, null, "click", { page: "redirect" });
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
    viewports();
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
  // Rusp.metadata = { click: (e, el) => ({...}), keydown: (e, el) => ({...}) }: more
  // values for each such event
  const metadata = {};
  let connectParams = window.RuspConnectParams || null; // Rusp.connectParams: sent with each join
  function meta(kind, e, el) { const f = metadata[kind]; return f && e ? f(e, el) || {} : {}; }
  // a clicked element's value attribute is a value too (rusp-value-value wins)
  function clickValues(el) {
    const v = {};
    if (el.hasAttribute("value")) v.value = el.value != null ? String(el.value) : el.getAttribute("value");
    return Object.assign(v, values(el));
  }
  function values(el) {
    const v = {};
    for (const at of el.attributes) if (at.name.startsWith("rusp-value-")) v[at.name.slice(11)] = at.value;
    return v;
  }
  // a form's fields; fields the user has not touched also send
  // _unused_<name> (unless rusp-no-unused-field), for used_input?
  function formValues(form, submitter) {
    const v = {};
    new FormData(form).forEach((val, k) => { if (typeof val === "string") v[k] = k in v ? v[k] + "," + val : val; });
    if (submitter && submitter.name) v[submitter.name] = submitter.value || "";
    if (!form.hasAttribute("rusp-no-unused-field")) {
      const u = form.ruspUsed;
      Array.from(form.elements).forEach((i) => {
        if (!i.name || i.type === "submit" || i.type === "hidden" || i.hasAttribute("rusp-no-unused-field")) return;
        const base = i.name.replace(/\[\]$/, "");
        if (u && (u.has(i.name) || u.has(base))) return;
        v[/\[[^[\]]*\]$/.test(base) ? base.replace(/\[([^[\]]*)\]$/, "[_unused_$1]") : "_unused_" + base] = "";
      });
    }
    return v;
  }
  // rusp-target (or a push's target:): a component's id (myself), or a
  // selector -- inside a component, or naming another live view
  function targetOf(el, t) {
    if (t == null) t = el.getAttribute("rusp-target");
    if (t == null) return null;
    if (/^\d+$/.test(String(t))) return { cid: +t };
    const n = document.querySelector(t);
    if (!n) return null;
    const c = n.closest("[rusp-component]");
    return { cid: c ? +c.getAttribute("rusp-component") : null, root: n.closest("[rusp-live]") };
  }
  // value: the event's values; o: { cb, loading, page, target, also, js }
  function pushFrom(el, event, value, kind, o) {
    o = o || {};
    if (event && event.charAt(0) === "[") { runJS(el, event, { kind, value }); return; }
    const t = targetOf(el, o.target);
    const root = (t && t.root) || el.closest("[rusp-live]");
    if (!root) return;
    const v = live(root);
    const msg = { action: "e", e: event };
    if (value && Object.keys(value).length) msg.v = value;
    if (t && t.cid != null) msg.c = t.cid;
    const page = o.page || (el.hasAttribute && el.hasAttribute("rusp-page-loading") ? "element" : null);
    v.send(msg, el, o.cb, kind, { loading: o.loading, page, also: o.also });
  }

  // ---- JS commands ----------------------------------------------------------------
  // rusp-click='[["toggle",{"to":"#menu"}],["push",{"event":"opened"}]]' (Rusp::JS in
  // Ruby writes them), run in the browser without a round trip. Answers how
  // long its transitions run (ms). ctx: { kind, value } of the event.
  const focusStack = [];
  const FOCUSABLE = "a[href],area[href],input:not([disabled]):not([type=hidden]),select:not([disabled]),textarea:not([disabled])," +
    "button:not([disabled]),iframe,[tabindex]:not([tabindex='-1']),[contenteditable=''],[contenteditable=true]";
  function visible(n) { return !!(n.offsetWidth || n.offsetHeight || n.getClientRects().length); }
  function targets(el, to) {
    if (to == null) return [el];
    if (typeof to === "string") return Array.from(document.querySelectorAll(to));
    if (to.inner != null) return Array.from(el.querySelectorAll(to.inner));
    if (to.closest != null) { const c = el.closest(to.closest); return c ? [c] : []; }
    return [el];
  }
  function words(s) { return (s || "").split(/\s+/).filter(Boolean); }
  // [running, start, end]: running and start, then (next frame) end instead
  // of start, then none after `time`; `after` runs at the end
  function transition(n, list, time, blocking, after) {
    if (!list || !list.some((x) => x)) { if (after) after(); return 0; }
    const [run, start, end] = list.map(words);
    const st = sticky(n);
    const release = blocking === false ? null : hold();
    [...run, ...start].forEach((c) => { n.classList.add(c); st.trans.add(c); });
    requestAnimationFrame(() => requestAnimationFrame(() => {
      start.forEach((c) => { n.classList.remove(c); st.trans.delete(c); });
      end.forEach((c) => { n.classList.add(c); st.trans.add(c); });
    }));
    setTimeout(() => {
      [...run, ...end].forEach((c) => { st.trans.delete(c); n.classList.remove(c); });
      st.add.forEach((c) => n.classList.add(c));
      if (after) after();
      if (release) release();
    }, time);
    return time;
  }
  function show(n, a, list) {
    if (visible(n)) return 0;
    const disp = a.display || (n.tagName === "TR" ? "table-row" : n.tagName === "TD" || n.tagName === "TH" ? "table-cell" : "block");
    n.dispatchEvent(new CustomEvent("rusp:show-start", { bubbles: true }));
    sticky(n).display = disp;
    n.style.display = disp;
    return transition(n, list, a.time == null ? 200 : a.time, a.blocking, () => n.dispatchEvent(new CustomEvent("rusp:show-end", { bubbles: true })));
  }
  function hide(n, a, list) {
    if (!visible(n)) return 0;
    n.dispatchEvent(new CustomEvent("rusp:hide-start", { bubbles: true }));
    sticky(n).display = "none";
    return transition(n, list, a.time == null ? 200 : a.time, a.blocking, () => {
      if (sticky(n).display === "none") n.style.display = "none";
      n.dispatchEvent(new CustomEvent("rusp:hide-end", { bubbles: true }));
    });
  }
  function classes(n, add, rm) {
    const st = sticky(n);
    add.forEach((c) => { st.add.add(c); st.remove.delete(c); n.classList.add(c); });
    rm.forEach((c) => { st.remove.add(c); st.add.delete(c); n.classList.remove(c); });
  }
  function setAttr(n, k, v) {
    sticky(n).attrs.set(k, v);
    if (v == null) n.removeAttribute(k); else n.setAttribute(k, v);
  }
  function runJS(el, cmd, ctx) {
    if (!cmd) return 0;
    ctx = ctx || {};
    let ops;
    try { ops = typeof cmd === "string" ? JSON.parse(cmd) : cmd; } catch (e) { console.error("rusp: bad JS command", cmd); return 0; }
    let wait = 0;
    for (const [op, a = {}] of ops) {
      const time = a.time == null ? 200 : a.time;
      const els = op === "push" || op === "navigate" || op === "patch" || op === "pop_focus" ? [] : targets(el, a.to);
      els.forEach((n) => {
        let w = 0;
        switch (op) {
          case "show": w = show(n, a, a.transition); break;
          case "hide": w = hide(n, a, a.transition); break;
          case "toggle": w = visible(n) ? hide(n, a, a.out || a.transition) : show(n, a, a.in || a.transition); break;
          case "add_class": classes(n, words(a.names), []); w = transition(n, a.transition, time, a.blocking); break;
          case "remove_class": classes(n, [], words(a.names)); w = transition(n, a.transition, time, a.blocking); break;
          case "toggle_class": words(a.names).forEach((c) => (n.classList.contains(c) ? classes(n, [], [c]) : classes(n, [c], []))); w = transition(n, a.transition, time, a.blocking); break;
          case "transition": w = transition(n, a.transition, time, a.blocking); break;
          case "set_attr": setAttr(n, a.attr[0], a.attr[1]); break;
          case "remove_attr": setAttr(n, a.attr, null); break;
          case "toggle_attr": {
            const [k, v1, v2] = a.attr, cur = n.getAttribute(k);
            if (v2 === undefined) setAttr(n, k, cur === null ? v1 : null);
            else setAttr(n, k, cur === v1 ? v2 : v1);
            break;
          }
          case "ignore_attrs": n.ruspIgnore = (n.ruspIgnore || []).concat(a.attrs || []); break;
          case "focus": n.focus(); break;
          case "focus_first": {
            const f = Array.from(n.querySelectorAll(FOCUSABLE)).find((x) => visible(x) && (x.focus(), document.activeElement === x));
            if (!f && n.matches(FOCUSABLE)) n.focus();
            break;
          }
          case "push_focus": focusStack.push(n); break;
          case "dispatch": {
            const detail = Object.assign({}, a.detail || {});
            if (a.blocking) { const release = hold(); detail.done = release; }
            const bubbles = a.bubbles !== false;
            n.dispatchEvent(a.event === "click" ? new MouseEvent("click", { bubbles, cancelable: true }) : new CustomEvent(a.event, { bubbles, detail }));
            break;
          }
          case "exec": runJS(n, n.getAttribute(a.attr), ctx); break;
        }
        if (w > wait) wait = w;
      });
      if (op === "pop_focus") { const f = focusStack.pop(); if (f && f.isConnected) f.focus(); }
      if (op === "push") {
        const v = Object.assign({}, ctx.value || {}, values(el), a.value || {});
        pushFrom(el, a.event, v, ctx.kind && /^(click|submit|change|blur|focus|keydown|keyup)$/.test(ctx.kind) ? ctx.kind : "click",
          { target: a.target, loading: a.loading, page: a.page_loading ? "element" : null, cb: ctx.cb });
      }
      if (op === "navigate" || op === "patch") linkTo(el, a.href, op, a.replace);
    }
    return wait;
  }
  // this.js() of a hook and Rusp.js(): the commands as functions on elements
  function jsApi(hookEl) {
    const one = (el, op, a) => runJS(el, [[op, a || {}]]);
    return {
      exec: (a, b) => (b === undefined ? runJS(hookEl, a) : runJS(a, b)),
      show: (el, o) => one(el, "show", o), hide: (el, o) => one(el, "hide", o), toggle: (el, o) => one(el, "toggle", o),
      addClass: (el, names, o) => one(el, "add_class", Object.assign({ names: [].concat(names).join(" ") }, o)),
      removeClass: (el, names, o) => one(el, "remove_class", Object.assign({ names: [].concat(names).join(" ") }, o)),
      toggleClass: (el, names, o) => one(el, "toggle_class", Object.assign({ names: [].concat(names).join(" ") }, o)),
      transition: (el, t, o) => one(el, "transition", Object.assign({ transition: typeof t === "string" ? [t, "", ""] : t }, o)),
      setAttribute: (el, k, v) => one(el, "set_attr", { attr: [k, v] }),
      removeAttribute: (el, k) => one(el, "remove_attr", { attr: k }),
      toggleAttribute: (el, k, v1, v2) => one(el, "toggle_attr", { attr: v2 === undefined ? [k, v1] : [k, v1, v2] }),
      ignoreAttributes: (el, attrs) => one(el, "ignore_attrs", { attrs: [].concat(attrs) }),
      push: (el, event, o) => one(el, "push", Object.assign({ event }, o)),
      navigate: (href, o) => linkTo(hookEl || document.body, href, "navigate", o && o.replace),
      patch: (href, o) => linkTo(hookEl || document.body, href, "patch", o && o.replace),
    };
  }
  function linkTo(el, href, kind, replace) {
    const root = document.querySelector("[rusp-live][rusp-main]") || (el.closest && el.closest("[rusp-live]")) || document.querySelector("[rusp-live]");
    if (!root) { location.href = href; return; }
    const v = live(root), url = new URL(href, location.href).href;
    if (kind === "patch") { history[replace ? "replaceState" : "pushState"](hstate(root, "patch"), "", url); v.send({ action: "p", u: url }, null, null, "click", { page: "patch" }); }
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
  async function upload(input, list) {
    const root = input.closest("[rusp-live]");
    if (!root) return;
    const v = live(root), name = input.getAttribute("rusp-upload");
    const ask = (msg) => new Promise((res) => v.send(msg, null, res));
    for (const file of Array.from(list || input.files)) {
      const m = await ask({ action: "u", n: name, f: file.name, s: file.size, t: file.type || "" });
      if (!m.u) { input.dispatchEvent(new CustomEvent("rusp:upload-error", { bubbles: true, detail: { file: file.name, error: m.uerr } })); continue; }
      for (let off = 0; off < file.size; off += CHUNK) {
        const r = await ask({ action: "uc", r: m.u, d: b64(await file.slice(off, off + CHUNK).arrayBuffer()) });
        if (r.uerr) break;
      }
    }
    input.value = "";
  }
  // files handed over by a hook (upload/uploadTo) or dropped on
  // rusp-drop-target="name": the view's input for upload `name` sends them
  function uploadFiles(el, name, files) {
    const root = el.closest("[rusp-live]");
    const input = root && root.querySelector('input[type=file][rusp-upload="' + name + '"]');
    if (input) upload(input, files);
  }
  document.addEventListener("change", (e) => {
    const input = e.target.closest && e.target.closest("input[type=file][rusp-upload]");
    if (input) upload(input);
  });
  document.addEventListener("dragover", (e) => { if (e.target.closest && e.target.closest("[rusp-drop-target]")) e.preventDefault(); });
  document.addEventListener("drop", (e) => {
    const t = e.target.closest && e.target.closest("[rusp-drop-target]");
    if (!t || !e.dataTransfer || !e.dataTransfer.files.length) return;
    e.preventDefault();
    uploadFiles(t, t.getAttribute("rusp-drop-target"), e.dataTransfer.files);
  });

  // rusp-debounce="300" (or "blur"; empty: 300) and rusp-throttle="300" (empty:
  // 300) on any event element; text inputs wait 150 ms without either
  const timers = new WeakMap();
  const pendingRate = new Set();
  function rate(el, fire, textual, repeat) {
    const db = el.getAttribute("rusp-debounce"), th = el.getAttribute("rusp-throttle");
    if (db === "blur") { el.ruspOnBlur = fire; return; }
    if (th != null) {
      const ms = +th || 300, now = Date.now(), last = el.ruspLast || 0;
      if (repeat === false || now - last >= ms) { el.ruspLast = now; fire(); } // (a key held down repeats; a new key goes at once)
      else { clearTimeout(timers.get(el)); timers.set(el, setTimeout(() => { el.ruspLast = Date.now(); pendingRate.delete(el); fire(); }, ms - (now - last))); pendingRate.add(el); }
      return;
    }
    const delay = db != null ? (+db || 300) : (textual ? 150 : 0);
    clearTimeout(timers.get(el));
    if (delay) { timers.set(el, setTimeout(() => { pendingRate.delete(el); fire(); }, delay)); pendingRate.add(el); } else fire();
  }
  // a submit, or a change of another field, ends the waits of a form's fields
  function resetRates(form, except) {
    for (const el of Array.from(pendingRate)) {
      if (el === except || !form || !form.contains(el)) continue;
      clearTimeout(timers.get(el)); pendingRate.delete(el);
    }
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
    if (el) {
      e.preventDefault();
      const fire = () => pushFrom(el, el.getAttribute("rusp-click"), Object.assign(meta("click", e, el), clickValues(el)), "click");
      if (el.hasAttribute("rusp-throttle") || el.hasAttribute("rusp-debounce")) rate(el, fire, false); else fire();
    }
    document.querySelectorAll("[rusp-click-away]").forEach((n) => {
      if (!n.contains(e.target) && visible(n)) pushFrom(n, n.getAttribute("rusp-click-away"), values(n), "click");
    });
  });
  document.addEventListener("submit", (e) => {
    const form = e.target.closest("form[rusp-submit]");
    if (form && e.defaultPrevented) return; // its onsubmit said no (a confirm)
    if (form) {
      e.preventDefault();
      form.querySelectorAll("[name]").forEach((i) => used(form, i.name));
      feedback(form);
      resetRates(form, null);
      pushFrom(form, form.getAttribute("rusp-submit"), Object.assign(formValues(form, e.submitter), values(form)), "submit");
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
  function change(t, el, target) {
    const form = t.form || t.closest("form");
    if (form && t.name) used(form, t.name);
    if (t.validity && t.validity.badInput) return; // (a number field holding no number yet)
    const fire = () => {
      const v = el.tagName === "FORM" ? formValues(el)
        : { [t.name || "value"]: t.type === "checkbox" ? (t.checked ? "1" : "0") : t.value };
      if (el.tagName === "FORM") v._target = target != null ? target : t.name || "";
      pushFrom(el, el.getAttribute("rusp-change"), Object.assign(v, values(el)), "change", { also: el === t ? null : t });
    };
    const textual = t.tagName === "TEXTAREA" || (t.tagName === "INPUT" && !/^(checkbox|radio|range|color|file)$/.test(t.type));
    const rater = t.hasAttribute("rusp-debounce") || t.hasAttribute("rusp-throttle") ? t : el;
    resetRates(form, rater);
    rate(rater, fire, textual);
  }
  document.addEventListener("input", (e) => {
    const t = e.target;
    const el = t.closest && t.closest("[rusp-change]");
    if (el && t.type !== "file") change(t, el);
  });
  // a reset button: the fields go back, then a change with _target its name
  document.addEventListener("reset", (e) => {
    const form = e.target;
    if (!form.hasAttribute || !form.hasAttribute("rusp-change")) return;
    const btn = document.activeElement && document.activeElement.form === form && document.activeElement.type === "reset" ? document.activeElement : null;
    setTimeout(() => change(form, form, btn && btn.name ? btn.name : "reset"), 0);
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
  // rusp-window-focus / rusp-window-blur: the page gains or loses focus
  ["focus", "blur"].forEach((kind) => window.addEventListener(kind, (e) => {
    if (e.target !== window) return;
    document.querySelectorAll("[rusp-window-" + kind + "]").forEach((el) => pushFrom(el, el.getAttribute("rusp-window-" + kind), values(el), kind));
  }));
  ["keydown", "keyup"].forEach((kind) => {
    document.addEventListener(kind, (e) => {
      const fire = (el, attr) => {
        const want = el.getAttribute("rusp-key");
        if (want && e.key && want.toLowerCase() !== e.key.toLowerCase()) return;
        rate(el, () => pushFrom(el, el.getAttribute(attr),
          Object.assign({ key: e.key, value: e.target.value || "" }, meta(kind, e, el), values(el)), kind), false, kind === "keydown" ? e.repeat : undefined);
      };
      const el = e.target.closest && e.target.closest("[rusp-" + kind + "]");
      if (el) fire(el, "rusp-" + kind);
      document.querySelectorAll("[rusp-window-" + kind + "]").forEach((w) => fire(w, "rusp-window-" + kind));
    });
  });
  // rusp-viewport-top / rusp-viewport-bottom on a container (a stream's,
  // for infinite scroll): the event when its first child comes in at the
  // top of the viewport, or its last child at the bottom
  const vpObs = typeof IntersectionObserver === "function" ? new IntersectionObserver((entries) => {
    entries.forEach((en) => {
      if (!en.isIntersecting) return;
      const c = en.target, box = c.parentElement;
      if (!box) return;
      if (box.ruspVpTop === c && c.ruspVpFired !== "top" && box.hasAttribute("rusp-viewport-top") && en.boundingClientRect.top >= 0) {
        c.ruspVpFired = "top";
        pushFrom(box, box.getAttribute("rusp-viewport-top"), values(box), "viewport");
      }
      if (box.ruspVpBottom === c && c.ruspVpFired !== "bottom" && box.hasAttribute("rusp-viewport-bottom")) {
        c.ruspVpFired = "bottom";
        pushFrom(box, box.getAttribute("rusp-viewport-bottom"), values(box), "viewport");
      }
    });
  }) : null;
  function viewports() {
    if (!vpObs) return;
    document.querySelectorAll("[rusp-viewport-top],[rusp-viewport-bottom]").forEach((box) => {
      const kids = Array.from(box.children).filter((x) => !x.ruspRemoving);
      const first = kids[0], last = kids[kids.length - 1];
      if (box.hasAttribute("rusp-viewport-top") && first && box.ruspVpTop !== first) {
        if (box.ruspVpTop) vpObs.unobserve(box.ruspVpTop);
        box.ruspVpTop = first; vpObs.observe(first);
      }
      if (box.hasAttribute("rusp-viewport-bottom") && last && box.ruspVpBottom !== last) {
        if (box.ruspVpBottom && box.ruspVpBottom !== box.ruspVpTop) vpObs.unobserve(box.ruspVpBottom);
        box.ruspVpBottom = last; vpObs.observe(last);
      }
    });
  }
  // history entries name the view they belong to: going back to a patch of
  // the view on screen patches it, anything else mounts the URL's view
  function hstate(root, kind) { return { rusp: kind, lv: root ? root.getAttribute("rusp-live") : null }; }
  window.addEventListener("popstate", (e) => {
    const root = document.querySelector("[rusp-live][rusp-main]");
    if (!root || !e.state || !e.state.rusp) { if (e.state && e.state.rusp) location.reload(); return; }
    const v = live(root);
    if (e.state.rusp === "patch" && e.state.lv === root.getAttribute("rusp-live")) v.send({ action: "p", u: location.href }, null, null, "click", { page: "patch" });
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
    document.querySelectorAll("[rusp-mounted]").forEach(mountedCmd);
    feedback(document);
    const main = document.querySelector("[rusp-live][rusp-main]");
    // (a tool's page, Rusp::ToolLive: the first entry is a patch of the same view)
    if (main && !history.state) history.replaceState(hstate(main, main.hasAttribute("rusp-tool") ? "patch" : "nav"), "", location.href);
    new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true });
  }
  if (document.readyState === "complete") start();
  else { document.addEventListener("DOMContentLoaded", start); window.addEventListener("load", start); }
  window.Rusp = {
    subscribe, unsubscribe, perform, morph: morphChildren, hooks, merge, render, dom, metadata,
    exec: (el, cmd) => runJS(el, cmd), execJS: (el, cmd) => runJS(el, cmd), js: () => jsApi(null),
    get connectParams() { return connectParams; }, set connectParams(v) { connectParams = v; },
    isConnected: () => open,
    connect() { stopped = false; if (!ws || ws.readyState > 1) connect(); },
    disconnect() { stopped = true; if (ws) ws.close(); },
    enableDebug() { debug = true; sessionStorage.setItem("rusp:debug", "1"); },
    disableDebug() { debug = false; sessionStorage.removeItem("rusp:debug"); },
    enableLatencySim(ms) { latency = +ms; sessionStorage.setItem("rusp:latency", String(latency)); console.log("rusp: latency simulator on, " + ms + " ms each way"); },
    disableLatencySim() { latency = 0; sessionStorage.removeItem("rusp:latency"); },
  };
})();
