# Database tasks of a built app, run as `bin/<app> db:<task>` (which is
# what `facet db:<task>` does after building):
#
#   db:migrate            apply pending migrations (handled by Facet.run)
#   db:rollback [STEP=n]  undo the last n migrations (default 1)
#   db:seed               run db/seeds.rb
#   db:reset              delete the database, migrate, seed
#   db:version            the current schema version
#   db:status             every migration, up or down
#
# Rollbacks need the reverse of each migration. Spinel has no eval, so
# `facet build` derives them from the migration sources and writes them
# into the binary as data (build/db_tasks.rb): create_table -> DROP TABLE,
# add_column -> DROP COLUMN, add_index -> DROP INDEX, in reverse order. A
# migration with anything else (remove_column, drop_table, execute) can
# say how to undo itself with a `# down: <SQL>` comment line per
# statement; otherwise rolling it back stops with an error.
module Facet
  class IrreversibleMigration < StandardError; end

  module DbTasks
    # version => reverse SQL statements; IRREVERSIBLE: version => reason
    DOWN = {}
    IRREVERSIBLE = {}

    def self.down(version, statements)
      DOWN[version] = statements
    end

    def self.irreversible(version, reason)
      IRREVERSIBLE[version] = reason
    end

    # Handles a db: task from the command line and exits; any other
    # argument list falls through to Facet.run.
    def self.dispatch(argv)
      task = argv.find { |a| a.start_with?("db:") && a != "db:migrate" }
      return if task.nil?
      $stdout.sync = true # interleave with the (stderr) migration log
      code = 0
      begin
        case task
        when "db:rollback" then rollback(step_arg(argv))
        when "db:seed" then seed
        when "db:reset" then reset
        when "db:version" then puts "Current version: #{applied.last || 0}"
        when "db:status" then status
        else
          $stderr.puts "unknown task #{task} (db:migrate, db:rollback, db:seed, db:reset, db:version, db:status)"
          code = 1
        end
      rescue IrreversibleMigration => e
        $stderr.puts "facet: #{e.message}"
        code = 1
      end
      exit(code)
    end

    def self.step_arg(argv)
      a = argv.find { |x| x.start_with?("STEP=") }
      s = a.nil? ? (ENV["STEP"] || "1") : a.delete_prefix("STEP=")
      n = s.to_i
      n < 1 ? 1 : n
    end

    def self.applied
      DB.execute("CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY)")
      DB.execute("SELECT version FROM schema_migrations ORDER BY version").map { |r| r["version"].to_i }
    end

    def self.name_of(version)
      m = MIGRATIONS.find { |x| x.version == version }
      m.nil? ? "(no migration file)" : m.name
    end

    def self.rollback(steps)
      done = applied
      if done.empty?
        puts "Nothing to roll back."
        return
      end
      done.reverse.first(steps).each do |v|
        why = IRREVERSIBLE[v]
        raise IrreversibleMigration, "migration #{v} (#{name_of(v)}) cannot be rolled back: #{why}" unless why.nil?
        stmts = DOWN[v]
        raise IrreversibleMigration, "migration #{v} is not in this build; rebuild first" if stmts.nil?
        DB.transaction do
          stmts.each { |sql| DB.conn.execute(sql) }
          DB.conn.execute("DELETE FROM schema_migrations WHERE version = ?", [v])
        end
        COLUMN_CACHE.clear
        BOOL_CACHE.clear
        puts "rolled back #{v} #{name_of(v)}"
      end
    end

    def self.seed
      Facet.migrate!
      n = FacetSeeds.run
      puts n ? "seeded" : "no db/seeds.rb"
    end

    def self.reset
      path = DB.path
      DB.disconnect!
      if path != ":memory:"
        [path, path + "-wal", path + "-shm"].each { |f| File.delete(f) if File.exist?(f) }
      end
      puts "dropped #{path}"
      n = Facet.migrate!
      puts "#{n} migration(s) applied"
      seed
    end

    def self.status
      done = applied
      puts "database: #{DB.path}"
      puts " Status   Migration ID    Migration Name"
      puts "-" * 50
      all = MIGRATIONS.map(&:version)
      (all | done).sort.each do |v|
        st = done.include?(v) ? "  up  " : " down "
        puts "#{st}   #{v.to_s.ljust(14)}  #{name_of(v)}"
      end
    end
  end
end
