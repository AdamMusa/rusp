# WebSocket benchmark results

Apple M2, 8 cores. Load generator `bench/wsload` (Go, gorilla/websocket) on the same machine, 5s per cell after a 1s warm-up. Action Cable JSON protocol; every server parses the client's data and re-serializes it. Generated 2026-12-22 16:28 UTC.

| Server | Echo msg/s (64 clients) | Echo p99 | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out/s, 1,000 subs | Fan-out p99, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | CPU µs/delivery | RSS idle | RSS with 5,000 sockets | KB per socket |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 113,337 | 2.9005ms | 17.5 | 585,989 | 606,592 | 17.211ms | 1,312,665 | 0.59 | 24.7 MB | 87.4 MB | 12.8 |
| Go (gorilla/websocket) | 108,179 | 5.904458ms | 24.8 | 290,728 | 258,192 | 40.586ms | 171,083 | 10.12 | 9.7 MB | 285.0 MB | 56.4 |
| Rust (tokio-tungstenite) | 98,826 | 1.69825ms | 24.8 | 298,840 | 310,294 | 28.317ms | 246,906 | 8.15 | 2.7 MB | 649.4 MB | 132.4 |
| Bun (uWebSockets) | 105,547 | 1.427583ms | 9.0 | 607,422 | 643,339 | 16.199ms | 656,030 | 1.26 | 21.7 MB | 31.4 MB | 2.0 |
| Node (ws) | 70,120 | 1.8295ms | 13.1 | 189,584 | 175,813 | 57.541ms | 171,889 | 5.41 | 53.0 MB | 99.6 MB | 9.5 |
