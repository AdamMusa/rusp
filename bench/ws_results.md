# WebSocket benchmark results

Apple M2, 8 cores. Load generator `bench/wsload` (Go, gorilla/websocket) on the same machine, 5s per cell after a 1s warm-up. Action Cable JSON protocol; every server parses the client's data and re-serializes it. Generated 2026-12-23 04:17 UTC; load average { 12.98 13.77 13.52 } at the start, { 7.27 11.15 12.47 } at the end (other work on the machine skews throughput far more than CPU per message).

| Server | Echo msg/s (64 clients) | Echo p99 | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out/s, 1,000 subs | Fan-out p99, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | CPU µs/delivery | RSS idle | RSS with 5,000 sockets | KB per socket |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 118,919 | 2.156834ms | 12.1 | 627,836 | 653,205 | 30.803ms | 1,463,550 | 0.48 | 27.0 MB | 46.9 MB | 4.1 |
| C (hand-written) | 124,819 | 1.160958ms | 10.3 | 615,210 | 494,923 | 38.362ms | 1,491,592 | 0.42 | 1.8 MB | 2.9 MB | 0.2 |
| Go (gorilla/websocket) | 112,311 | 5.618833ms | 24.8 | 326,562 | 216,986 | 43.249ms | 123,852 | 13.93 | 9.7 MB | 292.5 MB | 57.9 |
| Rust (tokio-tungstenite) | 106,962 | 1.433084ms | 26.3 | 296,176 | 314,238 | 30.469ms | 191,779 | 9.71 | 2.7 MB | 649.6 MB | 132.5 |
| Bun (uWebSockets) | 125,895 | 965.584µs | 7.8 | 689,659 | 760,993 | 12.821ms | 1,503,505 | 0.29 | 12.2 MB | 29.4 MB | 3.5 |
| Node (ws) | 91,798 | 1.359584ms | 11.0 | 214,288 | 212,680 | 43.866ms | 214,905 | 4.66 | 53.1 MB | 108.1 MB | 11.3 |
