// Rust: tokio + tokio-tungstenite, a tokio broadcast channel for the
// stream (payload serialized once, shared by reference). One channel per
// subscription identifier (bench/scale_run.rb gives each room its own);
// PORTS=a-b listens on every port of the range.
use futures_util::{SinkExt, StreamExt};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use serde_json::{json, Value};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc};
use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
use tokio_tungstenite::tungstenite::{Message, Utf8Bytes};

type Topics = Arc<Mutex<HashMap<String, broadcast::Sender<Utf8Bytes>>>>;

fn topic(topics: &Topics, ident: &str) -> broadcast::Sender<Utf8Bytes> {
    let mut t = topics.lock().unwrap();
    t.entry(ident.to_string()).or_insert_with(|| broadcast::channel::<Utf8Bytes>(8192).0).clone()
}

#[tokio::main]
async fn main() {
    let topics: Topics = Arc::new(Mutex::new(HashMap::new()));
    let (mut lo, mut hi) = (7312u16, 7312u16);
    if let Ok(p) = std::env::var("PORTS") {
        let mut it = p.split('-');
        lo = it.next().and_then(|x| x.parse().ok()).unwrap_or(lo);
        hi = it.next().and_then(|x| x.parse().ok()).unwrap_or(lo);
    }
    let mut tasks = vec![];
    for port in lo..=hi {
        let listener = TcpListener::bind(("127.0.0.1", port)).await.unwrap();
        let topics = topics.clone();
        tasks.push(tokio::spawn(async move {
            loop {
                let (sock, _) = match listener.accept().await { Ok(s) => s, Err(_) => continue };
                sock.set_nodelay(true).ok();
                tokio::spawn(conn(sock, topics.clone()));
            }
        }));
    }
    for t in tasks { let _ = t.await; }
}

async fn conn(sock: TcpStream, topics: Topics) {
    let mut tx: Option<broadcast::Sender<Utf8Bytes>> = None;
    let cb = |req: &Request, mut resp: Response| {
        if let Some(p) = req.headers().get("sec-websocket-protocol") {
            if p.to_str().unwrap_or("").contains("actioncable-v1-json") {
                resp.headers_mut().insert("sec-websocket-protocol", "actioncable-v1-json".parse().unwrap());
            }
        }
        Ok(resp)
    };
    let ws = match tokio_tungstenite::accept_hdr_async(sock, cb).await { Ok(w) => w, Err(_) => return };
    let (mut sink, mut stream) = ws.split();
    let (direct_tx, mut direct_rx) = mpsc::unbounded_channel::<Utf8Bytes>();
    let mut sub: Option<broadcast::Receiver<Utf8Bytes>> = None;
    let mut bcast = broadcast::channel::<Utf8Bytes>(1).1; // replaced on subscribe; only polled once subscribed
    if sink.send(Message::text(r#"{"type":"welcome"}"#)).await.is_err() { return; }
    loop {
        tokio::select! {
            m = stream.next() => {
                let m = match m { Some(Ok(m)) => m, _ => return };
                let text = match m.to_text() { Ok(t) => t, Err(_) => continue };
                let v: Value = match serde_json::from_str(text) { Ok(v) => v, Err(_) => continue };
                let ident = v["identifier"].as_str().unwrap_or("").to_string();
                match v["command"].as_str() {
                    Some("subscribe") => {
                        let t = topic(&topics, &ident);
                        bcast = t.subscribe();
                        sub = Some(t.subscribe());
                        tx = Some(t);
                        let out = json!({"identifier": ident, "type": "confirm_subscription"}).to_string();
                        let _ = direct_tx.send(out.into());
                    }
                    Some("message") => {
                        let data: Value = match serde_json::from_str(v["data"].as_str().unwrap_or("")) { Ok(d) => d, Err(_) => continue };
                        let out: Utf8Bytes = json!({"identifier": ident, "message": data}).to_string().into();
                        match data["action"].as_str() {
                            Some("echo") => { let _ = direct_tx.send(out); }
                            Some("broadcast") => { if let Some(t) = &tx { let _ = t.send(out); } }
                            _ => {}
                        }
                    }
                    _ => {}
                }
            }
            Some(d) = direct_rx.recv() => {
                if sink.send(Message::Text(d)).await.is_err() { return; }
            }
            r = bcast.recv(), if sub.is_some() => {
                match r {
                    Ok(b) => { if sink.send(Message::Text(b)).await.is_err() { return; } }
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                    Err(_) => return,
                }
            }
        }
    }
}
