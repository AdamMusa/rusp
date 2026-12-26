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
  # A shared store: subclasses answer read_entry / write / delete / clear
  # (and increment); fetch, the *_multi methods and versions are built on
  # them here, and a store may answer them more directly.
  class CacheStore
    # [value, version, expires_at_ms] of a live entry, or nil.
    #: (String) -> Array[untyped]?
    def read_entry(key)
      nil
    end

    def read(key, version: nil)
      e = read_entry(key.to_s)
      return nil if e.nil?
      return nil if !version.nil? && e[1].to_s != version.to_s
      e[0]
    end

    def write(key, value, expires_in: nil, version: nil)
      value
    end

    # The value for key (and version), or the block's, kept for next time
    # (nil too, unless skip_nil: true); force: true always runs the block.
    # race_condition_ttl: is a store's own (SqliteCache, RedisCache); the
    # base ignores it.
    def fetch(key, expires_in: nil, version: nil, race_condition_ttl: nil, force: false, skip_nil: false)
      k = key.to_s
      unless force
        e = read_entry(k)
        if e && (version.nil? || e[1].to_s == version.to_s)
          Telemetry.cache_event(k, true) if $rusp_telemetry # telemetry hook: hit
          return e[0]
        end
      end
      Telemetry.cache_event(k, false) if $rusp_telemetry # telemetry hook: miss
      v = yield
      write(k, v, expires_in: expires_in, version: version) unless v.nil? && skip_nil
      v
    end

    # A miss filled by the caller (fragment caching): a plain write here.
    #: (String) -> Integer
    def fill_mark(key)
      0
    end

    def fill(key, value, mark, expires_in: nil, version: nil)
      write(key, value, expires_in: expires_in, version: version)
    end

    def exist?(key, version: nil)
      e = read_entry(key.to_s)
      !e.nil? && (version.nil? || e[1].to_s == version.to_s)
    end

    #: (*untyped) -> Hash[String, untyped]
    def read_multi(*keys)
      list = keys.map { |k| k.to_s }
      read_multi_versioned(list, list.map { |_k| "" }, false)
    end

    # The keys found (with the version given for each, when check), with
    # their values.
    #: (Array[String], Array[String], ?bool) -> Hash[String, untyped]
    def read_multi_versioned(keys, versions, check = true)
      out = MemoryCache.value_table
      i = 0
      while i < keys.size
        e = read_entry(keys[i])
        out[keys[i]] = e[0] if e && (!check || e[1].to_s == versions[i])
        i += 1
      end
      out
    end

    def write_multi(hash, expires_in: nil, version: nil)
      hash.each { |k, v| write(k, v, expires_in: expires_in, version: version) }
      nil
    end

    #: (*untyped) { (String) -> untyped } -> Hash[String, untyped]
    def fetch_multi(*keys, expires_in: nil, version: nil)
      list = keys.map { |k| k.to_s }
      hits = read_multi_versioned(list, list.map { |_k| version.nil? ? "" : version.to_s }, !version.nil?)
      out = MemoryCache.value_table
      list.each do |k|
        if hits.key?(k)
          out[k] = hits[k]
        else
          v = yield(k)
          write(k, v, expires_in: expires_in, version: version)
          out[k] = v
        end
      end
      out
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
