// Room page (bench/page/SPEC.md) against PostgreSQL or MySQL in Rust: axum
// on tokio's multi-threaded runtime + sqlx (its own async drivers, no
// libpq/libmysqlclient). One pool (PAGE_POOL connections, default one per
// core) for the whole process; sqlx caches prepared statements per
// connection. PAGE_DATABASE_URL picks the database:
// postgres://user:pass@host:port/campfire or mysql://... . The rendering
// is bench/page-rust's, byte for byte.
use axum::{
    extract::{Path, State},
    http::{header, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use sqlx::Row;

const MSGS_SQL_PG: &str = "SELECT m.id, m.user_id, u.name, m.body, m.created_at FROM messages m JOIN users u ON u.id = m.user_id \
     WHERE m.room_id = $1 ORDER BY m.created_at DESC, m.id DESC LIMIT 40";
const MSGS_SQL_MY: &str = "SELECT m.id, m.user_id, u.name, m.body, m.created_at FROM messages m JOIN users u ON u.id = m.user_id \
     WHERE m.room_id = ? ORDER BY m.created_at DESC, m.id DESC LIMIT 40";

#[derive(Clone)]
enum Db {
    Pg(sqlx::PgPool),
    My(sqlx::MySqlPool),
}

struct Msg {
    id: i64,
    user_id: i64,
    name: String,
    body: String,
    at: String,
}

// HTML escape exactly as SPEC.md: & < > " '.
fn push_html(out: &mut String, s: &str) {
    let b = s.as_bytes();
    let mut run = 0;
    for (i, &c) in b.iter().enumerate() {
        let rep = match c {
            b'&' => "&amp;",
            b'<' => "&lt;",
            b'>' => "&gt;",
            b'"' => "&quot;",
            b'\'' => "&#39;",
            _ => continue,
        };
        out.push_str(&s[run..i]);
        out.push_str(rep);
        run = i + 1;
    }
    out.push_str(&s[run..]);
}

fn push_json_str(out: &mut String, s: &str) {
    out.push('"');
    let b = s.as_bytes();
    let mut run = 0;
    for (i, &c) in b.iter().enumerate() {
        if c >= 0x20 && c != b'"' && c != b'\\' {
            continue;
        }
        out.push_str(&s[run..i]);
        match c {
            b'"' => out.push_str("\\\""),
            b'\\' => out.push_str("\\\\"),
            b'\n' => out.push_str("\\n"),
            b'\r' => out.push_str("\\r"),
            b'\t' => out.push_str("\\t"),
            0x08 => out.push_str("\\b"),
            0x0c => out.push_str("\\f"),
            _ => out.push_str(&format!("\\u{:04x}", c)),
        }
        run = i + 1;
    }
    out.push_str(&s[run..]);
    out.push('"');
}

fn push_int(out: &mut String, v: i64) {
    out.push_str(itoa::Buffer::new().format(v));
}

fn reply(ctype: &'static str, body: String) -> Response {
    let mut r = body.into_response();
    let h = r.headers_mut();
    h.insert(header::SERVER, HeaderValue::from_static("Rust"));
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static(ctype));
    r
}

fn not_found() -> Response {
    (StatusCode::NOT_FOUND, "Not Found").into_response()
}


async fn fetch(db: &Db, rid: i64) -> Result<Option<(String, Vec<Msg>)>, sqlx::Error> {
    match db {
        Db::Pg(p) => {
            let room = sqlx::query("SELECT id, name FROM rooms WHERE id = $1").bind(rid).fetch_optional(p).await?;
            let Some(room) = room else { return Ok(None) };
            let name: String = room.try_get(1)?;
            let rows = sqlx::query(MSGS_SQL_PG).bind(rid).fetch_all(p).await?;
            let mut v = Vec::with_capacity(rows.len());
            for r in rows {
                v.push(Msg { id: r.try_get(0)?, user_id: r.try_get(1)?, name: r.try_get(2)?, body: r.try_get(3)?, at: r.try_get(4)? });
            }
            Ok(Some((name, v)))
        }
        Db::My(p) => {
            let room = sqlx::query("SELECT id, name FROM rooms WHERE id = ?").bind(rid).fetch_optional(p).await?;
            let Some(room) = room else { return Ok(None) };
            let name: String = room.try_get(1)?;
            let rows = sqlx::query(MSGS_SQL_MY).bind(rid).fetch_all(p).await?;
            let mut v = Vec::with_capacity(rows.len());
            for r in rows {
                v.push(Msg { id: r.try_get(0)?, user_id: r.try_get(1)?, name: r.try_get(2)?, body: r.try_get(3)?, at: r.try_get(4)? });
            }
            Ok(Some((name, v)))
        }
    }
}

fn render(rid: i64, json: bool, room: &str, msgs: &[Msg]) -> String {
    let mut rn = String::with_capacity(64);
    push_html(&mut rn, room);
    let mut b = String::with_capacity(32 << 10);
    if json {
        b.push('[');
        let mut first = true;
        for r in msgs {
            if !first {
                b.push(',');
            }
            first = false;
            b.push_str("{\"id\":");
            push_int(&mut b, r.id);
            b.push_str(",\"body\":");
            push_json_str(&mut b, &r.body);
            b.push_str(",\"created_at\":");
            push_json_str(&mut b, &r.at);
            b.push_str(",\"user\":{\"id\":");
            push_int(&mut b, r.user_id);
            b.push_str(",\"name\":");
            push_json_str(&mut b, &r.name);
            b.push_str("}}");
        }
        b.push(']');
        return b;
    }
        b.push_str("<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
        b.push_str(&rn);
        b.push_str(" | Campfire</title>\n<link rel=\"stylesheet\" href=\"/assets/campfire.css\">\n<script src=\"/assets/campfire.js\" defer></script>\n</head>\n<body>\n<header class=\"room-header\">\n<h1>");
        b.push_str(&rn);
        b.push_str("</h1>\n<nav><a href=\"/rooms\">All rooms</a> <a href=\"/rooms/");
        push_int(&mut b, rid);
        b.push_str("/settings\">Settings</a></nav>\n</header>\n<main id=\"messages\" class=\"messages\" data-room-id=\"");
        push_int(&mut b, rid);
        b.push_str("\">\n");
        for r in msgs {
            let id = r.id;
            let at = r.at.as_str();
            b.push_str("<article class=\"message\" id=\"message_");
            push_int(&mut b, id);
            b.push_str("\" data-user-id=\"");
            push_int(&mut b, r.user_id);
            b.push_str("\">\n<div class=\"message__meta\"><strong class=\"message__author\">");
            push_html(&mut b, &r.name);
            b.push_str("</strong> <a class=\"message__time\" href=\"/rooms/");
            push_int(&mut b, rid);
            b.push_str("/messages/");
            push_int(&mut b, id);
            b.push_str("\"><time datetime=\"");
            b.push_str(at);
            b.push_str("\">");
            b.push_str(at.get(11..16).unwrap_or(""));
            b.push_str("</time></a></div>\n<div class=\"message__body\">");
            push_html(&mut b, &r.body);
            b.push_str("</div>\n</article>\n");
        }
        b.push_str("</main>\n<form class=\"composer\" action=\"/rooms/");
        push_int(&mut b, rid);
        b.push_str("/messages\" method=\"post\">\n<textarea name=\"message[body]\" placeholder=\"Message ");
        b.push_str(&rn);
        b.push_str("\" rows=\"1\"></textarea>\n<button type=\"submit\">Send</button>\n</form>\n</body>\n</html>\n");
    b
}

async fn handle(db: &Db, id: &str, json: bool) -> Response {
    let Ok(rid) = id.parse::<i64>() else { return not_found() };
    match fetch(db, rid).await {
        Ok(Some((room, msgs))) => reply(if json { "application/json; charset=utf-8" } else { "text/html; charset=utf-8" }, render(rid, json, &room, &msgs)),
        Ok(None) => not_found(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}

async fn page(State(db): State<Db>, Path(id): Path<String>) -> Response {
    handle(&db, &id, false).await
}

async fn messages_json(State(db): State<Db>, Path(id): Path<String>) -> Response {
    handle(&db, &id, true).await
}

#[tokio::main]
async fn main() {
    let port = std::env::var("PORT").unwrap_or_else(|_| "8613".into());
    let url = std::env::var("PAGE_DATABASE_URL").expect("PAGE_DATABASE_URL");
    let n: u32 = std::env::var("PAGE_POOL").ok().and_then(|s| s.parse().ok())
        .unwrap_or_else(|| std::thread::available_parallelism().map(|n| n.get() as u32).unwrap_or(8));
    let db = if url.starts_with("postgres") {
        Db::Pg(sqlx::postgres::PgPoolOptions::new().max_connections(n).min_connections(n).connect(&url).await.expect("connect"))
    } else {
        Db::My(sqlx::mysql::MySqlPoolOptions::new().max_connections(n).min_connections(n).connect(&url).await.expect("connect"))
    };
    let app = Router::new()
        .route("/rooms/{id}", get(page))
        .route("/rooms/{id}/messages.json", get(messages_json))
        .with_state(db);
    let listener = tokio::net::TcpListener::bind(format!("127.0.0.1:{port}")).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
