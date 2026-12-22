# WebSocket benchmark results

Apple M2, 8 cores. Load generator `bench/wsload` (Go, gorilla/websocket) on the same machine, 5s per cell after a 1s warm-up. Action Cable JSON protocol; every server parses the client's data and re-serializes it. Generated 2026-12-22 22:55 UTC; load average { 26.61 40.42 45.62 } at the start, { 19.05 31.21 40.18 } at the end (other work on the machine skews throughput far more than CPU per message).

| Server | Echo msg/s (64 clients) | Echo p99 | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out/s, 1,000 subs | Fan-out p99, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | CPU µs/delivery | RSS idle | RSS with 5,000 sockets | KB per socket |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 88,638 | 2.527ms | 13.7 | 504,018 | 555,546 | 19.618ms | 985,527 | 0.67 | 33.8 MB | 58.9 MB | 5.1 |
| C (hand-written) | 66,846 | 24.466709ms | 11.3 | 342,720 | 402,916 | 44.138ms | 620,306 | 0.51 | 1.8 MB | 3.4 MB | 0.3 |
| Go (gorilla/websocket) | 90,697 | 9.870625ms | 25.6 | 237,277 | 250,012 | 51.482ms | 140,946 | 9.67 | 9.6 MB | 285.9 MB | 56.6 |
| Rust (tokio-tungstenite) | 60,041 | 10.522209ms | 20.2 | 168,203 | 181,309 | 83.694ms | 275,088 | 5.58 | 2.8 MB | 649.5 MB | 132.5 |
| Bun (uWebSockets) | 76,065 | 2.414167ms | 11.9 | 462,742 | 517,583 | 22.1ms | 957,330 | 0.37 | 12.2 MB | 29.5 MB | 3.5 |
| Node (ws) | 27,531 | 24.898958ms | 19.7 | 65,909 | 110,335 | 92.625ms | 115,048 | 8.01 | 53.0 MB | 108.0 MB | 11.2 |
