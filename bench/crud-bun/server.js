// CRUD API (bench/crud/SPEC.md) in Bun: Bun.serve routes + bun:sqlite
// (one read-write connection: WAL, synchronous=NORMAL, foreign keys, 5 s
// busy timeout; statements cached by db.query). JSON.parse/JSON.stringify
// for bodies. Bun runs JavaScript on one thread: this is one process on
// one core, and every query runs synchronously on it.
import { Database } from "bun:sqlite";

const db = new Database(process.env.CRUD_DB || "bench/crud/crud.sqlite3");
db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;");

const SELECT = `SELECT a.id, a.title, a.body, a.author_id, a.published, a.created_at, a.updated_at, u.name
 FROM articles a JOIN authors u ON u.id = a.author_id`;
const indexQ = db.query(`${SELECT} ORDER BY a.id DESC LIMIT 20 OFFSET ?`);
const showQ = db.query(`${SELECT} WHERE a.id = ?`);
const authorQ = db.query("SELECT name FROM authors WHERE id = ?");
const insertQ = db.query("INSERT INTO articles (title, body, author_id, published, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)");
const updateQ = db.query("UPDATE articles SET title = ?, body = ?, author_id = ?, published = ?, updated_at = ? WHERE id = ?");
const deleteQ = db.query("DELETE FROM articles WHERE id = ?");

const JSONH = { "Content-Type": "application/json; charset=utf-8", Server: "Bun" };
const json = (status, v) => new Response(JSON.stringify(v), { status, headers: JSONH });
const empty = (status) => new Response(status === 204 ? null : "Not Found", { status, headers: { Server: "Bun" } });

// Key order as SPEC.md: the columns, then the author.
const article = ([id, title, body, author_id, published, created_at, updated_at, name]) =>
  ({ id, title, body, author_id, published: published === 1, created_at, updated_at, author: { id: author_id, name } });

const now = () => new Date().toISOString().slice(0, 19).replace("T", " ");

function pathId(req) {
  const id = req.params.id;
  return /^[0-9]+$/.test(id) ? Number(id) : -1;
}

function codePoints(s) {
  let n = 0;
  for (const _ of s) n++;
  return n;
}

// Assigns the keys present in {"article": {...}} to d; false = a bad request.
async function apply(req, d) {
  let v;
  try { v = await req.json(); } catch { return false; }
  const a = v && v.article;
  if (!a || typeof a !== "object") return false;
  for (const k of ["title", "body", "author_id", "published"]) if (k in a) d[k] = a[k];
  if (d.published === null) d.published = false;
  return true;
}

// The author's name when valid, else the 422 body.
function validate(d) {
  const errors = {};
  const author = Number.isInteger(d.author_id) ? authorQ.values(d.author_id)[0] : undefined;
  if (!author) errors.author = ["must exist"];
  const t = d.title;
  if (typeof t !== "string" || /^[ \t\n\r\f\v]*$/.test(t)) errors.title = ["can't be blank"];
  else if (codePoints(t) > 200) errors.title = ["is too long (maximum is 200 characters)"];
  return author ? (errors.title ? { errors } : { name: author[0] }) : { errors };
}

const record = (id, d, name, created_at, updated_at) => ({
  id, title: d.title, body: d.body, author_id: d.author_id, published: !!d.published, created_at, updated_at,
  author: { id: d.author_id, name },
});

function index(req) {
  const p = Number.parseInt(new URL(req.url).searchParams.get("page"), 10);
  const page = p >= 1 ? p : 1;
  return json(200, indexQ.values((page - 1) * 20).map(article));
}

function show(req) {
  const id = pathId(req);
  const row = id >= 0 && showQ.values(id)[0];
  return row ? json(200, article(row)) : empty(404);
}

async function create(req) {
  const d = { title: null, body: null, author_id: null, published: false };
  if (!(await apply(req, d))) return empty(400);
  const v = validate(d);
  if (v.errors) return json(422, v);
  const ts = now();
  const { lastInsertRowid } = insertQ.run(d.title, d.body, d.author_id, d.published ? 1 : 0, ts, ts);
  return json(201, record(Number(lastInsertRowid), d, v.name, ts, ts));
}

async function update(req) {
  const id = pathId(req);
  const row = id >= 0 && showQ.values(id)[0];
  if (!row) return empty(404);
  const old = article(row);
  const d = { title: old.title, body: old.body, author_id: old.author_id, published: old.published };
  if (!(await apply(req, d))) return empty(400);
  const v = validate(d);
  if (v.errors) return json(422, v);
  const ts = now();
  updateQ.run(d.title, d.body, d.author_id, d.published ? 1 : 0, ts, id);
  return json(200, record(id, d, v.name, old.created_at, ts));
}

function destroy(req) {
  const id = pathId(req);
  if (id < 0) return empty(404);
  return deleteQ.run(id).changes ? empty(204) : empty(404);
}

Bun.serve({
  hostname: "127.0.0.1",
  port: Number(process.env.PORT || 8704),
  routes: {
    "/articles": { GET: index, POST: create },
    "/articles/:id": { GET: show, PATCH: update, PUT: update, DELETE: destroy },
  },
  fetch: () => empty(404),
});
