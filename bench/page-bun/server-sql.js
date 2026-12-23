// Room page (bench/page/SPEC.md) against PostgreSQL or MySQL in Bun:
// Bun.serve routes + Bun.sql (Bun's built-in client for both, a pool of
// PAGE_POOL connections, default 8; queries are prepared and cached by
// Bun.sql; rows fetched as arrays with .values()). PAGE_DATABASE_URL:
// postgres://... or mysql://... . Bun runs JavaScript on one thread: one
// process on one core. The rendering is server.js's.
import { SQL } from "bun";

const sql = new SQL(process.env.PAGE_DATABASE_URL, { max: Number(process.env.PAGE_POOL || 8) });
const roomQ = (rid) => sql`SELECT id, name FROM rooms WHERE id = ${rid}`.values();
const msgsQ = (rid) => sql`SELECT m.id, m.user_id, u.name, m.body, m.created_at FROM messages m JOIN users u ON u.id = m.user_id
 WHERE m.room_id = ${rid} ORDER BY m.created_at DESC, m.id DESC LIMIT 40`.values();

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

async function page(req) {
  const rid = roomId(req);
  const room = rid >= 0 && (await roomQ(rid))[0];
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
  for (const [id, uid, name, body, at] of await msgsQ(rid)) {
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

async function messages(req) {
  const rid = roomId(req);
  if (!(rid >= 0 && (await roomQ(rid))[0])) return notFound();
  // bigint columns come back from PostgreSQL as strings
  const out = (await msgsQ(rid)).map(([id, uid, name, body, created_at]) => ({ id: Number(id), body, created_at, user: { id: Number(uid), name } }));
  return new Response(JSON.stringify(out), { headers: JSONH });
}

Bun.serve({
  hostname: "127.0.0.1",
  port: Number(process.env.PORT || 8614),
  reusePort: process.env.REUSE_PORT === "1",
  routes: {
    "/rooms/:id": { GET: page },
    "/rooms/:id/messages.json": { GET: messages },
  },
  fetch: notFound,
});
