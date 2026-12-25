# The cache store registry (Rails' config.cache_store). The per-process
# memory store is built in (Facet::CACHE, controller/web.rb); shared stores
# subclass Facet::CacheStore and register an instance by name at load time:
#
#   Facet.register_cache_store("sqlite", SqliteCache.new)     # facet/support/cache_store (core)
#   Facet.register_cache_store("redis", RedisCache.new)       # the redis integration
#
#   # config/app.rb
#   Facet.cache_store = :redis
#
# Only apps whose code says `cache_store` compile this file; the others keep
# Facet.cache as the memory store with no dispatch at all.
module Facet
  class CacheStore
    def read(key)
      nil
    end

    def write(key, value, expires_in: nil)
      value
    end

    def fetch(key, expires_in: nil)
      v = read(key)
      Telemetry.cache_event(key.to_s, !v.nil?) if $facet_telemetry # telemetry hook: hit/miss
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

  CACHE_STORES = {} # name -> Facet::CacheStore
  $facet_cache_store = ""

  #: (String, Facet::CacheStore) -> void
  def self.register_cache_store(name, store)
    CACHE_STORES[name.to_s] = store
    nil
  end

  # :memory (per process, the default) or a registered store's name.
  def self.cache_store=(kind)
    k = kind.to_s
    if k == "memory" || k.empty?
      $facet_cache_store = ""
      $facet_cache_sqlite = false
      return
    end
    raise ArgumentError, "cache_store: :#{k} is not compiled in (memory, #{CACHE_STORES.keys.join(", ")})" unless CACHE_STORES.key?(k)
    $facet_cache_store = k
    $facet_cache_sqlite = k == "sqlite" # (the dashboard's label and the sweeper)
  end

  # The store's name: "memory", "sqlite", "redis"...
  def self.cache_store
    $facet_cache_store.empty? ? "memory" : $facet_cache_store
  end

  def self.cache
    s = $facet_cache_store
    return CACHE if s.empty?
    st = CACHE_STORES[s]
    st.nil? ? CACHE : st
  end
end
