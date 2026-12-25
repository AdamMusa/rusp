# The cache store registry (Rusp.cache_store). The per-process
# memory store is built in (Rusp::CACHE, controller/web.rb); shared stores
# subclass Rusp::CacheStore and register an instance by name at load time:
#
#   Rusp.register_cache_store("sqlite", SqliteCache.new)     # rusp/support/cache_store (core)
#   Rusp.register_cache_store("redis", RedisCache.new)       # the redis integration
#
#   # config/app.rb
#   Rusp.cache_store = :redis
#
# Only apps whose code says `cache_store` compile this file; the others keep
# Rusp.cache as the memory store with no dispatch at all.
$rusp_cache_env_read = false

module Rusp
  class CacheStore
    def read(key)
      nil
    end

    def write(key, value, expires_in: nil)
      value
    end

    def fetch(key, expires_in: nil)
      v = read(key)
      Telemetry.cache_event(key.to_s, !v.nil?) if $rusp_telemetry # telemetry hook: hit/miss
      return v unless v.nil?
      write(key, yield, expires_in: expires_in)
    end

    def exist?(key)
      !read(key).nil?
    end

    def delete(key)
      nil
    end

    def clear
      nil
    end

    def increment(key, by = 1, expires_in: nil)
      raise Error, "#{name}: increment is not supported"
    end

    def decrement(key, by = 1, expires_in: nil)
      increment(key, -by.to_i, expires_in: expires_in)
    end

    #: () -> String
    def name
      "cache"
    end
  end

  CACHE_STORES = {} # name -> Rusp::CacheStore
  $rusp_cache_store = ""

  #: (String, Rusp::CacheStore) -> void
  def self.register_cache_store(name, store)
    CACHE_STORES[name.to_s] = store
    nil
  end

  # :memory (per process, the default) or a registered store's name.
  def self.cache_store=(kind)
    k = kind.to_s
    if k == "memory" || k.empty?
      $rusp_cache_store = ""
      $rusp_cache_sqlite = false
      return
    end
    raise ArgumentError, "cache_store: :#{k} is not compiled in (memory, #{CACHE_STORES.keys.join(", ")})" unless CACHE_STORES.key?(k)
    $rusp_cache_store = k
    $rusp_cache_sqlite = k == "sqlite" # (the dashboard's label and the sweeper)
  end

  # The store's name: "memory", "sqlite", "redis"...
  def self.cache_store
    $rusp_cache_store.empty? ? "memory" : $rusp_cache_store
  end

  def self.cache
    s = $rusp_cache_store
    if s.empty? && !$rusp_cache_env_read
      # RUSP_CACHE_STORE (config.cache_store in a config file), once the
      # stores have registered
      $rusp_cache_env_read = true
      e = ENV["RUSP_CACHE_STORE"].to_s
      if !e.empty? && e != "memory" && CACHE_STORES.key?(e)
        Rusp.cache_store = e
        s = e
      end
    end
    return CACHE if s.empty?
    st = CACHE_STORES[s]
    st.nil? ? CACHE : st
  end
end
