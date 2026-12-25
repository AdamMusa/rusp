# Campfire: Rusp against Rails, Django, Express and Elixir (2026-12-24)

The same Campfire application (Basecamp's ONCE Campfire and its published
ports, plus Rusp's port in `examples/campfire`), on one machine, measured by
`bench/campfire/compare.rb` through `bench/lock.sh`. Method, routes and
validation: [bench/campfire/README.md](../README.md) and
[bench/campfire/ports.md](../ports.md).

* Host: Apple M2 (8 cores), macOS 27.0.1, loopback network, gzip on.
* Each app is sized for 4 cores (`BENCH_CPUS=4`, bench/campfire/apps/common.sh).
* 3 alternating rounds per app, 8 s samples after a 2 s warm-up, 16 and 64
  clients; the tables show medians over valid rounds.
* Every response is validated against the route contracts (route-contract-v1)
  and every acknowledged write is audited; a round with an invalid response
  does not count.
* CPU is the server's process group, user + system, per request. RSS is
  summed over the process group (shared pages counted once per process).
* The load average at the start of the rounds was 7.9 to 19.0 (other work on
  the machine), so absolute numbers carry some noise.
* The read routes use Rusp's response cache (`Rusp::PageCache`), as the
  published ports also cache their read routes.
* `post_message` is not like for like yet: the other ports send Web Push
  notifications on each post, and Rusp's port does not yet.
* The run was taken before the rename to Rusp; the `rusp` rows are the same code.

Raw output of this run: `summary.json` and per-round JSON files written by
compare.rb (not committed).

| app | valid HTTP rounds | startup s | idle RSS MiB |
|---|---:|---:|---:|
| rusp | 3 | 0.12 | 35 |
| rails | 3 | 6.06 | 303 |
| django | 3 | 1.23 | 331 |
| express | 3 | 1.04 | 520 |
| elixir | 3 | 0.84 | 208 |

| app | route | conc | req/s | p50 ms | p99 ms | CPU ms/req | peak RSS MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| rusp | room_show | 16 | 53213.6 | 0.21 | 1.13 | 0.033 | 102 |
| rails | room_show | 16 | 1316.7 | 7.32 | 98.05 | 2.168 | 867 |
| django | room_show | 16 | 1087.2 | 12.96 | 33.18 | 3.484 | 484 |
| express | room_show | 16 | 19360.6 | 0.46 | 5.31 | 0.158 | 1275 |
| elixir | room_show | 16 | 3889.6 | 3.89 | 9.10 | 1.022 | 222 |
| rusp | room_show | 64 | 64371.8 | 0.61 | 4.06 | 0.027 | 103 |
| rails | room_show | 64 | 1636.7 | 23.01 | 172.29 | 2.015 | 923 |
| django | room_show | 64 | 1125.3 | 54.62 | 103.36 | 3.999 | 501 |
| express | room_show | 64 | 24449.8 | 2.01 | 10.95 | 0.140 | 1198 |
| elixir | room_show | 64 | 4101.4 | 14.78 | 29.58 | 1.049 | 219 |
| rusp | messages_page | 16 | 68088.8 | 0.16 | 0.95 | 0.028 | 116 |
| rails | messages_page | 16 | 1538.7 | 7.61 | 58.43 | 2.080 | 943 |
| django | messages_page | 16 | 1239.9 | 12.22 | 24.24 | 3.469 | 497 |
| express | messages_page | 16 | 30474.1 | 0.37 | 3.00 | 0.112 | 1204 |
| elixir | messages_page | 16 | 4323.2 | 3.49 | 8.34 | 0.986 | 220 |
| rusp | messages_page | 64 | 81595.6 | 0.55 | 4.45 | 0.029 | 127 |
| rails | messages_page | 64 | 1858.6 | 21.26 | 134.66 | 2.035 | 950 |
| django | messages_page | 64 | 1202.9 | 51.42 | 87.04 | 3.916 | 502 |
| express | messages_page | 64 | 29126.2 | 1.53 | 8.90 | 0.115 | 1204 |
| elixir | messages_page | 64 | 4133.1 | 14.44 | 33.18 | 0.990 | 184 |
| rusp | sidebar | 16 | 70921.5 | 0.15 | 0.99 | 0.024 | 120 |
| rails | sidebar | 16 | 2101.9 | 6.63 | 23.50 | 1.925 | 974 |
| django | sidebar | 16 | 1231.2 | 11.81 | 32.93 | 3.019 | 485 |
| express | sidebar | 16 | 33942.6 | 0.31 | 3.51 | 0.094 | 1211 |
| elixir | sidebar | 16 | 4021.5 | 3.73 | 8.76 | 0.952 | 107 |
| rusp | sidebar | 64 | 91052.9 | 0.50 | 5.16 | 0.024 | 126 |
| rails | sidebar | 64 | 2208.9 | 22.03 | 111.81 | 1.867 | 863 |
| django | sidebar | 64 | 1093.7 | 54.40 | 106.56 | 3.193 | 474 |
| express | sidebar | 64 | 22614.1 | 1.38 | 25.97 | 0.100 | 1130 |
| elixir | sidebar | 64 | 3940.2 | 15.55 | 29.58 | 1.032 | 81 |
| rusp | search | 16 | 79528.4 | 0.15 | 0.75 | 0.026 | 137 |
| rails | search | 16 | 1945.3 | 7.10 | 28.18 | 2.013 | 864 |
| django | search | 16 | 1317.6 | 11.45 | 27.76 | 3.012 | 469 |
| express | search | 16 | 23237.8 | 0.35 | 8.84 | 0.105 | 1130 |
| elixir | search | 16 | 4077.8 | 3.61 | 7.59 | 1.007 | 80 |
| rusp | search | 64 | 91654.1 | 0.51 | 5.11 | 0.026 | 147 |
| rails | search | 64 | 1750.1 | 24.00 | 140.03 | 2.051 | 832 |
| django | search | 64 | 1456.1 | 42.50 | 79.04 | 3.242 | 474 |
| express | search | 64 | 28175.4 | 1.45 | 16.62 | 0.105 | 1121 |
| elixir | search | 64 | 3955.4 | 14.86 | 29.55 | 0.997 | 84 |
| rusp | avatar | 16 | 81860.7 | 0.16 | 0.71 | 0.032 | 146 |
| rails | avatar | 16 | 14442.0 | 0.62 | 7.06 | 0.146 | 760 |
| django | avatar | 16 | 471.2 | 32.03 | 67.39 | 6.667 | 413 |
| express | avatar | 16 | 79002.6 | 0.15 | 0.86 | 0.034 | 1142 |
| elixir | avatar | 16 | 35304.2 | 0.35 | 1.78 | 0.096 | 82 |
| rusp | avatar | 64 | 88528.5 | 0.54 | 3.56 | 0.030 | 153 |
| rails | avatar | 64 | 16520.1 | 1.42 | 25.63 | 0.141 | 431 |
| django | avatar | 64 | 545.0 | 111.04 | 248.32 | 6.170 | 446 |
| express | avatar | 64 | 83261.0 | 0.57 | 4.24 | 0.032 | 1145 |
| elixir | avatar | 64 | 36075.1 | 0.82 | 9.74 | 0.097 | 84 |
| rusp | static_css | 16 | 106806.0 | 0.14 | 0.39 | 0.014 | 153 |
| rails | static_css | 16 | 23329.5 | 0.39 | 6.00 | 0.127 | 243 |
| django | static_css | 16 | 938.8 | 14.91 | 44.80 | 4.139 | 398 |
| express | static_css | 16 | 82674.7 | 0.16 | 0.74 | 0.033 | 1148 |
| elixir | static_css | 16 | 45102.3 | 0.27 | 1.47 | 0.074 | 84 |
| rusp | static_css | 64 | 109522.0 | 0.47 | 2.22 | 0.014 | 153 |
| rails | static_css | 64 | 22407.8 | 1.47 | 20.70 | 0.127 | 211 |
| django | static_css | 64 | 1069.6 | 57.79 | 125.89 | 4.270 | 417 |
| express | static_css | 64 | 84893.6 | 0.53 | 4.90 | 0.031 | 1153 |
| elixir | static_css | 64 | 43107.4 | 0.78 | 7.69 | 0.080 | 83 |
| rusp | up | 16 | 93838.5 | 0.12 | 0.94 | 0.014 | 153 |
| rails | up | 16 | 2040.3 | 5.60 | 37.95 | 1.577 | 814 |
| django | up | 16 | 1622.8 | 9.36 | 19.10 | 2.859 | 412 |
| express | up | 16 | 39799.2 | 0.27 | 2.33 | 0.086 | 1170 |
| elixir | up | 16 | 4720.1 | 2.40 | 20.29 | 0.517 | 79 |
| rusp | up | 64 | 99460.0 | 0.38 | 5.20 | 0.012 | 154 |
| rails | up | 64 | 2489.3 | 18.94 | 93.95 | 1.412 | 809 |
| django | up | 64 | 1477.2 | 41.06 | 82.05 | 3.027 | 416 |
| express | up | 64 | 41458.1 | 1.10 | 7.80 | 0.084 | 1178 |
| elixir | up | 64 | 4716.0 | 10.32 | 69.89 | 0.518 | 81 |
| rusp | post_message | 16 | 5050.9 | 2.64 | 8.90 | 0.306 | 572 |
| rails | post_message | 16 | 217.3 | 62.59 | 332.29 | 11.813 | 927 |
| django | post_message | 16 | 243.7 | 24.11 | 816.13 | 15.699 | 451 |
| express | post_message | 16 | 1018.0 | 8.44 | 120.77 | 2.087 | 1489 |
| elixir | post_message | 16 | 332.3 | 41.73 | 161.41 | 3.902 | 105 |
| rusp | post_message | 64 | 4468.9 | 13.06 | 31.44 | 0.335 | 582 |
| rails | post_message | 64 | 269.0 | 233.22 | 457.73 | 10.149 | 928 |
| django | post_message | 64 | 231.6 | 33.89 | 3022.85 | 15.817 | 458 |
| express | post_message | 64 | 1049.7 | 41.12 | 303.87 | 2.101 | 1666 |
| elixir | post_message | 64 | 406.4 | 153.60 | 214.02 | 3.670 | 117 |
