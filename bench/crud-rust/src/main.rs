// CRUD API (bench/crud/SPEC.md) in Rust: axum on tokio's multi-threaded
// runtime (one worker thread per core by default) + rusqlite (system
// SQLite) + serde_json. Each worker thread owns a read-write connection
// in a thread_local (WAL, synchronous=NORMAL, foreign keys, 5 s busy
// timeout) with prepare_cached statements; queries run inline on the
// worker (tens of microseconds; a write waiting on SQLite's lock blocks
// that worker, as it blocks a C event loop), the same trade page-rust
// makes, rather than via spawn_blocking or a pool. Responses are serde
// structs (fields in the spec's key order).
use axum::{
    body::Bytes,
    extract::{Path, RawQuery},
    http::{header, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, Row};
use serde::Serialize;
use serde_json::Value;
use std::cell::RefCell;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const SELECT: &str = "SELECT a.id, a.title, a.body, a.author_id, a.published, a.created_at, a.updated_at, u.name \
     FROM articles a JOIN authors u ON u.id = a.author_id";

thread_local! {
    static DB: RefCell<Connection> = RefCell::new({
        let path = std::env::var("CRUD_DB").unwrap_or_else(|_| "bench/crud/crud.sqlite3".into());
        let c = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)
            .expect("open database");
        c.busy_timeout(Duration::from_millis(5000)).unwrap();
        c.execute_batch("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;").unwrap();
        c
    });
}

#[derive(Serialize)]
struct Author {
    id: i64,
    name: String,
}

#[derive(Serialize)]
struct Article {
    id: i64,
    title: String,
    body: Option<String>,
    author_id: i64,
    published: bool,
    created_at: String,
    updated_at: String,
    author: Author,
}

impl Article {
    fn from_row(r: &Row) -> rusqlite::Result<Article> {
        let author_id: i64 = r.get(3)?;
        Ok(Article {
            id: r.get(0)?,
            title: r.get(1)?,
            body: r.get(2)?,
            author_id,
            published: r.get(4)?,
            created_at: r.get(5)?,
            updated_at: r.get(6)?,
            author: Author { id: author_id, name: r.get(7)? },
        })
    }
}

#[derive(Serialize, Default)]
struct ErrorList {
    #[serde(skip_serializing_if = "Option::is_none")]
    author: Option<[&'static str; 1]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    title: Option<[&'static str; 1]>,
}

#[derive(Serialize)]
struct Errors {
    errors: ErrorList,
}

fn json<T: Serialize>(status: StatusCode, v: &T) -> Response {
    let body = serde_json::to_vec(v).unwrap();
    let mut r = (status, body).into_response();
    let h = r.headers_mut();
    h.insert(header::SERVER, HeaderValue::from_static("Rust"));
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json; charset=utf-8"));
    r
}

fn status(code: StatusCode) -> Response {
    let mut r = if code == StatusCode::NO_CONTENT { code.into_response() } else { (code, code.canonical_reason().unwrap_or("")).into_response() };
    r.headers_mut().insert(header::SERVER, HeaderValue::from_static("Rust"));
    r
}

fn server_error(e: rusqlite::Error) -> Response {
    (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response()
}

// "YYYY-MM-DD HH:MM:SS", UTC, now (Howard Hinnant's civil_from_days).
fn now() -> String {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    let (days, rem) = (secs.div_euclid(86400), secs.rem_euclid(86400));
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
    format!("{:04}-{:02}-{:02} {:02}:{:02}:{:02}", y, m, d, rem / 3600, rem % 3600 / 60, rem % 60)
}

fn find(db: &Connection, id: i64) -> rusqlite::Result<Option<Article>> {
    db.prepare_cached(&format!("{SELECT} WHERE a.id = ?"))?.query_row([id], Article::from_row).optional()
}

async fn index(RawQuery(q): RawQuery) -> Response {
    let page = q
        .as_deref()
        .unwrap_or("")
        .split('&')
        .find_map(|kv| kv.strip_prefix("page="))
        .and_then(|v| v.parse::<i64>().ok())
        .filter(|&p| p >= 1)
        .unwrap_or(1);
    let res: rusqlite::Result<Vec<Article>> = DB.with(|db| {
        let db = db.borrow();
        let mut st = db.prepare_cached(&format!("{SELECT} ORDER BY a.id DESC LIMIT 20 OFFSET ?"))?;
        let rows = st.query_map([(page - 1) * 20], Article::from_row)?;
        rows.collect()
    });
    match res {
        Ok(list) => json(StatusCode::OK, &list),
        Err(e) => server_error(e),
    }
}

async fn show(Path(id): Path<String>) -> Response {
    let Ok(id) = id.parse::<i64>() else { return status(StatusCode::NOT_FOUND) };
    match DB.with(|db| find(&db.borrow(), id)) {
        Ok(Some(a)) => json(StatusCode::OK, &a),
        Ok(None) => status(StatusCode::NOT_FOUND),
        Err(e) => server_error(e),
    }
}

// A record being validated (title and author_id may be null).
struct Draft {
    title: Option<String>,
    body: Option<String>,
    author_id: Option<i64>,
    published: bool,
}

// Assigns the keys present in {"article": {...}}; None = a bad request.
fn apply(d: &mut Draft, raw: &[u8]) -> Option<()> {
    let v: Value = serde_json::from_slice(raw).ok()?;
    let art = v.get("article")?.as_object()?;
    if let Some(t) = art.get("title") {
        d.title = if t.is_null() { None } else { Some(t.as_str()?.to_owned()) };
    }
    if let Some(b) = art.get("body") {
        d.body = if b.is_null() { None } else { Some(b.as_str()?.to_owned()) };
    }
    if let Some(a) = art.get("author_id") {
        d.author_id = if a.is_null() { None } else { Some(a.as_i64()?) };
    }
    if let Some(p) = art.get("published") {
        if !p.is_null() {
            d.published = p.as_bool()?;
        }
    }
    Some(())
}

// Ok(Ok(author name)) when valid, Ok(Err(errors)) when not.
fn validate(db: &Connection, d: &Draft) -> rusqlite::Result<Result<String, Errors>> {
    let mut e = ErrorList::default();
    let mut name = String::new();
    match d.author_id {
        None => e.author = Some(["must exist"]),
        Some(aid) => match db.prepare_cached("SELECT name FROM authors WHERE id = ?")?.query_row([aid], |r| r.get(0)).optional()? {
            Some(n) => name = n,
            None => e.author = Some(["must exist"]),
        },
    }
    match &d.title {
        None => e.title = Some(["can't be blank"]),
        Some(t) if t.trim_matches(|c| matches!(c, ' ' | '\t' | '\n' | '\r' | '\x0c' | '\x0b')).is_empty() => e.title = Some(["can't be blank"]),
        Some(t) if t.chars().count() > 200 => e.title = Some(["is too long (maximum is 200 characters)"]),
        _ => {}
    }
    Ok(if e.author.is_some() || e.title.is_some() { Err(Errors { errors: e }) } else { Ok(name) })
}

fn article(id: i64, d: Draft, name: String, created_at: String, updated_at: String) -> Article {
    let aid = d.author_id.unwrap();
    Article {
        id,
        title: d.title.unwrap(),
        body: d.body,
        author_id: aid,
        published: d.published,
        created_at,
        updated_at,
        author: Author { id: aid, name },
    }
}

async fn create(body: Bytes) -> Response {
    let mut d = Draft { title: None, body: None, author_id: None, published: false };
    if apply(&mut d, &body).is_none() {
        return status(StatusCode::BAD_REQUEST);
    }
    let res: rusqlite::Result<Response> = DB.with(|db| {
        let db = db.borrow();
        let name = match validate(&db, &d)? {
            Ok(n) => n,
            Err(e) => return Ok(json(StatusCode::UNPROCESSABLE_ENTITY, &e)),
        };
        let ts = now();
        db.prepare_cached("INSERT INTO articles (title, body, author_id, published, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)")?
            .execute(params![d.title, d.body, d.author_id, d.published, ts, ts])?;
        let id = db.last_insert_rowid();
        Ok(json(StatusCode::CREATED, &article(id, d, name, ts.clone(), ts)))
    });
    res.unwrap_or_else(server_error)
}

async fn update(Path(id): Path<String>, body: Bytes) -> Response {
    let Ok(id) = id.parse::<i64>() else { return status(StatusCode::NOT_FOUND) };
    let res: rusqlite::Result<Response> = DB.with(|db| {
        let db = db.borrow();
        let Some(old) = find(&db, id)? else { return Ok(status(StatusCode::NOT_FOUND)) };
        let mut d = Draft { title: Some(old.title), body: old.body, author_id: Some(old.author_id), published: old.published };
        if apply(&mut d, &body).is_none() {
            return Ok(status(StatusCode::BAD_REQUEST));
        }
        let name = match validate(&db, &d)? {
            Ok(n) => n,
            Err(e) => return Ok(json(StatusCode::UNPROCESSABLE_ENTITY, &e)),
        };
        let ts = now();
        db.prepare_cached("UPDATE articles SET title = ?, body = ?, author_id = ?, published = ?, updated_at = ? WHERE id = ?")?
            .execute(params![d.title, d.body, d.author_id, d.published, ts, id])?;
        Ok(json(StatusCode::OK, &article(id, d, name, old.created_at, ts)))
    });
    res.unwrap_or_else(server_error)
}

async fn destroy(Path(id): Path<String>) -> Response {
    let Ok(id) = id.parse::<i64>() else { return status(StatusCode::NOT_FOUND) };
    match DB.with(|db| db.borrow().prepare_cached("DELETE FROM articles WHERE id = ?")?.execute([id])) {
        Ok(0) => status(StatusCode::NOT_FOUND),
        Ok(_) => status(StatusCode::NO_CONTENT),
        Err(e) => server_error(e),
    }
}

#[tokio::main]
async fn main() {
    let port = std::env::var("PORT").unwrap_or_else(|_| "8703".into());
    let app = Router::new()
        .route("/articles", get(index).post(create))
        .route("/articles/{id}", get(show).patch(update).put(update).delete(destroy))
        .fallback(|| async { status(StatusCode::NOT_FOUND) });
    let listener = tokio::net::TcpListener::bind(format!("127.0.0.1:{port}")).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
