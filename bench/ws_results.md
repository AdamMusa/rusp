# WebSocket benchmark results

Apple M2, 8 cores. Load generator `bench/wsload` (Go, gorilla/websocket) on the same machine, 5s per cell after a 1s warm-up. Action Cable JSON protocol; every server parses the client's data and re-serializes it. Generated 2026-12-23 00:18 UTC; load average { 17.73 22.54 29.12 } at the start, { 14.19 19.24 25.96 } at the end (other work on the machine skews throughput far more than CPU per message).

| Server | Echo msg/s (64 clients) | Echo p99 | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out/s, 1,000 subs | Fan-out p99, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | CPU µs/delivery | RSS idle | RSS with 5,000 sockets | KB per socket |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 102,178 | 3.307667ms | 16.6 | 551,474 | 596,084 | 17.675ms | 1,229,372 | 0.53 | 27.1 MB | 48.6 MB | 4.4 |
| C (hand-written) | 103,351 | 2.610583ms | 14.5 | 531,525 | 587,467 | 17.722ms | 1,071,125 | 0.61 | 1.7 MB | 3.0 MB | 0.3 |
| Go (gorilla/websocket) | 76,746 | 14.694167ms | 25.4 | 273,299 | 270,773 | 46.089ms | 184,466 | 8.12 | 9.7 MB | 283.5 MB | 56.1 |
| Rust (tokio-tungstenite) | 88,028 | 1.937125ms | 27.2 | 261,385 | 292,425 | 29.935ms | 296,767 | 7.56 | 2.7 MB | 649.5 MB | 132.5 |
| Bun (uWebSockets) | 64,271 | 6.427708ms | 11.2 | 390,972 | 551,390 | 19.514ms | 1,112,901 | 0.35 | 12.2 MB | 29.4 MB | 3.5 |
| Node (ws) | 59,938 | 2.584792ms | 14.7 | 157,966 | 157,229 | 69.072ms | 159,781 | 5.71 | 53.0 MB | 105.7 MB | 10.8 |
