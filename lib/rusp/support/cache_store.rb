# A cache shared by every worker process, in its own SQLite file.
#
#   # config/app.rb
#   Rusp.cache_store = :sqlite          # or :memory (per process, the default)
#
#   Rusp.cache.fetch("stats", expires_in: 60) { expensive }   # any JSON value
#   Rusp.cache.fetch("report", expires_in: 300, race_condition_ttl: 10) { slow }
#   Rusp.cache.fetch(post.cache_key, version: post.cache_version) { ... }
#   Rusp.cache.write("k", { "a" => 1 }, expires_in: 300)
#   Rusp.cache.read("k")      # => {"a" => 1} (or nil)
#   Rusp.cache.read_multi("a", "b") / write_multi(h) / fetch_multi("a", "b") { |k| ... }
#   Rusp.cache.increment("hits")          # atomic across processes
#   Rusp.cache.increment("hits", 5, expires_in: 60)
#   Rusp.cache.decrement("left")
#   Rusp.cache.delete("k") / exist?("k") / clear
#
# The file is the database's with "_cache" before the extension
# (db/production.sqlite3 -> db/production_cache.sqlite3; RUSP_CACHE_PATH
# names another), whatever database the app itself uses. Cache writes so
# never change the app database: they take none of its write lock and
# leave its version (Rusp::DB.version, what cache_page entries are checked
# against) alone. Every worker on the host shares it; several hosts share
# :redis instead.
#
# Values go through JSON, so Hash keys come back as Strings. Expired rows
# are invisible at once and deleted by the job runner (once a minute, five
# minutes after they expired: race_condition_ttl may still serve them).
# Registered as "sqlite" in the cache store registry (rusp/support/cache_stores).
require_relative "cache_stores"

module Rusp
  class SqliteCache < CacheStore
    # @rbs @db: Rusp::SQLite::Database?
    # @rbs @pid: Integer
    # @rbs @path: String

    def initialize
      @db = nil
      @pid = 0
      @path = ""
    end

    #: () -> String
    def path
      return @path unless @path.empty?
      e = ENV["RUSP_CACHE_PATH"].to_s
      unless e.empty?
        @path = e
        return e
      end
      base = DB.kind == 0 ? DB.path : "db/#{ENV["RUSP_ENV"] || "development"}.sqlite3"
      base = "db/cache.sqlite3" if base.start_with?("file:") || base.start_with?(":")
      ext = File.extname(base)
      @path = (ext.empty? ? base : base[0, base.length - ext.length].to_s) + "_cache" + (ext.empty? ? ".sqlite3" : ext)
      @path
    end

    #: (String) -> void
    def path=(p)
      @path = p
      @db = nil
    end

    # This process's connection (a child opens its own after the fork).
    #: () -> Rusp::SQLite::Database
    def db
      c = @db
      return c if c && @pid == Native.rusp_getpid
      p = path
      dir = File.dirname(p)
      Dir.mkdir(dir) if !dir.empty? && dir != "." && !Dir.exist?(dir)
      c = SQLite::Database.new(p, busy_timeout: 5000, foreign_keys: false)
      c.execute("CREATE TABLE IF NOT EXISTS rusp_cache (key TEXT PRIMARY KEY, value TEXT NOT NULL, " \
                "version TEXT NOT NULL DEFAULT '', expires_at INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID")
      @db = c
      @pid = Native.rusp_getpid
      c
    end

    def now_ms
      (Time.now.to_f * 1000).to_i
    end

    #: (untyped) -> Integer
    def expiry(expires_in)
      expires_in.nil? ? 0 : now_ms + (expires_in.to_f * 1000).to_i
    end

    #: (String) -> Array[untyped]?
    def read_entry(key)
      rows = db.execute("SELECT value, version, expires_at FROM rusp_cache WHERE key = ? AND (expires_at = 0 OR expires_at > ?)", [key, now_ms])
      return nil if rows.empty?
      r = rows[0]
      [SqliteCache.decode(r["value"].to_s), r["version"].to_s, r["expires_at"].to_i]
    end

    def write(key, value, expires_in: nil, version: nil)
      db.execute("INSERT INTO rusp_cache (key, value, version, expires_at) VALUES (?, ?, ?, ?) " \
                 "ON CONFLICT(key) DO UPDATE SET value = excluded.value, version = excluded.version, expires_at = excluded.expires_at",
                 [key.to_s, SqliteCache.encode(value), version.nil? ? "" : version.to_s, expiry(expires_in)])
      value
    end

    # As CacheStore#fetch, with race_condition_ttl: when an entry has just
    # expired (less than race_condition_ttl seconds ago), the first process
    # to see it pushes its expiry race_condition_ttl ahead (one UPDATE that
    # only one process can win) and computes the new value; the others keep
    # answering the old one meanwhile, instead of every worker computing it
    # at once.
    def fetch(key, expires_in: nil, version: nil, race_condition_ttl: nil, force: false, skip_nil: false)
      k = key.to_s
      unless force
        rows = db.execute("SELECT value, version, expires_at FROM rusp_cache WHERE key = ?", [k])
        unless rows.empty?
          r = rows[0]
          exp = r["expires_at"].to_i
          now = now_ms
          if version.nil? || r["version"].to_s == version.to_s
            if exp == 0 || exp > now
              Telemetry.cache_event(k, true) if $rusp_telemetry # telemetry hook: hit
              return SqliteCache.decode(r["value"].to_s)
            end
            rttl = race_condition_ttl.nil? ? 0 : (race_condition_ttl.to_f * 1000).to_i
            if rttl > 0 && exp + rttl > now
              c = db
              c.execute("UPDATE rusp_cache SET expires_at = ? WHERE key = ? AND expires_at = ?", [now + rttl, k, exp])
              return SqliteCache.decode(r["value"].to_s) if c.changes == 0 # another process is computing it
            end
          end
        end
      end
      Telemetry.cache_event(k, false) if $rusp_telemetry # telemetry hook: miss
      v = yield
      write(k, v, expires_in: expires_in, version: version) unless v.nil? && skip_nil
      v
    end

    # One query for all the keys (json_each over a JSON array of them).
    #: (Array[String], Array[String], ?bool) -> Hash[String, untyped]
    def read_multi_versioned(keys, versions, check = true)
      out = MemoryCache.value_table
      return out if keys.empty?
      want = Params.table
      keys.each_with_index { |k, i| want[k] = versions[i].to_s }
      rows = db.execute("SELECT key, value, version FROM rusp_cache WHERE key IN (SELECT value FROM json_each(?)) " \
                        "AND (expires_at = 0 OR expires_at > ?)", [JSON.generate(keys), now_ms])
      rows.each do |r|
        k = r["key"].to_s
        next if check && r["version"].to_s != want[k].to_s
        out[k] = SqliteCache.decode(r["value"].to_s)
      end
      out
    end

    def exist?(key, version: nil)
      e = read_entry(key.to_s)
      !e.nil? && (version.nil? || e[1].to_s == version.to_s)
    end

    def delete(key)
      db.execute("DELETE FROM rusp_cache WHERE key = ?", [key.to_s])
      nil
    end

    def clear
      db.execute("DELETE FROM rusp_cache")
      nil
    end

    # Atomic: one UPSERT that also answers the new value (RETURNING), so
    # concurrent processes never see each other's result. An expired
    # counter starts again from `by`; the expiry is set when it is created.
    def increment(key, by = 1, expires_in: nil)
      now = now_ms
      n = by.to_i
      exp = expiry(expires_in)
      rows = db.execute("INSERT INTO rusp_cache (key, value, expires_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET " \
                 "value = CASE WHEN expires_at <> 0 AND expires_at <= ? THEN ? ELSE CAST(value AS INTEGER) + ? END, " \
                 "version = '', expires_at = CASE WHEN expires_at <> 0 AND expires_at <= ? THEN ? ELSE expires_at END RETURNING value",
                 [key.to_s, n.to_s, exp, now, n.to_s, n, now, exp])
      rows.empty? ? n : rows[0]["value"].to_s.to_i
    end

    def decrement(key, by = 1, expires_in: nil)
      increment(key, -by.to_i, expires_in: expires_in)
    end

    def sweep
      db.execute("DELETE FROM rusp_cache WHERE expires_at <> 0 AND expires_at <= ?", [now_ms - 300_000])
    end

    #: () -> String
    def name
      "sqlite"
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

  SQLITE_CACHE = SqliteCache.new
  $rusp_cache_sqlite = ENV["RUSP_CACHE_STORE"] == "sqlite" # config.cache_store = :sqlite (Rusp.cache reads it)
  $rusp_cache_next_ms = 0

  Rusp.register_cache_store("sqlite", SQLITE_CACHE)

  RUNNER_HOOKS << proc {
    now = Native.rusp_now_ms
    if $rusp_cache_sqlite && now >= $rusp_cache_next_ms
      $rusp_cache_next_ms = now + 60_000
      SQLITE_CACHE.sweep
    end
  }
  # (quiet unless the cache is SQLite's: runner_sweeps? decides at boot)
  $rusp_runner_quiet_hooks += 1

  # The SQLite cache's expired entries are swept by the job runner, so a
  # server whose cache is SQLite starts one at boot.
  def self.runner_sweeps?
    $rusp_cache_sqlite == true
  end
end
