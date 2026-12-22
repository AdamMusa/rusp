// Room page (bench/page/SPEC.md) in Rust: axum on tokio's multi-threaded
// runtime (one worker thread per core by default) + rusqlite (system
// SQLite). Each worker thread owns a read-only connection in a
// thread_local and uses prepare_cached statements; queries run inline on
// the worker (they take tens of microseconds, the same trade the C server
// makes) rather than through spawn_blocking. Strings are borrowed from
// SQLite rows (get_ref) and rendered into one pre-sized String.
use axum::{
    extract::Path,
    http::{header, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use rusqlite::{Connection, OpenFlags};
use std::cell::RefCell;

const MSGS_SQL: &str = "SELECT m.id, m.user_id, u.name, m.body, m.created_at FROM messages m JOIN users u ON u.id = m.user_id \
     WHERE m.room_id = ? ORDER BY m.created_at DESC, m.id DESC LIMIT 40";

thread_local! {
    static DB: RefCell<Connection> = RefCell::new({
        let path = std::env::var("PAGE_DB").unwrap_or_else(|_| "bench/page/campfire.sqlite3".into());
        Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)
            .expect("open database")
    });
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

fn render(rid: i64, json: bool) -> rusqlite::Result<Option<String>> {
    DB.with(|db| {
        let db = db.borrow();
        let mut rs = db.prepare_cached("SELECT id, name FROM rooms WHERE id = ?")?;
        let mut q = rs.query([rid])?;
        let room = match q.next()? {
            Some(row) => row,
            None => return Ok(None),
        };
        let mut rn = String::with_capacity(64);
        push_html(&mut rn, room.get_ref(1)?.as_str()?);
        drop(q);
        let mut ms = db.prepare_cached(MSGS_SQL)?;
        let mut rows = ms.query([rid])?;
        let mut b = String::with_capacity(32 << 10);
        if json {
            b.push('[');
            let mut first = true;
            while let Some(r) = rows.next()? {
                if !first {
                    b.push(',');
                }
                first = false;
                b.push_str("{\"id\":");
                push_int(&mut b, r.get(0)?);
                b.push_str(",\"body\":");
                push_json_str(&mut b, r.get_ref(3)?.as_str()?);
                b.push_str(",\"created_at\":");
                push_json_str(&mut b, r.get_ref(4)?.as_str()?);
                b.push_str(",\"user\":{\"id\":");
                push_int(&mut b, r.get(1)?);
                b.push_str(",\"name\":");
                push_json_str(&mut b, r.get_ref(2)?.as_str()?);
                b.push_str("}}");
            }
            b.push(']');
            return Ok(Some(b));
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
        while let Some(r) = rows.next()? {
            let id: i64 = r.get(0)?;
            let at = r.get_ref(4)?.as_str()?;
            b.push_str("<article class=\"message\" id=\"message_");
            push_int(&mut b, id);
            b.push_str("\" data-user-id=\"");
            push_int(&mut b, r.get(1)?);
            b.push_str("\">\n<div class=\"message__meta\"><strong class=\"message__author\">");
            push_html(&mut b, r.get_ref(2)?.as_str()?);
            b.push_str("</strong> <a class=\"message__time\" href=\"/rooms/");
            push_int(&mut b, rid);
            b.push_str("/messages/");
            push_int(&mut b, id);
            b.push_str("\"><time datetime=\"");
            b.push_str(at);
            b.push_str("\">");
            b.push_str(at.get(11..16).unwrap_or(""));
            b.push_str("</time></a></div>\n<div class=\"message__body\">");
            push_html(&mut b, r.get_ref(3)?.as_str()?);
            b.push_str("</div>\n</article>\n");
        }
        b.push_str("</main>\n<form class=\"composer\" action=\"/rooms/");
        push_int(&mut b, rid);
        b.push_str("/messages\" method=\"post\">\n<textarea name=\"message[body]\" placeholder=\"Message ");
        b.push_str(&rn);
        b.push_str("\" rows=\"1\"></textarea>\n<button type=\"submit\">Send</button>\n</form>\n</body>\n</html>\n");
        Ok(Some(b))
    })
}

fn handle(id: &str, json: bool) -> Response {
    let Ok(rid) = id.parse::<i64>() else { return not_found() };
    match render(rid, json) {
        Ok(Some(body)) => reply(if json { "application/json; charset=utf-8" } else { "text/html; charset=utf-8" }, body),
        Ok(None) => not_found(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}

async fn page(Path(id): Path<String>) -> Response {
    handle(&id, false)
}

async fn messages_json(Path(id): Path<String>) -> Response {
    handle(&id, true)
}

#[tokio::main]
async fn main() {
    let port = std::env::var("PORT").unwrap_or_else(|_| "8603".into());
    let app = Router::new()
        .route("/rooms/{id}", get(page))
        .route("/rooms/{id}/messages.json", get(messages_json));
    let listener = tokio::net::TcpListener::bind(format!("127.0.0.1:{port}")).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
