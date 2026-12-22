// Room page (bench/page/SPEC.md) in Bun: Bun.serve routes + bun:sqlite
// (prepared statements cached by db.query, rows fetched as arrays with
// .values()). Bun runs JavaScript on one thread: this is one process on
// one core. bench/page-bun/cluster.js starts one per core with reusePort
// (only balanced on Linux).
import { Database } from "bun:sqlite";

const db = new Database(process.env.PAGE_DB || "bench/page/campfire.sqlite3", { readonly: true });
const roomQ = db.query("SELECT id, name FROM rooms WHERE id = ?");
const msgsQ = db.query(`SELECT m.id, m.user_id, u.name, m.body, m.created_at FROM messages m JOIN users u ON u.id = m.user_id
 WHERE m.room_id = ? ORDER BY m.created_at DESC, m.id DESC LIMIT 40`);

// HTML escape exactly as SPEC.md (Bun.escapeHTML writes &#x27; for ').
const ESC = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" };
const ANY = /[&<>"']/;
const ALL = /[&<>"']/g;
const h = (s) => (ANY.test(s) ? s.replace(ALL, (c) => ESC[c]) : s);

const HTML = { "Content-Type": "text/html; charset=utf-8", Server: "Bun" };
const JSONH = { "Content-Type": "application/json; charset=utf-8", Server: "Bun" };
const notFound = () => new Response("Not Found", { status: 404, headers: { Server: "Bun" } });

function roomId(req) {
  const id = req.params.id;
  return /^[0-9]+$/.test(id) ? Number(id) : -1;
}

function page(req) {
  const rid = roomId(req);
  const room = rid >= 0 && roomQ.values(rid)[0];
  if (!room) return notFound();
  const r = h(room[1]);
  let b = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${r} | Campfire</title>
<link rel="stylesheet" href="/assets/campfire.css">
<script src="/assets/campfire.js" defer></script>
</head>
<body>
<header class="room-header">
<h1>${r}</h1>
<nav><a href="/rooms">All rooms</a> <a href="/rooms/${rid}/settings">Settings</a></nav>
</header>
<main id="messages" class="messages" data-room-id="${rid}">
`;
  for (const [id, uid, name, body, at] of msgsQ.values(rid)) {
    b += `<article class="message" id="message_${id}" data-user-id="${uid}">
<div class="message__meta"><strong class="message__author">${h(name)}</strong> <a class="message__time" href="/rooms/${rid}/messages/${id}"><time datetime="${at}">${at.slice(11, 16)}</time></a></div>
<div class="message__body">${h(body)}</div>
</article>
`;
  }
  b += `</main>
<form class="composer" action="/rooms/${rid}/messages" method="post">
<textarea name="message[body]" placeholder="Message ${r}" rows="1"></textarea>
<button type="submit">Send</button>
</form>
</body>
</html>
`;
  return new Response(b, { headers: HTML });
}

function messages(req) {
  const rid = roomId(req);
  if (!(rid >= 0 && roomQ.values(rid)[0])) return notFound();
  const out = msgsQ.values(rid).map(([id, uid, name, body, created_at]) => ({ id, body, created_at, user: { id: uid, name } }));
  return new Response(JSON.stringify(out), { headers: JSONH });
}

Bun.serve({
  hostname: "127.0.0.1",
  port: Number(process.env.PORT || 8604),
  reusePort: process.env.REUSE_PORT === "1",
  routes: {
    "/rooms/:id": { GET: page },
    "/rooms/:id/messages.json": { GET: messages },
  },
  fetch: notFound,
});
