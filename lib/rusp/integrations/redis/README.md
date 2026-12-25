# rusp-redis: Redis

Rusp's own Redis client: RESP2 and RESP3, AUTH and ACL users, `rediss://`
through Rusp's TLS client, pipelining and reconnects. It also provides
four things that use Redis, each compiled in only when `config/app.rb`
names it:

```ruby
Rusp.cache_store = :redis                          # the cache store "redis"
Rusp.cable_adapter :redis, channel_prefix: "shop"  # the cable adapter "redis" (cross-server pub/sub)
Rusp.job_queue :redis                              # the job queue "redis"
Rusp.rate_limit_store :redis                       # the rate-limit store "redis" (limits across servers)
```

```
REDIS_URL=redis://[user:]password@host:6379/0 (rediss:// for TLS)  REDIS_PROTOCOL=3  REDIS_TIMEOUT  REDIS_CA_FILE
RUSP_CACHE_REDIS_URL / RUSP_CABLE_REDIS_URL / RUSP_JOBS_REDIS_URL / RUSP_RATE_LIMIT_REDIS_URL
```

Each part registers with the core's matching registry. Every Redis call
blocks the calling worker. The details (failure modes, latency, delivery
guarantees) are in
[docs/app-services.md](../../../../docs/app-services.md#redis-cache-broadcasts-jobs-and-rate-limits-across-servers).

Tests:

* `test/redis_feature_test.rb` runs real `redis-server` processes (plain,
  with a password and an ACL user, and TLS), a fake server that sends
  hostile replies, and `test/redis/` (an app) as two app servers sharing one Redis.
* The `resp` target of `test/fuzz/parsers.rb` fuzzes the reply parser.

Files: `redis.rb` (the client), `cache.rb`, `cable.rb`, `jobs.rb`,
`rate_limit.rb`.
