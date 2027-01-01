/* rusp-offline.js -- Rusp's offline runtime (part of Rusp, same license).
 * One file for both sides of docs/offline.md:
 * - the service worker (/service-worker loads it with importScripts, then
 *   the app's offline_config.js and app/views/pwa/service-worker.js):
 *   a caching strategy per route, writes made offline kept in an outbox,
 *   replay when the network is back (also from Background Sync);
 * - the page (`import "rusp-offline"` in the outbox Stimulus controller):
 *   the offline indicator, optimistic rows, "sync now", retries with
 *   backoff, the conflict handler.
 * Both reach the outbox in IndexedDB ("rusp-offline") and tell each other
 * what happened on a BroadcastChannel of the same name. Every queued write
 * carries an Idempotency-Key, set before its first attempt, so the server
 * (Rusp.offline) runs it once however often it is sent. */
(function (root) {
  "use strict";
  if (root.RuspOffline) return;

  const NAME = "rusp-offline";
  const STORE = "outbox";
  const SYNC_TAG = "rusp-outbox";
  const CACHES = { assets: "rusp-assets", pages: "rusp-pages", data: "rusp-data" };
  const WRITES = ["POST", "PUT", "PATCH", "DELETE"];
  const KEPT_HEADERS = ["content-type", "accept", "x-csrf-token", "x-requested-with", "authorization"];
  const META_FIELD = "_rusp_outbox";
  const inWorker = typeof ServiceWorkerGlobalScope !== "undefined" && root instanceof ServiceWorkerGlobalScope;
  let currentConfig = null;

  function uuid() {
    const c = root.crypto;
    if (c && c.randomUUID) return c.randomUUID();
    const b = new Uint8Array(16);
    c.getRandomValues(b);
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    const h = Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
    return h.slice(0, 8) + "-" + h.slice(8, 12) + "-" + h.slice(12, 16) + "-" + h.slice(16, 20) + "-" + h.slice(20);
  }

  function normalize(c) {
    c = c || {};
    const o = Object.assign({ syncPath: "/rusp/sync", exclude: [], batch: 25 }, c.outbox || {});
    o.retry = Object.assign({ base: 2000, max: 300000, check: 30000 }, o.retry || {});
    return Object.assign({ routes: [], precache: [], offlinePage: null, serviceWorker: "/service-worker" }, c, { outbox: o });
  }

  // ---- the outbox (IndexedDB) -------------------------------------------------
  let dbPromise = null;
  function db() {
    if (!dbPromise) {
      dbPromise = new Promise((resolve, reject) => {
        const open = indexedDB.open(NAME, 1);
        open.onupgradeneeded = () => {
          const s = open.result.createObjectStore(STORE, { keyPath: "id" });
          s.createIndex("createdAt", "createdAt");
        };
        open.onsuccess = () => {
          const d = open.result;
          d.onversionchange = () => { d.close(); dbPromise = null; };
          resolve(d);
        };
        open.onerror = () => { dbPromise = null; reject(open.error); };
      });
    }
    return dbPromise;
  }
  function run(mode, work) {
    return db().then((d) => new Promise((resolve, reject) => {
      const t = d.transaction(STORE, mode);
      const req = work(t.objectStore(STORE));
      t.oncomplete = () => resolve(req ? req.result : undefined);
      t.onerror = () => reject(t.error);
      t.onabort = () => reject(t.error);
    }));
  }
  const outbox = {
    put: (entry) => run("readwrite", (s) => s.put(entry)),
    get: (id) => run("readonly", (s) => s.get(id)),
    remove: (id) => run("readwrite", (s) => s.delete(id)),
    all: () => run("readonly", (s) => s.index("createdAt").getAll()),
    clear: () => run("readwrite", (s) => s.clear()),
  };
  function pendingOf(list) { return list.filter((e) => e.status === "pending"); }

  // ---- telling the other side ---------------------------------------------------
  const listeners = new Set();
  let channel = null;
  try {
    channel = new BroadcastChannel(NAME);
    channel.onmessage = (e) => deliver(e.data);
  } catch (_) { channel = null; }
  function deliver(msg) {
    listeners.forEach((fn) => { try { fn(msg); } catch (err) { console.error(err); } });
  }
  function tell(msg) {
    deliver(msg);
    if (channel) channel.postMessage(msg);
  }
  function on(fn) {
    listeners.add(fn);
    return () => listeners.delete(fn);
  }
  function summary(e) {
    return { id: e.id, method: e.method, url: e.url, meta: e.meta, fields: e.fields, status: e.status, createdAt: e.createdAt };
  }

  // ---- entries and requests -------------------------------------------------------
  function textual(type) {
    return !type || /^text\/|^application\/(x-www-form-urlencoded|json|xml)|\+json|\+xml/i.test(type);
  }
  function parseMeta(raw) {
    try { return JSON.parse(raw) || {}; } catch (_) { return {}; }
  }
  function addField(fields, k, v) {
    if (k !== "authenticity_token" && k !== "_method" && !(k in fields)) fields[k] = v;
  }
  async function entryFrom(req) {
    const headers = {};
    KEPT_HEADERS.forEach((h) => { const v = req.headers.get(h); if (v) headers[h] = v; });
    const entry = {
      id: uuid(), key: req.headers.get("idempotency-key") || uuid(), createdAt: Date.now(), method: req.method,
      url: req.url, headers, body: null, form: null, meta: {}, fields: {}, status: "pending", attempts: 0,
    };
    const type = headers["content-type"] || "";
    if (/multipart\/form-data/i.test(type)) {
      const fd = await req.clone().formData();
      const form = [];
      fd.forEach((v, k) => {
        if (k === META_FIELD) { entry.meta = parseMeta(v); return; }
        form.push([k, v]);
        if (typeof v === "string") addField(entry.fields, k, v);
      });
      entry.form = form;
      delete headers["content-type"];
    } else if (textual(type)) {
      let text = await req.clone().text();
      if (/x-www-form-urlencoded/i.test(type)) {
        const p = new URLSearchParams(text);
        if (p.has(META_FIELD)) {
          entry.meta = parseMeta(p.get(META_FIELD));
          p.delete(META_FIELD);
          text = p.toString();
        }
        p.forEach((v, k) => addField(entry.fields, k, v));
      } else if (/json/i.test(type)) {
        try { flatten(JSON.parse(text), "", entry.fields); } catch (_) { /* not JSON after all */ }
      }
      entry.body = text || null;
    } else {
      const b = await req.clone().blob();
      entry.body = b.size ? b : null;
    }
    return entry;
  }
  function flatten(v, prefix, out) {
    if (v && typeof v === "object" && !Array.isArray(v)) {
      Object.keys(v).forEach((k) => flatten(v[k], prefix ? prefix + "[" + k + "]" : k, out));
    } else if (prefix && v !== null && typeof v !== "object") {
      addField(out, prefix, String(v));
    }
  }
  function bodyOf(e) {
    if (e.form) {
      const fd = new FormData();
      e.form.forEach((kv) => fd.append(kv[0], kv[1]));
      return fd;
    }
    return e.body == null ? undefined : e.body;
  }
  function requestFrom(e, extra, redirect, base) {
    const headers = new Headers(base || e.headers);
    if (e.form) headers.delete("content-type");
    Object.keys(extra || {}).forEach((k) => headers.set(k, extra[k]));
    headers.set("Idempotency-Key", e.key);
    const init = { method: e.method, headers, body: bodyOf(e), credentials: "same-origin", redirect: redirect || "manual" };
    if (e.referrer) init.referrer = e.referrer;
    return new Request(e.url, init);
  }
  // A copy of the entry with the page's current CSRF token in it (the
  // token kept with a write can be older than the session's).
  function withToken(e, token) {
    const c = Object.assign({}, e, { headers: Object.assign({}, e.headers) });
    if (!token) return c;
    if (c.headers["x-csrf-token"]) c.headers["x-csrf-token"] = token;
    if (typeof c.body === "string" && /x-www-form-urlencoded/i.test(c.headers["content-type"] || "")) {
      const p = new URLSearchParams(c.body);
      if (p.has("authenticity_token")) { p.set("authenticity_token", token); c.body = p.toString(); }
    }
    if (c.form) c.form = c.form.map((kv) => [kv[0], kv[0] === "authenticity_token" ? token : kv[1]]);
    return c;
  }
  // Sets every lock_version (form field `x[lock_version]` or JSON attribute)
  // of a write to `v`: sending it again over the server's version.
  function setLockVersion(e, v) {
    const s = String(v), hit = (k) => k === "lock_version" || /\[lock_version\]$/.test(k);
    if (typeof e.body === "string" && /x-www-form-urlencoded/i.test(e.headers["content-type"] || "")) {
      const p = new URLSearchParams(e.body);
      Array.from(p.keys()).forEach((k) => { if (hit(k)) p.set(k, s); });
      e.body = p.toString();
    } else if (typeof e.body === "string" && /json/i.test(e.headers["content-type"] || "")) {
      try {
        const d = JSON.parse(e.body);
        const walk = (o, depth) => {
          if (!o || typeof o !== "object" || depth > 2) return;
          Object.keys(o).forEach((k) => { if (k === "lock_version") o[k] = v; else walk(o[k], depth + 1); });
        };
        walk(d, 0);
        e.body = JSON.stringify(d);
      } catch (_) { /* leave it */ }
    }
    if (e.form) e.form = e.form.map((kv) => [kv[0], hit(kv[0]) ? s : kv[1]]);
  }

  // ---- replay ------------------------------------------------------------------------
  let replaying = null;
  function replay(options) {
    if (replaying) return replaying;
    const opt = options || {};
    const go = () => replayAll(opt);
    const locks = root.navigator && root.navigator.locks;
    replaying = (locks && locks.request ? locks.request(NAME, go) : go()).finally(() => { replaying = null; });
    return replaying;
  }
  function batchable(e) {
    return !e.form && (e.body == null || typeof e.body === "string");
  }
  async function replayAll(opt) {
    const config = normalize(opt.config || currentConfig);
    const out = { origin: opt.origin || (inWorker ? "worker" : ""), sent: 0, synced: 0, conflicts: 0, failed: 0,
                  offline: false, retryLater: false, auth: false, locations: [] };
    let entries = pendingOf(await outbox.all());
    let syncPath = config.outbox.syncPath;
    while (entries.length) {
      let n = 0;
      if (syncPath) while (n < entries.length && n < config.outbox.batch && batchable(entries[n])) n++;
      if (n > 1) {
        const r = await sendBatch(entries.slice(0, n), syncPath, opt, out);
        if (r === "unsupported") { syncPath = null; continue; }
        if (r !== "ok") break;
        entries = entries.slice(n);
        continue;
      }
      if ((await sendOne(entries.shift(), opt, out)) === "stop") break;
    }
    tell({ type: "replayed", result: out });
    return out;
  }
  async function sendOne(e, opt, out) {
    let res;
    try {
      res = await fetch(requestFrom(withToken(e, opt.csrf), { "X-Rusp-Replay": "1" }, "manual"));
    } catch (_) {
      out.offline = true;
      return "stop";
    }
    out.sent++;
    const status = res.type === "opaqueredirect" ? 303 : res.status;
    return settle(e, status, res.headers.get("location") || "", () => res.text(), out);
  }
  async function sendBatch(list, path, opt, out) {
    const requests = list.map((e) => {
      const c = withToken(e, opt.csrf);
      const u = new URL(c.url);
      return { id: c.id, method: c.method, url: u.pathname + u.search, headers: c.headers, body: c.body || "", idempotency_key: c.key };
    });
    const headers = { "Content-Type": "application/json", Accept: "application/json", "X-Rusp-Replay": "1" };
    if (opt.csrf) headers["X-CSRF-Token"] = opt.csrf;
    let res;
    try {
      res = await fetch(path, { method: "POST", headers, body: JSON.stringify({ requests }), credentials: "same-origin" });
    } catch (_) {
      out.offline = true;
      return "stop";
    }
    if (res.status === 404 || res.status === 405) return "unsupported";
    if (!res.ok) { out.retryLater = true; return "stop"; }
    let doc;
    try { doc = await res.json(); } catch (_) { out.retryLater = true; return "stop"; }
    const byId = new Map((doc.results || []).map((r) => [r.id, r]));
    for (const e of list) {
      const r = byId.get(e.id);
      if (!r) { out.retryLater = true; return "stop"; }
      out.sent++;
      if ((await settle(e, Number(r.status), r.location || "", () => Promise.resolve(r.body || ""), out)) === "stop") return "stop";
    }
    return "ok";
  }
  // What one answer means for its entry.
  async function settle(e, status, location, text, out) {
    if (status >= 200 && status < 400) {
      await outbox.remove(e.id);
      out.synced++;
      if (location) out.locations.push(location);
      tell({ type: "synced", entry: summary(e), location });
      return "ok";
    }
    const body = await text().catch(() => "");
    if (status === 409) {
      let doc = {};
      try { doc = JSON.parse(body) || {}; } catch (_) { doc = {}; }
      await outbox.put(Object.assign({}, e, { status: "conflict", conflict: { server: doc.record || null, message: doc.message || "" } }));
      out.conflicts++;
      tell({ type: "conflict", entry: summary(e) });
      return "ok";
    }
    if (status === 401 || status === 403 || (status === 422 && /authenticity|CSRF/i.test(body))) {
      out.auth = true; // the session changed: the page sends its fresh token
      return "stop";
    }
    if (status === 408 || status === 425 || status === 429 || status >= 500) {
      await outbox.put(Object.assign({}, e, { attempts: (e.attempts || 0) + 1 }));
      out.retryLater = true;
      return "stop";
    }
    // Refused as it stands (validation, gone): kept for the user to see.
    await outbox.put(Object.assign({}, e, { status: "failed", failure: { status, message: String(body).slice(0, 2000) } }));
    out.failed++;
    tell({ type: "failed", entry: summary(e) });
    return "ok";
  }
  // A conflict settled: "server" drops the write, "client" sends it again
  // over the server's version (with a new key).
  async function resolve(id, choice) {
    const e = await outbox.get(id);
    if (!e) return;
    if (choice === "client") {
      const server = (e.conflict && e.conflict.server) || {};
      const again = Object.assign({}, e, { status: "pending", key: uuid(), conflict: null, attempts: 0 });
      if (server.lock_version != null) setLockVersion(again, server.lock_version);
      await outbox.put(again);
      tell({ type: "queued", entry: summary(again) });
    } else {
      await outbox.remove(id);
      tell({ type: "resolved", id });
    }
  }
  function registerSync(reg) {
    if (reg && reg.sync && reg.sync.register) reg.sync.register(SYNC_TAG).catch(() => {});
  }

  // ---- the service worker ------------------------------------------------------------------
  const DEFAULT_ROUTES = [
    { match: /-[0-9a-f]{16}\.[A-Za-z0-9]+$/, strategy: "cache-first" },
    { match: "/assets/", strategy: "cache-first" },
    { match: { accept: "text/html" }, strategy: "network-first" },
    { match: /\.json$/, strategy: "stale-while-revalidate" },
    { match: { accept: "application/json" }, strategy: "stale-while-revalidate" },
    { match: /\.(css|js|mjs|png|jpe?g|gif|webp|avif|svg|ico|woff2?|ttf)$/, strategy: "cache-first" },
  ];
  const OFFLINE_HTML = "<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" +
    "<title>Offline</title><style>body{font:16px/1.5 system-ui,sans-serif;max-width:32rem;margin:15vh auto;padding:0 1rem;color:#333}</style>" +
    "<h1>You are offline</h1><p>This page was not saved for offline use. It loads when the connection is back.</p>" +
    "<script>addEventListener(\"online\", function () { location.reload() })</script>";

  function matches(m, req, url) {
    if (typeof m === "string") return url.pathname.startsWith(m);
    if (m instanceof RegExp) return m.test(url.pathname);
    if (typeof m === "function") return !!m(url, req);
    if (m && typeof m === "object") {
      if (m.path && !matches(m.path, req, url)) return false;
      if (m.accept) {
        const html = m.accept === "text/html" && req.mode === "navigate";
        if (!html && (req.headers.get("accept") || "").indexOf(m.accept) < 0) return false;
      }
      return true;
    }
    return false;
  }
  function ruleFor(req, url, config) {
    const list = config.routes.concat(DEFAULT_ROUTES);
    for (let i = 0; i < list.length; i++) if (matches(list[i].match, req, url)) return list[i];
    return null;
  }
  function excluded(url, config) {
    const list = config.outbox.exclude.concat(config.outbox.syncPath ? [config.outbox.syncPath] : []);
    return list.some((m) => matches(m, null, url));
  }
  function isHTML(req) {
    return req.mode === "navigate" || (req.headers.get("accept") || "").indexOf("text/html") >= 0;
  }
  function cacheFor(req, rule) {
    if (rule.cache) return rule.cache;
    if (rule.strategy === "cache-first") return CACHES.assets;
    return isHTML(req) ? CACHES.pages : CACHES.data;
  }
  function keyOf(url) {
    const u = new URL(url);
    u.hash = "";
    return u.href;
  }
  let lastOnline = null;
  function online(v) {
    if (v === lastOnline) return;
    const back = v && lastOnline === false;
    lastOnline = v;
    tell({ type: "network", online: v });
    if (back) replay({ config: currentConfig }).catch(() => {});
  }
  async function keep(name, key, res, max) {
    if (!res || !res.ok || res.type !== "basic") return;
    if (/no-store/i.test(res.headers.get("cache-control") || "")) return;
    // a followed redirect is kept as a plain response under the URL it ended at
    const copy = res.redirected ? new Response(await res.blob(), { status: res.status, statusText: res.statusText, headers: res.headers }) : res;
    const cache = await caches.open(name);
    await cache.put(res.redirected ? keyOf(res.url) : key, copy);
    const keys = await cache.keys();
    const limit = max || 200;
    for (let i = 0; i < keys.length - limit; i++) await cache.delete(keys[i]);
  }
  function fromCache(key) {
    return caches.match(key, { ignoreVary: true });
  }
  async function offlineAnswer(req, config) {
    if (isHTML(req)) {
      if (config.offlinePage) {
        const page = await fromCache(keyOf(new URL(config.offlinePage, root.location.origin).href));
        if (page) return page;
      }
      return new Response(OFFLINE_HTML, { status: 503, headers: { "Content-Type": "text/html; charset=utf-8", "X-Rusp-Offline": "1" } });
    }
    return new Response("", { status: 503, headers: { "X-Rusp-Offline": "1" } });
  }
  const strategies = {
    "network-first": async (event, req, rule, config) => {
      const key = keyOf(req.url), name = cacheFor(req, rule);
      const network = fetch(req).then((res) => {
        online(true);
        event.waitUntil(keep(name, key, res.clone(), rule.maxEntries).catch(() => {}));
        return res;
      });
      network.catch(() => {});
      let timer = null;
      const late = new Promise((resolve) => {
        timer = setTimeout(() => fromCache(key).then((hit) => { if (hit) resolve(hit); }), rule.timeout || 4000);
      });
      try {
        return await Promise.race([network, late]);
      } catch (_) {
        online(false);
        return (await fromCache(key)) || offlineAnswer(req, config);
      } finally {
        clearTimeout(timer);
      }
    },
    "cache-first": async (event, req, rule, config) => {
      const key = keyOf(req.url);
      const hit = await fromCache(key);
      if (hit) return hit;
      try {
        const res = await fetch(req);
        online(true);
        event.waitUntil(keep(cacheFor(req, rule), key, res.clone(), rule.maxEntries).catch(() => {}));
        return res;
      } catch (_) {
        online(false);
        return offlineAnswer(req, config);
      }
    },
    "stale-while-revalidate": async (event, req, rule, config) => {
      const key = keyOf(req.url), name = cacheFor(req, rule);
      const hit = await fromCache(key);
      const network = fetch(req).then(async (res) => {
        online(true);
        await keep(name, key, res.clone(), rule.maxEntries).catch(() => {});
        return res;
      }, () => { online(false); return null; });
      if (hit) { event.waitUntil(network); return hit; }
      return (await network) || offlineAnswer(req, config);
    },
    "cache-only": async (event, req, rule, config) => (await fromCache(keyOf(req.url))) || offlineAnswer(req, config),
  };

  async function write(req, config) {
    const entry = await entryFrom(req);
    if (req.referrer && req.referrer.indexOf(root.location.origin + "/") === 0) entry.referrer = req.referrer;
    // writes queued before this one go first, so the server sees them in order
    if (pendingOf(await outbox.all()).length) await replay({ config }).catch(() => {});
    try {
      // the first attempt goes with every header the page set, plus the key
      const res = await fetch(requestFrom(entry, {}, req.mode === "navigate" ? "manual" : req.redirect, req.headers));
      online(true);
      return res;
    } catch (_) {
      online(false);
      await outbox.put(entry);
      tell({ type: "queued", entry: summary(entry) });
      registerSync(root.registration);
      return queuedAnswer(req, entry);
    }
  }
  function queuedAnswer(req, entry) {
    const headers = { "X-Rusp-Queued": entry.id, "Cache-Control": "no-store" };
    if (req.mode === "navigate") {
      let to = entry.meta.redirect || req.referrer || "/";
      to = new URL(to, root.location.origin);
      return Response.redirect(to.origin === root.location.origin ? to.href : root.location.origin + "/", 303);
    }
    if ((req.headers.get("accept") || "").indexOf("text/vnd.turbo-stream.html") >= 0) {
      headers["Content-Type"] = "text/vnd.turbo-stream.html; charset=utf-8";
      return new Response("", { status: 200, headers });
    }
    headers["Content-Type"] = "application/json; charset=utf-8";
    return new Response(JSON.stringify({ queued: true, id: entry.id, idempotency_key: entry.key }), { status: 202, headers });
  }
  async function precache(urls) {
    for (const u of urls) {
      const url = new URL(u, root.location.origin);
      const name = /\.[A-Za-z0-9]+$/.test(url.pathname) ? CACHES.assets : CACHES.pages;
      const cache = await caches.open(name);
      if (await cache.match(url.href)) continue;
      try { await cache.add(url.href); } catch (_) { /* fetched when first used */ }
    }
  }
  async function clearCaches() {
    const names = await caches.keys();
    await Promise.all(names.filter((n) => n.indexOf("rusp-") === 0).map((n) => caches.delete(n)));
  }
  function serviceWorker(config) {
    config = normalize(config);
    currentConfig = config;
    const urls = (root.RUSP_PRECACHE || []).concat(config.precache);
    root.addEventListener("install", (event) => {
      event.waitUntil(precache(urls).then(() => root.skipWaiting()));
    });
    root.addEventListener("activate", (event) => {
      event.waitUntil(caches.keys()
        .then((names) => Promise.all(names.filter((n) => n.indexOf("rusp-") === 0 && !Object.values(CACHES).includes(n)).map((n) => caches.delete(n))))
        .then(() => root.clients.claim()));
    });
    root.addEventListener("fetch", (event) => {
      const req = event.request;
      const url = new URL(req.url);
      if (url.origin !== root.location.origin) return;
      if (req.headers.get("x-rusp-replay") || req.headers.get("x-rusp-outbox") === "off") return;
      if (req.method === "GET") {
        if (url.pathname === root.location.pathname || req.headers.has("range")) return;
        const rule = ruleFor(req, url, config);
        const go = rule && strategies[rule.strategy];
        if (go) event.respondWith(go(event, req, rule, config));
        return;
      }
      if (WRITES.indexOf(req.method) < 0 || excluded(url, config)) return;
      event.respondWith(write(req, config));
    });
    root.addEventListener("sync", (event) => {
      if (event.tag !== SYNC_TAG) return;
      event.waitUntil(replay({ config }).then((r) => {
        if (r.offline || r.retryLater) throw new Error("rusp-offline: the outbox waits for the next sync");
      }));
    });
    root.addEventListener("message", (event) => {
      const d = event.data || {};
      if (d.type === "rusp:sync") event.waitUntil(replay({ config, csrf: d.csrf, origin: d.origin }));
      if (d.type === "rusp:clear") event.waitUntil(clearCaches());
    });
  }

  // ---- the page --------------------------------------------------------------------------
  function escapeHTML(s) {
    return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&#39;" }[c]));
  }
  function fieldOf(e, name) {
    const f = e.fields || {};
    if (name in f) return f[name];
    const k = Object.keys(f).find((x) => x.slice(-(name.length + 2)) === "[" + name + "]");
    return k ? f[k] : "";
  }
  function labelOf(e) {
    if (e.meta && e.meta.label) return e.meta.label;
    const f = e.fields || {};
    const k = Object.keys(f).find((x) => /(^|\[)(title|name|subject)\]?$/.test(x));
    return k ? f[k] : "";
  }
  class Page {
    constructor(config, hooks) {
      this.config = config;
      this.hooks = hooks;
      this.id = uuid();
      this.retry = 0;
      this.timer = null;
      this.reachable = true;
      this.state = { online: navigator.onLine !== false, pending: 0, failed: 0, conflicts: 0, syncing: false, message: "" };
      this.offs = [];
      currentConfig = config;
      this.listen(root, "online", () => { this.retry = 0; clearTimeout(this.timer); this.timer = null; this.reachable = true; this.update(); this.sync(); });
      this.listen(root, "offline", () => this.update());
      this.listen(document, "submit", (e) => this.annotate(e), true);
      this.listen(document, "turbo:submit-end", (e) => this.submitted(e));
      this.listen(document, "turbo:load", () => this.refresh());
      this.listen(document, "visibilitychange", () => { if (document.visibilityState === "visible") this.kick(); });
      this.offs.push(on((m) => this.message(m)));
      this.interval = setInterval(() => this.kick(), config.outbox.retry.check);
      this.register();
      this.refresh().then(() => this.kick());
    }
    listen(target, name, fn, capture) {
      target.addEventListener(name, fn, !!capture);
      this.offs.push(() => target.removeEventListener(name, fn, !!capture));
    }
    stop() {
      this.offs.forEach((f) => f());
      clearInterval(this.interval);
      clearTimeout(this.timer);
    }
    register() {
      if (!("serviceWorker" in navigator) || !this.config.serviceWorker) return;
      navigator.serviceWorker.register(this.config.serviceWorker, { scope: "/" })
        .catch((err) => console.warn("rusp-offline: the service worker was not registered", err));
    }
    set(patch) {
      Object.assign(this.state, patch);
      document.documentElement.toggleAttribute("data-offline", !this.state.online);
      if (this.hooks.render) this.hooks.render(Object.assign({}, this.state));
    }
    update() {
      this.set({ online: navigator.onLine !== false && this.reachable });
    }
    notify(text) {
      this.set({ message: text });
      clearTimeout(this.noteTimer);
      this.noteTimer = setTimeout(() => this.set({ message: "" }), 10000);
      if (this.hooks.notify) this.hooks.notify(text);
    }
    // Forms say what an offline write looks like: data-offline-redirect (where
    // to go once it is queued), data-offline-target + data-offline-template
    // (an optimistic row), data-offline-label (its name in messages).
    annotate(event) {
      const form = event.target;
      if (!(form instanceof HTMLFormElement)) return;
      const d = form.dataset, meta = {};
      if (d.offlineRedirect) meta.redirect = d.offlineRedirect;
      if (d.offlineTarget && d.offlineTemplate) meta.optimistic = { target: d.offlineTarget, template: d.offlineTemplate, position: d.offlinePosition || "append" };
      if (d.offlineLabel) meta.label = d.offlineLabel;
      let input = form.querySelector("input[name=\"" + META_FIELD + "\"]");
      if (!Object.keys(meta).length) { if (input) input.remove(); return; }
      if (!input) {
        input = document.createElement("input");
        input.type = "hidden";
        input.name = META_FIELD;
        form.appendChild(input);
      }
      input.value = JSON.stringify(meta);
    }
    async submitted(event) {
      const fr = event.detail && event.detail.fetchResponse;
      const res = fr && fr.response;
      const id = res && res.headers.get("X-Rusp-Queued");
      if (!id) return;
      const entry = await outbox.get(id);
      if (event.target && event.target.reset) event.target.reset();
      await this.refresh();
      const to = entry && entry.meta && entry.meta.redirect;
      if (to && root.Turbo) root.Turbo.visit(to);
      else if (to) root.location.href = to;
      else this.notify("Saved offline; it will sync when the connection is back.");
    }
    message(m) {
      if (!m || !m.type) return;
      if (m.type === "network") { this.reachable = m.online; this.update(); }
      if (m.type === "replayed") this.replayed(m.result);
      if (m.type !== "network") this.refresh();
    }
    replayed(r) {
      if (r.offline) { this.reachable = false; this.update(); this.schedule(); }
      else if (r.retryLater) this.schedule();
      else this.retry = 0;
      if (r.auth) this.notify("Sign in again (or reload the page) to sync your changes.");
      if (r.conflicts) this.conflicts();
      if (r.failed) this.notify(r.failed === 1 ? "A change could not be saved." : r.failed + " changes could not be saved.");
      if (!r.synced) return;
      this.reachable = true;
      this.update();
      const mine = r.origin === this.id || (r.origin === "worker" && document.visibilityState === "visible");
      if (!mine) return;
      if (this.hooks.synced) this.hooks.synced(r);
      const evt = new CustomEvent("rusp:offline:synced", { detail: r, cancelable: true });
      if (!document.dispatchEvent(evt)) return;
      const a = document.activeElement;
      const editing = a && /^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName) && a.type !== "submit";
      if (root.Turbo && root.Turbo.visit) root.Turbo.visit(root.location.href, { action: "replace" });
      else if (!editing) root.location.reload();
      else this.notify("Your changes are synced; reload to see the latest.");
    }
    async conflicts() {
      const list = (await outbox.all()).filter((e) => e.status === "conflict");
      let again = false;
      for (const e of list) {
        const conflict = { id: e.id, method: e.method, url: e.url, fields: e.fields, meta: e.meta, label: labelOf(e),
                           server: e.conflict && e.conflict.server, message: e.conflict && e.conflict.message };
        const evt = new CustomEvent("rusp:offline:conflict", { detail: conflict, cancelable: true });
        if (!document.dispatchEvent(evt)) continue; // the app settles it: RuspOffline.resolve(id, choice)
        let choice = "server";
        if (typeof this.config.onConflict === "function") {
          try { choice = (await this.config.onConflict(conflict)) || "server"; } catch (err) { console.error(err); }
        }
        if (choice === "keep") continue;
        await resolve(e.id, choice === "client" ? "client" : "server");
        if (choice === "client") again = true;
        else this.notify((conflict.label ? "“" + conflict.label + "”" : "A change") + " was changed by someone else meanwhile; their version was kept.");
      }
      await this.refresh();
      if (again) this.sync();
    }
    async refresh() {
      const all = await outbox.all();
      const pending = pendingOf(all);
      this.set({
        pending: pending.length, failed: all.filter((e) => e.status === "failed").length,
        conflicts: all.filter((e) => e.status === "conflict").length,
      });
      this.optimistic(pending);
    }
    // Optimistic rows: each pending write whose form named a target and a
    // <template> shown in that target, its {{field}} placeholders filled in.
    optimistic(pending) {
      const ids = new Set(pending.map((e) => e.id));
      document.querySelectorAll("[data-outbox-id]").forEach((n) => { if (!ids.has(n.dataset.outboxId)) n.remove(); });
      pending.forEach((e) => {
        const o = e.meta && e.meta.optimistic;
        if (!o) return;
        const target = document.getElementById(o.target), tpl = document.getElementById(o.template);
        if (!target || !tpl || target.querySelector("[data-outbox-id=\"" + e.id + "\"]")) return;
        const box = document.createElement("template");
        box.innerHTML = tpl.innerHTML.replace(/\{\{\s*([^}\s]+)\s*\}\}/g, (_, name) => escapeHTML(fieldOf(e, name))).trim();
        Array.from(box.content.children).forEach((n) => { n.dataset.outboxId = e.id; n.classList.add("outbox-pending"); });
        if (o.position === "prepend") target.prepend(box.content); else target.append(box.content);
      });
    }
    sync() {
      if (navigator.onLine === false) { this.update(); return Promise.resolve(null); }
      this.set({ syncing: true });
      const meta = document.querySelector("meta[name=\"csrf-token\"]");
      return replay({ config: this.config, csrf: meta ? meta.content : "", origin: this.id })
        .catch((err) => { console.error(err); return null; })
        .finally(() => this.set({ syncing: false }));
    }
    kick() {
      if (this.state.pending > 0 && navigator.onLine !== false && !this.timer) this.sync();
    }
    schedule() {
      if (this.timer) return;
      const r = this.config.outbox.retry;
      const delay = Math.min(r.max, r.base * Math.pow(2, this.retry)) * (0.75 + Math.random() * 0.5);
      this.retry++;
      this.timer = setTimeout(() => { this.timer = null; this.sync(); }, delay);
    }
    async discardFailed() {
      const all = await outbox.all();
      for (const e of all) if (e.status === "failed") await outbox.remove(e.id);
      await this.refresh();
    }
  }
  function page(config, hooks) {
    return new Page(normalize(config), hooks || {});
  }
  // Forgets everything kept for offline use (on sign-out: the pages kept are
  // the signed-in user's).
  async function clear() {
    await outbox.clear();
    if (root.caches) await clearCaches();
  }

  root.RuspOffline = { serviceWorker, page, replay, resolve, outbox, on, clear, uuid, normalize };
})(typeof self !== "undefined" ? self : globalThis);
