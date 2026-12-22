/* facet.js -- Facet's browser client (part of Facet, same license).
 * - Live components: [facet-live] roots, events from facet-click / facet-submit /
 *   facet-change (+ facet-value-*, facet-debounce), server HTML morphed in place.
 * - Turbo Streams without Turbo: <turbo-stream> elements, <turbo-cable-stream-source>,
 *   and forms with data-facet-stream submitted with fetch. (With Turbo loaded, Turbo does these.)
 * Speaks the Action Cable protocol on <meta name="action-cable-url"> or /cable. */
(() => {
  "use strict";
  const subs = new Map();
  let ws = null, open = false, queue = [], retry = 0;

  function cableURL() {
    const m = document.querySelector('meta[name="action-cable-url"]');
    const u = m ? m.content : "/cable";
    if (/^wss?:/.test(u)) return u;
    return (location.protocol === "https:" ? "wss://" : "ws://") + location.host + u;
  }
  function send(obj) {
    const s = JSON.stringify(obj);
    if (open) ws.send(s); else queue.push(s);
  }
  function connect() {
    ws = new WebSocket(cableURL(), ["actioncable-v1-json", "actioncable-unsupported"]);
    ws.onmessage = (e) => {
      const m = JSON.parse(e.data);
      if (m.type === "welcome") {
        open = true; retry = 0;
        for (const id of subs.keys()) ws.send(JSON.stringify({ command: "subscribe", identifier: id }));
        queue.forEach((s) => ws.send(s)); queue = [];
        return;
      }
      if (m.type) return; // ping, confirm_subscription, reject_subscription, disconnect
      const handler = subs.get(m.identifier);
      if (handler) handler(m.message);
    };
    ws.onclose = () => { open = false; setTimeout(connect, Math.min(5000, 200 * 2 ** retry++)); };
  }
  function subscribe(identifier, handler) {
    const id = JSON.stringify(identifier);
    subs.set(id, handler);
    if (!ws) connect(); else if (open) ws.send(JSON.stringify({ command: "subscribe", identifier: id }));
    return id;
  }
  function unsubscribe(id) {
    if (subs.delete(id) && open) ws.send(JSON.stringify({ command: "unsubscribe", identifier: id }));
  }
  function perform(id, data) { send({ command: "message", identifier: id, data: JSON.stringify(data) }); }

  // ---- morphing: patch the live DOM to match new server HTML ---------------
  function same(a, b) {
    return a.nodeType === b.nodeType && a.nodeName === b.nodeName && (a.nodeType !== 1 || (a.id || "") === (b.id || ""));
  }
  function morphChildren(to, from) {
    let cur = to.firstChild;
    for (const n of Array.from(from.childNodes)) {
      if (cur && same(cur, n)) { morphNode(cur, n); cur = cur.nextSibling; }
      else to.insertBefore(n, cur);
    }
    while (cur) { const next = cur.nextSibling; to.removeChild(cur); cur = next; }
  }
  function morphNode(a, b) {
    if (a.nodeType !== 1) { if (a.nodeValue !== b.nodeValue) a.nodeValue = b.nodeValue; return; }
    if (a.hasAttribute("facet-ignore")) return;
    for (const at of Array.from(a.attributes)) if (!b.hasAttribute(at.name)) a.removeAttribute(at.name);
    for (const at of Array.from(b.attributes)) if (a.getAttribute(at.name) !== at.value) a.setAttribute(at.name, at.value);
    const tag = a.tagName, focused = a === document.activeElement;
    if (tag === "INPUT" || tag === "TEXTAREA") {
      if (focused) return; // never fight the user's typing
      if (a.type === "checkbox" || a.type === "radio") a.checked = b.hasAttribute("checked");
      else a.value = tag === "TEXTAREA" ? b.textContent : (b.getAttribute("value") || "");
      if (tag === "INPUT") return;
    }
    morphChildren(a, b);
  }
  function fragment(html) { const t = document.createElement("template"); t.innerHTML = html; return t.content; }

  // ---- live components --------------------------------------------------------
  const lives = new Map(); // subscription id -> root
  function mountLive(root) {
    if (root.facetId) return;
    const id = subscribe({ channel: "Facet::LiveChannel", token: root.getAttribute("facet-token") }, (msg) => apply(root, id, msg));
    root.facetId = id; lives.set(id, root);
    const every = root.getAttribute("facet-every");
    if (every) root.facetTimers = every.split(",").map((spec) => {
      const [ms, ev] = spec.split(":");
      return setInterval(() => perform(id, { action: "event", event: ev, value: {} }), +ms);
    });
  }
  function apply(root, id, msg) {
    if (msg.facet_info) { perform(id, { action: "info", info: msg.facet_info }); return; }
    if (msg.html != null) { morphChildren(root, fragment(msg.html)); scan(); }
    if (msg.patch) history.pushState({}, "", msg.patch);
    if (msg.navigate) location.href = msg.navigate;
    (msg.events || []).forEach(([name, detail]) => root.dispatchEvent(new CustomEvent("facet:" + name, { bubbles: true, detail })));
  }
  function scan() {
    document.querySelectorAll("[facet-live]").forEach(mountLive);
    for (const [id, root] of lives) if (!root.isConnected) {
      (root.facetTimers || []).forEach(clearInterval); lives.delete(id); unsubscribe(id);
    }
  }
  function values(el) {
    const v = {};
    for (const at of el.attributes) if (at.name.startsWith("facet-value-")) v[at.name.slice(12)] = at.value;
    return v;
  }
  function formValues(form) {
    const v = {};
    new FormData(form).forEach((val, k) => { if (typeof val === "string") v[k] = k in v ? v[k] + "," + val : val; });
    return v;
  }
  function push(el, event, value) {
    const root = el.closest("[facet-live]");
    if (root && root.facetId) perform(root.facetId, { action: "event", event, value });
  }
  document.addEventListener("click", (e) => {
    const el = e.target.closest("[facet-click]");
    if (!el) return;
    e.preventDefault();
    push(el, el.getAttribute("facet-click"), values(el));
  });
  document.addEventListener("submit", (e) => {
    const form = e.target.closest("form[facet-submit]");
    if (form) { e.preventDefault(); push(form, form.getAttribute("facet-submit"), Object.assign(formValues(form), values(form))); return; }
    const remote = e.target.closest("form[data-facet-stream]");
    if (remote && !window.Turbo) { e.preventDefault(); submitStream(remote); }
  });
  const timers = new WeakMap();
  document.addEventListener("input", (e) => {
    const el = e.target.closest("[facet-change]");
    if (!el) return;
    const t = e.target;
    const fire = () => {
      const v = el.tagName === "FORM" ? formValues(el)
        : { [t.name || "value"]: t.type === "checkbox" ? (t.checked ? "1" : "0") : t.value };
      push(el, el.getAttribute("facet-change"), Object.assign(v, values(el)));
    };
    const textual = t.tagName === "TEXTAREA" || (t.tagName === "INPUT" && !/^(checkbox|radio|range|color)$/.test(t.type));
    const delay = +(el.getAttribute("facet-debounce") || (textual ? 150 : 0));
    clearTimeout(timers.get(el));
    if (delay) timers.set(el, setTimeout(fire, delay)); else fire();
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
    streamElements(); scan();
    new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true });
  }
  if (document.readyState === "complete") start();
  else { document.addEventListener("DOMContentLoaded", start); window.addEventListener("load", start); }
  window.Facet = { subscribe, unsubscribe, perform, morph: morphChildren };
})();
