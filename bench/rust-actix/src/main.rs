use actix_web::{get, web, App, HttpResponse, HttpServer};
use serde_json::json;

#[get("/")]
async fn hello() -> HttpResponse {
    HttpResponse::Ok().content_type("text/plain").body("Hello, World!")
}

#[get("/json")]
async fn js() -> HttpResponse {
    HttpResponse::Ok().json(json!({"message": "Hello, World!"}))
}

#[get("/users/{id}")]
async fn user(id: web::Path<String>) -> HttpResponse {
    let id = id.into_inner();
    HttpResponse::Ok().json(json!({"id": id, "name": format!("User {}", id)}))
}

#[actix_web::main]
async fn main() -> std::io::Result<()> {
    // PORTS=a-b (bench/scale_run.rb) binds every port of the range.
    let (mut lo, mut hi) = (3004u16, 3004u16);
    if let Ok(p) = std::env::var("PORTS") {
        let mut it = p.split('-');
        lo = it.next().and_then(|x| x.parse().ok()).unwrap_or(lo);
        hi = it.next().and_then(|x| x.parse().ok()).unwrap_or(lo);
    }
    let mut s = HttpServer::new(|| App::new().service(hello).service(js).service(user));
    for port in lo..=hi {
        s = s.bind(("127.0.0.1", port))?;
    }
    s.run().await
}
