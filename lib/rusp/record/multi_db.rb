# Several databases: primaries, replicas and shards.
#
#   # config/database.yml
#   production:
#     primary:
#       adapter: sqlite3
#       database: storage/production.sqlite3
#     primary_replica:
#       adapter: sqlite3
#       database: storage/replica.sqlite3
#       replica: true
#     animals:
#       adapter: postgresql
#       url: <%= ENV["ANIMALS_DATABASE_URL"] %>
#       migrations_paths: db/animals_migrate
#
#   class ApplicationRecord < ActiveRecord::Base
#     primary_abstract_class
#     connects_to database: { writing: :primary, reading: :primary_replica }
#   end
#
#   class AnimalsRecord < ApplicationRecord
#     self.abstract_class = true
#     connects_to database: { writing: :animals }
#   end
#
#   class Dog < AnimalsRecord; end                  # its queries go to animals
#
#   ActiveRecord::Base.connected_to(role: :reading) { Post.count }   # the replica
#   Rusp.connected_to(database: :animals) { Rusp::DB.execute("...") }
#
# How: the DB module's connection state (the SQLite handle or the
# server connection, the transaction depth, the after_commit queue, the
# configuration) is one slot per database entry. Every statement names its
# table, and the table's model names its database (connects_to, inherited),
# so DB.execute / query / value switch to that database's slot before
# running: no model code changes, and a statement that names no model's
# table (raw SQL, the framework's own tables) goes to the primary. Inside
# `connected_to(role: :reading)` reads go to the database's replica and a
# write raises Rusp::ReadOnlyError; `connected_to(database:)` pins every
# statement to one database (migrations of a named database run so).
# Transactions belong to one database: `Dog.transaction`
# begins on animals, and a Post saved inside it is not part of it.
#
# Migrations: db/<name>_migrate (or the entry's migrations_paths), each
# database with its own schema_migrations; db:migrate migrates every
# database, db:migrate:NAME / db:rollback:NAME / db:migrate:status:NAME one.
#
# rusp build compiles this file only into apps whose database.yml names
# more than one database.
module Rusp
  # ActiveRecord::ReadOnlyError
  class ReadOnlyError < Error; end

  # One database entry's connection state while another one is current.
  class DatabaseSlot
    attr_reader :name #: String
    attr_reader :replica #: bool
    attr_accessor :conn #: Rusp::SQLite::Database?
    attr_accessor :pid #: Integer
    attr_accessor :path #: String
    attr_accessor :depth #: Integer
    attr_accessor :commit_records
    attr_accessor :commit_kinds
    attr_accessor :readonly #: bool
    attr_accessor :kind #: Integer
    attr_accessor :config #: Rusp::DBConfig?
    attr_accessor :remote #: Rusp::RemoteDB?
    attr_accessor :remote_pid #: Integer
    attr_accessor :remote_used #: Integer
    attr_accessor :migrations_path #: String

    #: (String, bool) -> void
    def initialize(name, replica)
      @name = name
      @replica = replica
      @conn = nil
      @pid = 0
      @path = ""
      @depth = 0
      @commit_records = []
      @commit_kinds = []
      @readonly = replica
      @kind = -1
      @config = nil
      @remote = nil
      @remote_pid = 0
      @remote_used = 0
      @migrations_path = ""
    end
  end

  # connects_to declarations: class name -> [writing, reading].
  CONNECTS_TO = {}
  # connects_to shards: the default shard's writing database -> { shard -> [writing, reading] }.
  SHARDS = { "" => { "" => ["", ""] } }
  SHARDS.delete("")
  NAMED_MIGRATIONS = []

  # A migration of a named database (rusp build writes these calls for
  # db/<name>_migrate).
  def self.named_migration(database, m)
    m.rusp_database = database.to_s
    NAMED_MIGRATIONS << m
    nil
  end

  class Migration
    def rusp_database=(v)
      @rusp_database = v
    end

    def rusp_database
      d = @rusp_database
      d.nil? ? "primary" : d
    end
  end

  module DB
    @@slots = [DatabaseSlot.new("primary", false)]
    @@slot = 0
    @@slot_names = { "primary" => 0 }
    @@replica_of = { "" => "" } # writing name -> its replica entry
    @@replica_of.delete("")
    @@table_dbs = { "" => "" } # table -> database (models with connects_to)
    @@table_dbs.delete("")
    @@routes_ready = false
    @@reading = false
    @@prevent_writes = false
    @@forced = ""
    @@tx_routed = false
    @@wrote = false
    @@shard = "" # connected_to(shard:): "" is each database's default shard

    # The slots, from config/database.yml (compiled) for this environment.
    def self.setup_slots
      return if @@slots.size > 1 || @@routes_ready
      env = ENV["RUSP_ENV"] || "development"
      DB.compiled_database_names(env).each do |n|
        replica = DB.compiled_database_option(env, n, "replica") == "true"
        s = DatabaseSlot.new(n, replica)
        c = DB.compiled_named_config(env, n)
        up = n.upcase
        url = ENV[up + "_DATABASE_URL"].to_s
        DBConfig.merge_url(c, url) unless url.empty?
        s.config = c
        s.kind = c.kind
        p = ENV[up + "_DATABASE_PATH"].to_s
        p = c.database if p.empty?
        p = "db/#{n}_#{env}.sqlite3" if p.empty?
        s.path = p
        mp = DB.compiled_database_option(env, n, "migrations_paths")
        s.migrations_path = mp.empty? ? "db/#{n}_migrate" : mp
        @@slot_names[n] = @@slots.size
        @@slots << s
      end
      # A replica entry named "<db>_replica" serves "<db>" unless connects_to says otherwise.
      @@slots.each { |s| @@replica_of[s.name.delete_suffix("_replica")] = s.name if s.replica && s.name.end_with?("_replica") }
    end

    # Model tables -> their databases, once every class is loaded.
    def self.setup_routes
      return if @@routes_ready
      DB.setup_slots
      @@routes_ready = true
      MODEL_CLASSES.each_value do |k|
        db = DB.model_db(k)
        next if db == "primary"
        @@table_dbs[k.table_name] = db
      end
      CONNECTS_TO.each_value do |pair|
        r = pair[1].to_s
        @@replica_of[pair[0].to_s] = r unless r.empty?
      end
    end

    # The database a model's connects_to (its own or inherited) names.
    #: (untyped) -> String
    def self.model_db(klass)
      Record.chain(klass).each do |n|
        pair = CONNECTS_TO[n]
        return pair[0].to_s if pair
      end
      "primary"
    end

    #: () -> Integer
    def self.slot_index
      @@slot
    end

    def self.slot_names
      DB.setup_slots
      @@slots.map(&:name)
    end

    # Makes slot i current: the current connection state is put away in
    # its slot, slot i's is taken out.
    #: (Integer) -> void
    def self.swap_to(i)
      cur = @@slot
      return if cur == i
      s = @@slots[cur]
      s.conn = @@conn
      s.pid = @@pid
      s.path = @@path
      s.depth = @@depth
      s.commit_records = @@commit_records
      s.commit_kinds = @@commit_kinds
      s.readonly = @@readonly
      s.kind = @@kind
      s.config = @@config
      s.remote = @@remote
      s.remote_pid = @@remote_pid
      s.remote_used = @@remote_used
      t = @@slots[i]
      @@conn = t.conn
      @@pid = t.pid
      @@path = t.path
      @@depth = t.depth
      @@commit_records = t.commit_records
      @@commit_kinds = t.commit_kinds
      @@readonly = t.readonly
      @@kind = t.kind
      @@config = t.config
      @@remote = t.remote
      @@remote_pid = t.remote_pid
      @@remote_used = t.remote_used
      @@slot = i
    end

    # The slot of a database for a read or a write, in the current role
    # (and shard).
    #: (String, bool, String) -> Integer
    def self.slot_for(db0, write, sql)
      db = db0
      sh = @@shard
      unless sh.empty?
        map = SHARDS[db]
        pair = map.nil? ? nil : map[sh]
        raise ConfigurationError, "no shard #{sh} for the #{db} database (connects_to shards:)" if pair.nil?
        db = pair[0].to_s
        r = pair[1].to_s
        @@replica_of[db] = r unless r.empty?
      end
      name = db
      if @@reading || @@prevent_writes
        if write
          raise ReadOnlyError, "Write query attempted while in readonly mode: #{sql[0, 80]}"
        end
        r = @@replica_of[db]
        name = r if @@reading && r && @@slot_names.key?(r)
      end
      i = @@slot_names[name]
      raise ConfigurationError, "no database named #{name} in config/database.yml for #{ENV["RUSP_ENV"] || "development"}" if i.nil?
      @@wrote = true if write
      i
    end

    # Does this statement only read? Not a WITH whose statement writes
    # (WITH x AS (...) DELETE ...), a PRAGMA that sets (PRAGMA x = 1), an
    # EXPLAIN ANALYZE of a write (PostgreSQL runs it), nor several
    # statements with a write among them: under prevent_writes or the
    # reading role each of those would run on the primary.
    #: (String) -> bool
    def self.read_sql?(sql)
      h = sql.lstrip[0, 7].to_s.upcase
      read = h.start_with?("SELECT") || h.start_with?("WITH") || h.start_with?("PRAGMA") || h.start_with?("EXPLAIN") || h.start_with?("SHOW")
      return false unless read
      return !sql.include?("=") if h.start_with?("PRAGMA")
      return true unless h.start_with?("WITH") || h.start_with?("EXPLAIN") || sql.include?(";")
      !sql.match?(/\b(?:INSERT|REPLACE|MERGE)\s+INTO\b|\bDELETE\s+FROM\b|\bUPDATE\s+\S+(?:\s+(?:AS\s+)?\w+)?\s+SET\b|;\s*(?:INSERT|UPDATE|DELETE|REPLACE|MERGE|CREATE|DROP|ALTER|TRUNCATE|GRANT|REVOKE|COPY|CALL|DO|LOCK|VACUUM|ATTACH|DETACH|PRAGMA)\b/i)
    end

    # The table a statement is about: the first FROM / INTO / UPDATE /
    # JOIN target, or a PRAGMA's argument; for a catalog lookup by name
    # (sqlite_master ... name = ?), that name.
    #: (String, Array[untyped]) -> String
    def self.sql_table(sql, binds)
      m = sql.match(/\b(?:FROM|INTO|UPDATE|JOIN|TABLE)\s+(?:IF\s+(?:NOT\s+)?EXISTS\s+)?["`]?([A-Za-z_]\w*)["`]?/i)
      m = sql.match(/\APRAGMA\s+\w+\(\s*["`']?([A-Za-z_]\w*)/i) if m.nil?
      return "" if m.nil?
      t = m[1].to_s
      if (t == "sqlite_master" || t == "information_schema" || t == "pg_catalog") && !binds.empty?
        b = binds[0]
        return b.to_s if b.is_a?(String) && @@table_dbs.key?(b.to_s)
      end
      t
    end

    #: (String, Array[untyped]) -> void
    def self.route(sql, binds)
      DB.setup_routes unless @@routes_ready
      db = @@forced
      if db.empty?
        t = DB.sql_table(sql, binds)
        d = @@table_dbs[t]
        db = d.nil? ? "primary" : d
      end
      DB.swap_to(DB.slot_for(db, !DB.read_sql?(sql), sql))
    end

    #: (String) -> void
    def self.route_table(table)
      DB.setup_routes unless @@routes_ready
      db = @@forced
      if db.empty?
        d = @@table_dbs[table]
        db = d.nil? ? "primary" : d
      end
      DB.swap_to(DB.slot_for(db, false, ""))
    end

    def self.route_model(klass)
      DB.setup_routes unless @@routes_ready
      db = @@forced.empty? ? DB.model_db(klass) : @@forced
      DB.swap_to(DB.slot_for(db, false, ""))
      @@tx_routed = true
    end

    def self.route_tx
      if @@tx_routed
        @@tx_routed = false
        return
      end
      DB.setup_routes unless @@routes_ready
      db = @@forced.empty? ? "primary" : @@forced
      DB.swap_to(DB.slot_for(db, false, ""))
    end

    # ---- connected_to ----------------------------------------------------------

    #: () -> bool
    def self.reading?
      @@reading
    end

    def self.connected_to(role: nil, database: nil, shard: nil, prevent_writes: false)
      DB.setup_routes unless @@routes_ready
      pr = @@reading
      pf = @@forced
      pp = @@prevent_writes
      ps = @@shard
      @@reading = role.to_s == "reading" unless role.nil?
      # (Interpolated, not to_s: a String whatever the callers pass --
      # a Symbol from one, a String from another -- so the routing state
      # stays an Array of Strings for the parked requests that carry it.)
      @@forced = "#{database}" unless database.nil?
      @@shard = (shard.to_s == "default" ? "" : "#{shard}") unless shard.nil?
      @@prevent_writes = true if prevent_writes
      begin
        yield
      ensure
        @@reading = pr
        @@forced = pf
        @@prevent_writes = pp
        @@shard = ps
      end
    end

    #: () -> String
    def self.current_shard
      @@shard.empty? ? "default" : @@shard
    end

    # connected_to's state, to carry a streaming action's across its parks
    # (Rusp.db_route_state).
    #: () -> Array[String]
    def self.route_state
      [@@reading ? "1" : "", @@prevent_writes ? "1" : "", @@forced, @@shard]
    end

    #: (Array[String]) -> void
    def self.route_restore(s)
      return if s.size != 4
      @@reading = !s[0].to_s.empty?
      @@prevent_writes = !s[1].to_s.empty?
      @@forced = "#{s[2]}"
      @@shard = "#{s[3]}"
    end

    # The databases that are shards of another (migrated with its migrations).
    #: (String) -> Array[String]
    def self.shard_dbs_of(base)
      out = [""]
      out.clear
      map = SHARDS[base]
      return out if map.nil?
      map.each_value { |pair| out << pair[0].to_s unless pair[0].to_s == base || out.include?(pair[0].to_s) }
      out
    end

    #: (String) -> bool
    def self.shard_db?(name)
      SHARDS.each { |base, map| map.each_value { |pair| return true if pair[0].to_s == name && base != name } }
      false
    end

    # The automatic role switch (Rusp.database_selector): the role for
    # one request, and whether it wrote.
    #: (bool) -> void
    def self.request_role(reading)
      @@reading = reading
      @@wrote = false
    end

    #: () -> bool
    def self.wrote?
      @@wrote
    end

    # ---- every database --------------------------------------------------------

    # Before a fork and at exit: every database's connection.
    def self.disconnect_all
      DB.setup_slots
      i = 0
      while i < @@slots.size
        DB.swap_to(i)
        DB.disconnect!
        i += 1
      end
      DB.swap_to(0)
    end

    # The migrations of one named database, run with every statement pinned
    # to it (MIGRATIONS holds that database's for the duration).
    def self.with_named_migrations(name)
      DB.setup_slots
      raise ConfigurationError, "no database named #{name} in config/database.yml" unless @@slot_names.key?(name)
      saved = MIGRATIONS.dup
      MIGRATIONS.clear
      NAMED_MIGRATIONS.each { |m| MIGRATIONS << m if m.rusp_database == name }
      begin
        DB.connected_to(database: name) { yield }
      ensure
        MIGRATIONS.clear
        saved.each { |m| MIGRATIONS << m }
      end
    end

    # The named databases that have migrations (replicas never migrate).
    def self.migrated_names
      DB.setup_slots
      out = [""]
      out.clear
      @@slots.each { |s| out << s.name if s.name != "primary" && !s.replica && !DB.shard_db?(s.name) }
      out
    end

    # A shard database gets the migrations of the database it shards: the
    # primary's, or a named database's.
    def self.with_shard_migrations(base, shard_db)
      if base == "primary"
        DB.connected_to(database: shard_db) { yield }
      else
        saved = MIGRATIONS.dup
        MIGRATIONS.clear
        NAMED_MIGRATIONS.each { |m| MIGRATIONS << m if m.rusp_database == base }
        begin
          DB.connected_to(database: shard_db) { yield }
        ensure
          MIGRATIONS.clear
          saved.each { |m| MIGRATIONS << m }
        end
      end
    end
  end

  class Record
    # connects_to database: { writing: :animals, reading: :animals_replica }
    # connects_to database: { writing: :animals, reading: :animals_replica }
    # connects_to shards: { default: { writing: :primary }, shard_one: { writing: :primary_shard_one } }
    def self.connects_to(database: nil, shards: nil)
      if !shards.nil?
        base = ""
        map = { "" => ["", ""] }
        map.delete("")
        shards.each do |sh, roles|
          w = roles[:writing]
          r = roles[:reading]
          pair = [(w || r).to_s, r.nil? ? "" : r.to_s]
          k = sh.to_s
          if k == "default"
            base = pair[0].to_s
            CONNECTS_TO[name.to_s] = pair
          else
            map[k] = pair
          end
        end
        raise ConfigurationError, "connects_to shards: needs a default: shard" if base.empty?
        map["default"] = CONNECTS_TO[name.to_s]
        SHARDS[base] = map
        return nil
      end
      raise ConfigurationError, "connects_to needs database: { writing: ... }" if database.nil?
      w = database[:writing]
      r = database[:reading]
      CONNECTS_TO[name.to_s] = [(w || r).to_s, r.nil? ? "" : r.to_s]
      nil
    end

    # ActiveRecord::Base.connected_to(role: :reading) { ... }
    def self.connected_to(role: nil, database: nil, shard: nil, prevent_writes: false, &block)
      DB.connected_to(role: role, database: database, shard: shard, prevent_writes: prevent_writes, &block)
    end

    # The shard's name ("default" outside connected_to(shard:)), as a
    # String.
    def self.current_shard
      DB.current_shard
    end

    def self.connected_to?(role:)
      DB.reading? == (role.to_s == "reading")
    end

    def self.current_role
      DB.reading? ? :reading : :writing
    end

    def self.while_preventing_writes(&block)
      DB.connected_to(prevent_writes: true, &block)
    end
  end

  def self.connected_to(role: nil, database: nil, shard: nil, prevent_writes: false, &block)
    DB.connected_to(role: role, database: database, shard: shard, prevent_writes: prevent_writes, &block)
  end

  # Automatic role switching (config.active_record.database_selector):
  # GET and HEAD requests read from the replicas, unless this client wrote
  # within `delay` seconds (a cookie remembers when), so it reads its own
  # writes; other requests use the writers.
  #   Rusp.database_selector delay: 2
  def self.database_selector(delay: 2)
    APP.middleware << DatabaseSelector.new(delay.to_i)
    nil
  end

  class DatabaseSelector < Middleware
    COOKIE = "_rusp_last_write"

    #: (Integer) -> void
    def initialize(delay)
      @delay = delay
    end

    def before(request)
      reading = false
      if request.get? || request.head?
        m = request["cookie"].to_s.match(/(?:\A|;\s*)_rusp_last_write=(\d+)/)
        last = m ? m[1].to_s.to_i : 0
        reading = last == 0 || Time.now.to_i - last >= @delay
      end
      DB.request_role(reading)
      nil
    end

    def after(request, response)
      response.add_cookie("#{COOKIE}=#{Time.now.to_i}; Path=/; Max-Age=#{@delay + 1}; HttpOnly; SameSite=Lax") if DB.wrote?
      DB.request_role(false)
      nil
    end
  end

  module DB
    # db: tasks with a database suffix (db:migrate:animals,
    # db:rollback:animals, db:status:animals, db:migrate:status:animals)
    # run DbTasks on that database; db:status and db:migrate:status list
    # every database. Called before Rusp::DbTasks.dispatch.
    def self.dispatch_named_tasks(argv)
      task = argv.find { |a| a.start_with?("db:") }
      return if task.nil?
      DB.migrated_names.each do |n|
        next unless task.end_with?(":" + n)
        base = task.delete_suffix(":" + n)
        rest = argv.map { |a| a == task ? base : a }
        if base == "db:migrate"
          DB.with_named_migrations(n) { puts "#{Rusp.migrate!(Rusp.version_arg)} migration(s) applied to #{n}" }
          exit(0)
        end
        DB.with_named_migrations(n) { DbTasks.dispatch(rest) }
      end
      return unless task == "db:status" || task == "db:migrate:status"
      DbTasks.status
      DB.shard_dbs_of("primary").each do |sd|
        puts ""
        DB.with_shard_migrations("primary", sd) { DbTasks.status }
      end
      DB.migrated_names.each do |n|
        puts ""
        DB.with_named_migrations(n) { DbTasks.status }
        DB.shard_dbs_of(n).each do |sd|
          puts ""
          DB.with_shard_migrations(n, sd) { DbTasks.status }
        end
      end
      exit(0)
    end
  end

  # Every database's connection, not only the current one's.
  def self.before_fork
    DB.disconnect_all
  end

  def self.child_exiting
    DB.disconnect_all
  end

  # Migrates the primary as before, then each named database; db: commands
  # with a database suffix (db:migrate:animals, db:rollback:animals,
  # db:migrate:status:animals) act on that one.
  def self.boot_database(migrate)
    cmd = db_command
    unless cmd.empty?
      named = ""
      DB.migrated_names.each { |n| named = n if cmd.end_with?(":" + n) }
      if named.empty?
        run_db_command(cmd)
        if cmd == "db:migrate:status"
          DB.migrated_names.each do |n|
            puts "#{n}:"
            DB.with_named_migrations(n) { run_db_command(cmd) }
          end
        end
      else
        base = cmd.delete_suffix(":" + named)
        if base == "db:migrate"
          DB.with_named_migrations(named) { puts "#{migrate!(version_arg)} migration(s) applied to #{named}" }
        else
          DB.with_named_migrations(named) { run_db_command(base) }
        end
      end
      exit(0)
    end
    return 0 if DB.readonly?
    n = 0
    if migrate
      named_only = ""
      DB.migrated_names.each { |x| named_only = x if ARGV.include?("db:migrate:" + x) }
      n = migrate!(ARGV.include?("db:migrate") ? version_arg : -1) if named_only.empty? && !MIGRATIONS.empty?
      if named_only.empty?
        DB.shard_dbs_of("primary").each { |sd| DB.with_shard_migrations("primary", sd) { n += migrate!(-1) unless MIGRATIONS.empty? } }
      end
      DB.migrated_names.each do |x|
        next unless named_only.empty? || named_only == x
        DB.with_named_migrations(x) { n += migrate!(-1) unless MIGRATIONS.empty? }
        DB.shard_dbs_of(x).each { |sd| DB.with_shard_migrations(x, sd) { n += migrate!(-1) unless MIGRATIONS.empty? } }
      end
    end
    Record.ensure_search_indexes! if migrate
    after_boot_database
    n
  end
end

module Rusp
  def self.db_route_state
    DB.route_state
  end

  def self.db_route_restore(state)
    DB.route_restore(state)
  end
end

$rusp_multi_db = true
