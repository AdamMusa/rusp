# Lightweight processes

Medians of 3 runs (`bench/procs_run.rb`), Apple M2, macOS 27, every build lane held for each batch: the rivals on 2027-01-01 (19:07 UTC), Rusp on 2027-01-02 (Rusp::Actor monitor and link rerun after the one-slot link entry; Rusp.spawn (before) is a build of the branch point, a78cce59). Spinel 49eda357. Instructions are what `/usr/bin/time -l` counts for the whole run; per operation, net of the same program with one unit. Memory per parked unit is the RSS growth divided by the units (each waits for one message; the programs also hold one handle per unit).

### Memory per parked unit (bytes)

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| spawn 10k | 183.5 | 1415.6 | 1410.7 | 45.9 | 301.5 | 2601.8 | 2364.2 | 806.1 | 1153.4 |
| spawn 100k | 149.1 | 1275.7 | 1274.7 | 48 | 326.4 | 2773.3 | 2843.6 | 567.9 | 1311.4 |
| spawn 1M | 124.7 | 1265.7 | 1265.7 | 48.2 | 329 | 2239.2 | 884.4 | 461.8 | 622.3 |
| monitor 100k | 277.4 | - | - | 48 | 334.6 | 2765.9 | 2902.3 | - | - |
| link 100k | 323.1 | - | - | 48.2 | 334.6 | 2764.3 | 2935 | - | - |

### Instructions per operation

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| spawn 10k | 2686.1 | 4355.2 | 4161.2 | 519.7 | 3683.4 | 19.0k | 25.5k | 12.5k | 10.1k |
| spawn 100k | 2857 | 4378 | 4191.5 | 419.3 | 3786.5 | 16.2k | 26.1k | 8028 | 15.9k |
| spawn 1M | 2807.9 | 4710.8 | 4793.2 | 434 | 3845 | 19.0k | 29.1k | 6124.4 | 15.3k |
| spawn+exit 100k | 2057 | 2194 | 2167.9 | 388.7 | 2345.4 | 2249.8 | 15.2k | 2513.7 | 5480.8 |
| ping-pong 1M | 793.7 | 1544 | 1536.2 | 54 | 2943.2 | 3496.9 | 5687.2 | 3036.2 | 1768.3 |
| ring 1000 x 1M | 513.8 | 1451.2 | 1447.5 | 25 | 1501.4 | 1794.2 | 3061.6 | 1596.5 | 864 |
| monitor 100k | 5274.5 | - | - | 459.7 | 256.2k | 20.3k | 25.4k | - | - |
| link 100k | 6154.4 | - | - | 408.2 | 256.1k | 22.3k | 28.9k | - | - |

### Instructions, whole run

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| spawn 10k | 46.3M | 63.0M | 60.3M | 20.8M | 62.7M | 223.9M | 2.74G | 299.8M | 660.0M |
| spawn 100k | 305.1M | 457.3M | 437.9M | 57.5M | 404.6M | 1.65G | 5.10G | 977.7M | 2.15G |
| spawn 1M | 2.83G | 4.73G | 4.81G | 449.6M | 3.87G | 19.04G | 31.62G | 6.30G | 15.89G |
| spawn+exit 100k | 223.6M | 237.2M | 233.9M | 51.7M | 253.7M | 243.9M | 3.90G | 375.2M | 1.07G |
| ping-pong 1M | 811.6M | 1.56G | 1.55G | 66.9M | 2.96G | 3.52G | 8.03G | 3.16G | 2.29G |
| ring 1000 x 1M | 532.5M | 1.48G | 1.47G | 38.2M | 1.53G | 1.82G | 5.50G | 1.76G | 1.41G |
| monitor 100k | 554.3M | - | - | 60.7M | 25.90G | 2.06G | 5.06G | - | - |
| link 100k | 641.1M | - | - | 58.2M | 25.89G | 2.27G | 5.33G | - | - |

### Spawn, ns per unit (wall clock: noisy under load)

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| spawn 10k | 48.1 | 305.9 | 243.3 | 15.4 | 150.9 | 548.5 | 712.3 | 139 | 483.6 |
| spawn 100k | 53.1 | 258.1 | 238.3 | 15.4 | 154.4 | 616.6 | 1132 | 213.2 | 513.9 |
| spawn 1M | 55 | 276.5 | 388.7 | 19.1 | 168.4 | 1013.3 | 1009.2 | 167.4 | 375.2 |
| monitor 100k | 96.3 | - | - | 15.4 | 164.5 | 710.7 | 1691 | - | - |
| link 100k | 122.5 | - | - | 15.5 | 156.3 | 765.2 | 1241.2 | - | - |

### ns per operation (wall clock: noisy under load)

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| spawn+exit 100k | 125.5 | 207.6 | 183.4 | 21.2 | 223 | 119.6 | 633.6 | 116.1 | 260.2 |

### ns per round trip / hop / exit seen (wall clock)

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| ping-pong 1M | 35 | 105.9 | 105.3 | 5.5 | 185.6 | 288.4 | 459.6 | 166.9 | 97.4 |

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| ring 1000 x 1M | 23.3 | 135.4 | 138.7 | 2.9 | 97.4 | 136.1 | 255.4 | 94.3 | 52.3 |

| Case | Rusp::Actor | Rusp.spawn | Rusp.spawn (before) | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| monitor 100k | 286 | - | - | 15 | 3442.3 | 522.4 | 1178.1 | - | - |
| link 100k | 318.4 | - | - | 13 | 3356.5 | 484.4 | 808.4 | - | - |
