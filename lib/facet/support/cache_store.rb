# A cache shared by every worker process, in SQLite (Rails' Solid Cache).
#
#   # config/app.rb
#   Facet.cache_store = :sqlite          # or :memory (per process, the default)
#
#   Facet.cache.fetch("stats", expires_in: 60) { expensive }   # any JSON value
#   Facet.cache.write("k", { "a" => 1 }, expires_in: 300)
#   Facet.cache.read("k")      # => {"a" => 1} (or nil)
#   Facet.cache.increment("hits")          # atomic across processes
#   Facet.cache.increment("hits", 5, expires_in: 60)
#   Facet.cache.decrement("left")
#   Facet.cache.delete("k") / exist?("k") / clear
#
# Values go through JSON, so Hash keys come back as Strings. Expired rows
# are invisible at once and deleted by the job runner (once a minute).
module Facet
  class SqliteCache
    def initialize
      @ready = false
    end

    def setup
      return if @ready
      DB.execute("CREATE TABLE IF NOT EXISTS facet_cache (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires_at INTEGER NOT NULL DEFAULT 0)")
      @ready = true
    end

    def now_ms
      (Time.now.to_f * 1000).to_i
    end

    #: (untyped) -> Integer
    def expiry(expires_in)
      expires_in.nil? ? 0 : now_ms + (expires_in.to_f * 1000).to_i
    end

    def read(key)
      setup
      rows = DB.execute("SELECT value FROM facet_cache WHERE key = ? AND (expires_at = 0 OR expires_at > ?)", [key.to_s, now_ms])
      return nil if rows.empty?
      SqliteCache.decode(rows[0]["value"].to_s)
    end

    def exist?(key)
      setup
      !DB.execute("SELECT 1 AS x FROM facet_cache WHERE key = ? AND (expires_at = 0 OR expires_at > ?)", [key.to_s, now_ms]).empty?
    end

    def write(key, value, expires_in: nil)
      setup
      DB.execute("INSERT INTO facet_cache (key, value, expires_at) VALUES (?, ?, ?) " \
                 "ON CONFLICT(key) DO UPDATE SET value = excluded.value, expires_at = excluded.expires_at",
                 [key.to_s, SqliteCache.encode(value), expiry(expires_in)])
      value
    end

    def fetch(key, expires_in: nil)
      v = read(key)
      Telemetry.cache_event(key.to_s, !v.nil?) if $facet_telemetry # telemetry hook: hit/miss
      return v unless v.nil?
      write(key, yield, expires_in: expires_in)
    end

    def delete(key)
      setup
      DB.execute("DELETE FROM facet_cache WHERE key = ?", [key.to_s])
      nil
    end

    def clear
      setup
      DB.execute("DELETE FROM facet_cache")
      nil
    end

    # Atomic: one UPSERT that also answers the new value (RETURNING), so
    # concurrent processes never see each other's result. An expired
    # counter starts again from `by`; the expiry is set when it is created.
    def increment(key, by = 1, expires_in: nil)
      setup
      now = now_ms
      n = by.to_i
      k = key.to_s
      return increment_locked(k, n, now, expiry(expires_in)) if DB.kind == 2
      rows = DB.execute("INSERT INTO facet_cache (key, value, expires_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET " \
                 "value = CASE WHEN expires_at <> 0 AND expires_at <= ? THEN ? ELSE CAST(value AS INTEGER) + ? END, " \
                 "expires_at = CASE WHEN expires_at <> 0 AND expires_at <= ? THEN ? ELSE expires_at END RETURNING value",
                 [k, n.to_s, expiry(expires_in), now, n.to_s, n, now, expiry(expires_in)])
      rows.empty? ? n : rows[0]["value"].to_s.to_i
    end

    # MySQL has no RETURNING: the row is read and written under its lock.
    #: (String, Integer, Integer, Integer) -> Integer
    def increment_locked(k, n, now, exp)
      v = n
      DB.transaction do
        DB.execute("INSERT IGNORE INTO facet_cache (key, value, expires_at) VALUES (?, '0', ?)", [k, exp])
        row = DB.execute("SELECT value, expires_at FROM facet_cache WHERE key = ? FOR UPDATE", [k])[0]
        at = row["expires_at"].to_i
        expired = at != 0 && at <= now
        v = (expired ? 0 : row["value"].to_s.to_i) + n
        DB.execute("UPDATE facet_cache SET value = ?, expires_at = ? WHERE key = ?", [v.to_s, expired ? exp : at, k])
      end
      v
    end

    def decrement(key, by = 1, expires_in: nil)
      increment(key, -by.to_i, expires_in: expires_in)
    end

    def sweep
      setup
      DB.execute("DELETE FROM facet_cache WHERE expires_at <> 0 AND expires_at <= ?", [now_ms])
    end

    # A value as JSON text without the array wrapper (so counters are
    # plain numbers that SQL can add to).
    def self.encode(value)
      s = JSON.generate([value])
      s[1, s.length - 2].to_s
    end

    def self.decode(text)
      JSON.parse("[" + text + "]")[0]
    rescue JSON::ParserError
      nil
    end
  end

  # The per-process cache learns the counter API too, so code written for
  # either store runs on both.
  class MemoryCache
    def increment(key, by = 1, expires_in: nil)
      Facet.synchronize do
        k = key.to_s
        v = read(k)
        n = (v.nil? ? 0 : v.to_s.to_i) + by.to_i
        if v.nil?
          write(k, n, expires_in: expires_in)
        else
          @data[k] = n # keeps its expiry
        end
        n
      end
    end

    # MySQL has no RETURNING: the row is read and written under its lock.
    #: (String, Integer, Integer, Integer) -> Integer
    def increment_locked(k, n, now, exp)
      v = n
      DB.transaction do
        DB.execute("INSERT IGNORE INTO facet_cache (key, value, expires_at) VALUES (?, '0', ?)", [k, exp])
        row = DB.execute("SELECT value, expires_at FROM facet_cache WHERE key = ? FOR UPDATE", [k])[0]
        at = row["expires_at"].to_i
        expired = at != 0 && at <= now
        v = (expired ? 0 : row["value"].to_s.to_i) + n
        DB.execute("UPDATE facet_cache SET value = ?, expires_at = ? WHERE key = ?", [v.to_s, expired ? exp : at, k])
      end
      v
    end

    def decrement(key, by = 1, expires_in: nil)
      increment(key, -by.to_i, expires_in: expires_in)
    end

    def exist?(key)
      !read(key).nil?
    end
  end

  SQLITE_CACHE = SqliteCache.new
  $facet_cache_sqlite = ENV["FACET_CACHE_STORE"] == "sqlite" # config.cache_store = :sqlite
  $facet_cache_next_ms = 0

  # :sqlite (shared by all processes) or :memory (per process).
  def self.cache_store=(kind)
    $facet_cache_sqlite = kind.to_s == "sqlite"
  end

  def self.cache_store
    $facet_cache_sqlite ? :sqlite : :memory
  end

  def self.cache
    $facet_cache_sqlite ? SQLITE_CACHE : CACHE
  end

  RUNNER_HOOKS << proc {
    now = Native.facet_now_ms
    if $facet_cache_sqlite && now >= $facet_cache_next_ms
      $facet_cache_next_ms = now + 60_000
      SQLITE_CACHE.sweep
    end
  }
end
