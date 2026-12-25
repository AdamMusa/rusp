# Redis for everything that crosses servers (docs/app-services.md, "Redis"):
# REDIS_URL names the server (redis://[user:password@]host:port/db, rediss:// for TLS).
Facet.cache_store = :redis                               # Facet.cache shared by every server
Facet.cable_adapter :redis, channel_prefix: "redis_demo" # broadcasts reach every server's subscribers
Facet.job_queue :redis                                    # the job queue in Redis
Facet.rate_limit_store :redis                             # rate_limit / Facet.throttled? across servers
