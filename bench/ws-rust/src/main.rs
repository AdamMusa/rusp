// Rust: tokio + tokio-tungstenite, a tokio broadcast channel for the
// stream (payload serialized once, shared by reference).
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc};
use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
use tokio_tungstenite::tungstenite::{Message, Utf8Bytes};

#[tokio::main]
async fn main() {
    let (tx, _) = broadcast::channel::<Utf8Bytes>(8192);
    let listener = TcpListener::bind("127.0.0.1:7312").await.unwrap();
    loop {
        let (sock, _) = listener.accept().await.unwrap();
        sock.set_nodelay(true).ok();
        tokio::spawn(conn(sock, tx.clone()));
    }
}

async fn conn(sock: TcpStream, tx: broadcast::Sender<Utf8Bytes>) {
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
    let mut bcast = tx.subscribe(); // replaced on subscribe; only polled once subscribed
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
                        bcast = tx.subscribe();
                        sub = Some(tx.subscribe());
                        let out = json!({"identifier": ident, "type": "confirm_subscription"}).to_string();
                        let _ = direct_tx.send(out.into());
                    }
                    Some("message") => {
                        let data: Value = match serde_json::from_str(v["data"].as_str().unwrap_or("")) { Ok(d) => d, Err(_) => continue };
                        let out: Utf8Bytes = json!({"identifier": ident, "message": data}).to_string().into();
                        match data["action"].as_str() {
                            Some("echo") => { let _ = direct_tx.send(out); }
                            Some("broadcast") => { let _ = tx.send(out); }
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
