# WebSocket benchmark results

Apple M2, 8 cores. Load generator `bench/wsload` (Go, gorilla/websocket) on the same machine, 5s per cell after a 1s warm-up. Action Cable JSON protocol; every server parses the client's data and re-serializes it. Generated 2026-12-23 08:58 UTC; load average { 5.59 7.03 7.86 } at the start, { 5.30 6.74 7.50 } at the end (other work on the machine skews throughput far more than CPU per message).

| Server | Echo msg/s (64 clients) | Echo p99 | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out/s, 1,000 subs | Fan-out p99, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | CPU µs/delivery | RSS idle | RSS with 5,000 sockets | KB per socket | Footprint idle | Footprint with 5,000 sockets |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 117,217 | 1.08025ms | 12.8 | 576,593 | 201,366 | 42.956ms | 1,602,711 | 0.45 | 26.3 MB | 48.1 MB | 4.5 | 17.8 MB | 35.2 MB |
| C (hand-written) | 114,564 | 856.625µs | 13.0 | 584,027 | 429,738 | 38.73ms | 1,612,395 | 0.42 | 1.8 MB | 2.3 MB | 0.1 | 1.3 MB | 2.9 MB |
| Go (gorilla/websocket) | 96,771 | 2.664916ms | 33.1 | 251,115 | 189,524 | 46.715ms | 163,145 | 11.39 | 9.7 MB | 292.0 MB | 57.8 | 3.5 MB | 285.4 MB |
| Rust (tokio-tungstenite) | 98,409 | 1.142917ms | 31.4 | 232,873 | 237,714 | 38.413ms | 145,776 | 11.47 | 2.7 MB | 649.5 MB | 132.5 | 2.0 MB | 649.0 MB |
| Bun (uWebSockets) | 123,081 | 957.333µs | 8.0 | 692,817 | 788,620 | 12.884ms | 1,584,331 | 0.30 | 12.0 MB | 29.5 MB | 3.6 | 4.5 MB | 10.6 MB |
| Node (ws) | 91,307 | 1.368125ms | 11.0 | 209,673 | 204,798 | 49.166ms | 206,731 | 4.76 | 53.1 MB | 108.4 MB | 11.3 | 19.0 MB | 74.7 MB |
| Phoenix (Bandit + PubSub) | 100,045 | 2.348292ms | 40.9 | 215,182 | 180,000 | 46.659ms | 93,087 | 15.87 | 12.5 MB | 193.0 MB | 37.0 | 148.6 MB | 315.8 MB |

Memory columns (RSS, footprint, KB per socket) re-measured 2026-12-24 00:03 UTC with the current build, load average { 22.77 32.88 41.92 } (the other columns are from the run above; RSS sums every process, footprint is macOS phys_footprint, see bench/mem.rb).
