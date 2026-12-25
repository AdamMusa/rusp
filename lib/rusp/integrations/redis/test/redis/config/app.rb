# Redis for everything that crosses servers (docs/app-services.md, "Redis"):
# REDIS_URL names the server (redis://[user:password@]host:port/db, rediss:// for TLS).
Rusp.cache_store = :redis                               # Rusp.cache shared by every server
Rusp.cable_adapter :redis, channel_prefix: "redis_demo" # broadcasts reach every server's subscribers
Rusp.job_queue :redis                                    # the job queue in Redis
Rusp.rate_limit_store :redis                             # rate_limit / Rusp.throttled? across servers
