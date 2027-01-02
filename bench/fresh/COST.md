# bench/fresh: cost per request (load-independent)

Instructions, cycles and CPU time per operation for the whole server process tree (kernel included), footprint, instructions to the first answer and deploy size. These numbers hold on a busy machine, so wins and losses are decided on them. Throughput and latency come only from the quiet run (RESULTS.md). Lower is better everywhere. Each value is the median of the last 3 rounds (cells with errors left out). Rusp/C above 1 means Rusp costs more. The bar is 1.2x C (1.5x for memory and size), and no non-C rival may be lower than Rusp.

Caveat: per-operation counts still move with how many requests share one wake-up of the server, so a busy machine shifts them somewhat (C's json64 ranged 40-64k over the rounds). Rusp's also move with how many workers the elastic controller has started (one worker: about 80k instructions per JSON request, eight: 100-120k, same binary).

Commit(s) measured: cfcb55d2. 1-minute load average at each server start: 39.59–99.66 (it does not change these counts much).

| Row | Rusp | C | Bun | Go | Node | Phoenix | Rust | Rusp/C | best non-C | |
|---|--:|--:|--:|--:|--:|--:|--:|--:|---|---|
| json64 instructions/op | 68.7k | **40.6k** | 83.5k | 131.3k | 140.2k | 615.0k | 68.4k | 1.69x | Rust 68.4k | LOSS to Rust |
| json64 CPU µs/op | 16.6 | **9.37** | 17.4 | 27.3 | 32.0 | 239.2 | 16.0 | 1.77x | Rust 16.0 | LOSS to Rust |
| json1024 instructions/op | 86.6k | **45.5k** | 71.4k | 145.3k | 75.8k | 1038.2k | 55.8k | 1.90x | Rust 55.8k | LOSS to Rust |
| json1024 CPU µs/op | 20.3 | **10.9** | 15.6 | 33.1 | 22.1 | 333.8 | 16.7 | 1.87x | Bun 15.6 | LOSS to Bun |
| html64 instructions/op | 83.1k | **26.5k** | 80.9k | 144.5k | 96.3k | 848.9k | 77.4k | 3.13x | Rust 77.4k | LOSS to Rust |
| html64 CPU µs/op | 21.0 | **4.66** | 19.8 | 30.6 | 23.4 | 236.7 | 19.1 | 4.51x | Rust 19.1 | LOSS to Rust |
| write_json64 instructions/op | 304.3k | **122.4k** | 179.9k | 352.6k | 339.0k | 1029.2k | 297.3k | 2.49x | Bun 179.9k | LOSS to Bun |
| write_json64 CPU µs/op | 64.9 | **34.4** | 37.5 | 69.8 | 72.3 | 321.7 | 73.1 | 1.88x | Bun 37.5 | LOSS to Bun |
| write_form64 instructions/op | 338.8k | 205.3k | **175.9k** | 318.8k | 298.9k | 1605.6k | 321.9k | 1.65x | Bun 175.9k | LOSS to Bun |
| write_form64 CPU µs/op | 65.1 | 44.5 | **37.2** | 66.3 | 69.1 | 362.3 | 74.1 | 1.46x | Bun 37.2 | LOSS to Bun |
| echo1k instructions/op | **24.7k** | 47.4k | 53.0k | 102.6k | 79.5k | 132.6k | 54.1k | 0.52x | Bun 53.0k | ok |
| echo1k CPU µs/op | **6.64** | 10.9 | 11.7 | 20.8 | 20.5 | 27.2 | 14.2 | 0.61x | Bun 11.7 | ok |
| echo10k instructions/op | **31.3k** | 44.9k | 47.4k | 65.3k | 73.7k | 217.3k | 40.0k | 0.70x | Rust 40.0k | ok |
| echo10k CPU µs/op | **8.44** | 11.8 | 10.2 | 20.8 | 18.3 | 46.7 | 12.9 | 0.72x | Bun 10.2 | ok |
| fanout1k instructions/op | 5197 | 6217 | **4653** | 11.7k | 9150 | 236.8k | 5161 | 0.84x | Bun 4653 | LOSS to Bun |
| fanout1k CPU µs/op | 1.55 | 1.76 | **1.15** | 3.30 | 2.38 | 28.7 | 1.84 | 0.88x | Bun 1.15 | LOSS to Bun |
| fanout10k instructions/op | 4016 | 6817 | 5102 | 17.7k | 12.6k | 174.6k | **3977** | 0.59x | Rust 3977 | LOSS to Rust |
| fanout10k CPU µs/op | **1.17** | 2.26 | 1.22 | 7.72 | 2.96 | 30.1 | 1.36 | 0.52x | Bun 1.22 | ok |
| json64 peak footprint MB | 6.05 | **3.77** | 9.77 | 14.5 | 250.9 | 120.4 | 14.0 | 1.61x | Bun 9.77 | over 1.5x C |
| json1024 peak footprint MB | 6.28 | **4.44** | 8.55 | 57.7 | 275.8 | 194.3 | 52.8 | 1.42x | Bun 8.55 | ok |
| html64 peak footprint MB | 6.24 | **4.44** | 7.84 | 39.9 | 276.4 | 184.7 | 16.7 | 1.40x | Bun 7.84 | ok |
| write_json64 peak footprint MB | 11.7 | **4.02** | 13.4 | 42.2 | 275.4 | 157.9 | 38.0 | 2.92x | Bun 13.4 | over 1.5x C |
| write_form64 peak footprint MB | 11.9 | **4.38** | 10.1 | 42.4 | 256.5 | 156.0 | 40.2 | 2.71x | Bun 10.1 | LOSS to Bun |
| echo1k peak footprint MB | 36.9 | **4.81** | 17.8 | 93.2 | 319.7 | 269.3 | 45.0 | 7.68x | Bun 17.8 | LOSS to Bun |
| echo10k peak footprint MB | 37.7 | **11.2** | 33.9 | 634.8 | 674.5 | 631.0 | 95.1 | 3.37x | Bun 33.9 | LOSS to Bun |
| fanout1k peak footprint MB | 35.7 | **8.28** | 17.4 | 615.2 | 714.5 | 491.3 | 56.7 | 4.32x | Bun 17.4 | LOSS to Bun |
| fanout10k peak footprint MB | 42.2 | **20.9** | 24.0 | 571.0 | 896.6 | 641.8 | 92.9 | 2.02x | Bun 24.0 | LOSS to Bun |
| idle footprint MB | 4.30 | **2.98** | 5.33 | 4.11 | 158.9 | 103.0 | 7.22 | 1.44x | Go 4.11 | LOSS to Go |
| instructions to first answer (M) | **28.4** | 35.7 | 104.1 | 44.9 | 5848.2 | 8370.8 | 41.4 | 0.79x | Rust 41.4 | ok |
| deploy size MB | 7.96 | **1.28** | 132.3 | 7.12 | 135.2 | 30.9 | 3.00 | 6.20x | Rust 3.00 | LOSS to Rust |

## Rows by verdict, then Rusp/C (worst first)

| Row | Rusp/C | Rusp / best non-C | verdict |
|---|--:|--:|---|
| echo1k peak footprint MB | 7.68x | 2.07x | LOSS to Bun |
| deploy size MB | 6.20x | 2.66x | LOSS to Rust |
| html64 CPU µs/op | 4.51x | 1.10x | LOSS to Rust |
| fanout1k peak footprint MB | 4.32x | 2.05x | LOSS to Bun |
| echo10k peak footprint MB | 3.37x | 1.11x | LOSS to Bun |
| html64 instructions/op | 3.13x | 1.07x | LOSS to Rust |
| write_form64 peak footprint MB | 2.71x | 1.18x | LOSS to Bun |
| write_json64 instructions/op | 2.49x | 1.69x | LOSS to Bun |
| fanout10k peak footprint MB | 2.02x | 1.76x | LOSS to Bun |
| json1024 instructions/op | 1.90x | 1.55x | LOSS to Rust |
| write_json64 CPU µs/op | 1.88x | 1.73x | LOSS to Bun |
| json1024 CPU µs/op | 1.87x | 1.30x | LOSS to Bun |
| json64 CPU µs/op | 1.77x | 1.04x | LOSS to Rust |
| json64 instructions/op | 1.69x | 1.00x | LOSS to Rust |
| write_form64 instructions/op | 1.65x | 1.93x | LOSS to Bun |
| write_form64 CPU µs/op | 1.46x | 1.75x | LOSS to Bun |
| idle footprint MB | 1.44x | 1.05x | LOSS to Go |
| fanout1k CPU µs/op | 0.88x | 1.35x | LOSS to Bun |
| fanout1k instructions/op | 0.84x | 1.12x | LOSS to Bun |
| fanout10k instructions/op | 0.59x | 1.01x | LOSS to Rust |
| write_json64 peak footprint MB | 2.92x | 0.88x | over 1.5x C |
| json64 peak footprint MB | 1.61x | 0.62x | over 1.5x C |
| json1024 peak footprint MB | 1.42x | 0.73x | ok |
| html64 peak footprint MB | 1.40x | 0.79x | ok |
| instructions to first answer (M) | 0.79x | 0.69x | ok |
| echo10k CPU µs/op | 0.72x | 0.83x | ok |
| echo10k instructions/op | 0.70x | 0.78x | ok |
| echo1k CPU µs/op | 0.61x | 0.57x | ok |
| echo1k instructions/op | 0.52x | 0.47x | ok |
| fanout10k CPU µs/op | 0.52x | 0.96x | ok |

Servers: SERVERS.md. Rattle is not runnable on this machine (an x86-64 Linux compiler), and Blood waits for approval. Allocations per request are not compared across servers: each runtime has its own allocator (mimalloc, Go's heap, JavaScriptCore, V8, BEAM), so malloc counts would not mean the same thing.
