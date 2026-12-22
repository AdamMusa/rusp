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
    HttpServer::new(|| App::new().service(hello).service(js).service(user))
        .bind(("127.0.0.1", 3004))?
        .run()
        .await
}
