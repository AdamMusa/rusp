# Database tasks of a built app, run as `bin/<app> db:<task>` (which is
# what `rusp db:<task>` does after building):
#
#   db:migrate            apply pending migrations (handled by Rusp.run)
#   db:rollback [STEP=n]  undo the last n migrations (default 1)
#   db:seed               run db/seeds.rb
#   db:create / db:drop   the PostgreSQL/MySQL database (SQLite: the file)
#   db:reset              delete the database, migrate, seed
#   db:version            the current schema version
#   db:status             every migration, up or down
#   db:migrate VERSION=x  migrate (or roll back) to version x
#   db:migrate:redo       roll back STEP=n (default 1) and migrate again
#   db:migrate:up VERSION=x / db:migrate:down VERSION=x   one migration
#   db:schema:dump        db/schema.rb (ActiveRecord::Schema.define) and db/schema.sql
#   db:schema:load        the db/schema.rb compiled into this build
#   db:structure:dump     db/structure.sql
#
# Rollbacks use rusp/record's migration engine: `change` blocks are
# reverted from their recorded inverse operations, `up`/`down` migrations
# run their `down`. Also: db:setup, db:migrate:status, db:schema:dump.
module Rusp
  # One engine for schema changes: rusp/record's migrations (reversible
  # `change` blocks, explicit up/down, recorded inverse operations). This
  # module is the command-line front end over it.
  module DbTasks
    # Handles a db: task from the command line and exits; any other
    # argument list falls through to Rusp.run.
    def self.dispatch(argv)
      task = argv.find { |a| a.start_with?("db:") && a != "db:migrate" }
      if task.nil? && argv.include?("db:migrate") && Rusp.version_arg >= 0
        Rusp.dump_schema_after_migration(Rusp.migrate!(Rusp.version_arg) + 1)
        puts "migrated to #{Rusp.version_arg}" unless $rusp_migrate_say
        exit(0)
      end
      return if task.nil?
      $stdout.sync = true # interleave with the (stderr) migration log
      code = 0
      begin
        case task
        when "db:create"
          if DB.kind == 0
            puts "#{DB.path} is created on first use"
          else
            DB.create_database!
            puts "created database #{DB.config.database}"
          end
        when "db:drop"
          drop
        when "db:rollback" then rollback(step_arg(argv))
        when "db:seed" then seed
        when "db:reset" then reset
        when "db:version" then puts "Current version: #{Rusp.applied_versions.last || 0}"
        when "db:status" then status
        when "db:setup", "db:prepare", "db:migrate:status", "db:schema:dump", "db:structure:dump" then Rusp.run_db_command(task)
        when "db:migrate:redo"
          rollback(step_arg(argv))
          n = Rusp.migrate!
          Rusp.dump_schema_after_migration(n)
          puts "#{n} migration(s) applied" unless $rusp_migrate_say
        when "db:migrate:up", "db:migrate:down"
          v = Rusp.version_arg
          raise Rusp::Error, "#{task} needs VERSION=" if v < 0
          n = Rusp.migrate_one!(v, task == "db:migrate:up")
          Rusp.dump_schema_after_migration(n)
          if n == 0
            puts "#{v} was already #{task == "db:migrate:up" ? "up" : "down"}"
          elsif !$rusp_migrate_say # (else it printed itself)
            puts "#{task == "db:migrate:up" ? "migrated" : "rolled back"} #{v} #{name_of(v)}"
          end
        when "db:schema:load"
          v = Rusp.load_schema!
          puts "loaded db/schema.rb (version #{v})"
        else
          $stderr.puts "unknown task #{task} (db:migrate, db:rollback, db:seed, db:reset, db:version, db:status, " \
                       "db:create, db:drop, db:setup, db:migrate:status, db:migrate:redo, db:migrate:up, db:migrate:down, db:schema:dump, db:schema:load, db:structure:dump)"
          code = 1
        end
      rescue Rusp::Error => e
        $stderr.puts "rusp: #{e.message}"
        at = DbTasks.migration_frame(e)
        $stderr.puts "  #{at}" unless at.empty?
        $stderr.puts "  hint: create_table with if_not_exists: true leaves a table that exists as it is" if e.message.match?(/\Atable ".*" already exists\z/)
        code = 1
      end
      exit(code)
    end

    # The migration's file and line an error was raised at, as
    # db/migrate/<file>.rb:LINE ("" when it was not raised in one). The
    # build's copy (tmp/rusp/migrate) keeps the file's lines.
    #: (Exception) -> String
    def self.migration_frame(e)
      e.backtrace.to_a.each do |l|
        m = l.match(%r{(?:\A|/)(?:tmp/rusp|db)/migrate/([^/:]+\.rb):(\d+)})
        return "db/migrate/#{m[1]}:#{m[2]}" unless m.nil?
      end
      ""
    end

    # STEP=n, a bare number after the task, or 1.
    def self.step_arg(argv)
      a = argv.find { |x| x.start_with?("STEP=") }
      s = if a
            a.delete_prefix("STEP=")
          else
            i = argv.index("db:rollback")
            nxt = i ? argv[i + 1].to_s : ""
            nxt.match?(/\A\d+\z/) ? nxt : (ENV["STEP"] || "1")
          end
      n = s.to_i
      n < 1 ? 1 : n
    end

    def self.name_of(version)
      m = MIGRATIONS.find { |x| x.version == version }
      m.nil? ? "(no migration file)" : m.name
    end

    def self.rollback(steps)
      if Rusp.applied_versions.empty?
        puts "Nothing to roll back."
        return
      end
      done = Rusp.applied_versions.reverse.first(steps)
      steps = done.size
      n = Rusp.rollback!(steps)
      Rusp.dump_schema_after_migration(n) # (db/schema.rb: the schema after the rollback)
      return if $rusp_migrate_say # (each one printed itself)
      done.first(n).each { |v| puts "rolled back #{v} #{name_of(v)}" }
      puts "#{n} migration(s) rolled back"
    end

    # db/seeds.rb may hold plain statements and/or `Rusp.seed do ... end`
    # blocks; `rusp build` wraps the file in RuspSeeds.run, so neither
    # runs at boot.
    def self.seed
      Rusp.dump_schema_after_migration(Rusp.migrate!)
      Record.ensure_search_indexes!
      file = RuspSeeds.run
      blocks = Rusp.seed!
      puts file || blocks > 0 ? "seeded" : "nothing to seed: write db/seeds.rb (e.g. Post.create!(title: \"Hello\")), then run rusp db:seed again"
      puts "#{blocks} seed block(s) run" if blocks > 0
    end

    # db:drop: the SQLite file, or the PostgreSQL/MySQL database.
    def self.drop
      DB.disconnect!
      if DB.kind > 0
        DB.drop_database!
        puts "dropped database #{DB.config.database}"
        return nil
      end
      path = DB.path
      if path != ":memory:"
        [path, path + "-wal", path + "-shm"].each { |f| File.delete(f) if File.exist?(f) }
      end
      puts "dropped #{path}"
      nil
    end

    def self.reset
      drop
      DB.create_database! if DB.kind > 0
      n = Rusp.migrate!
      Rusp.dump_schema_after_migration(n)
      puts "#{n} migration(s) applied"
      seed
    end

    def self.status
      done = Rusp.applied_versions
      puts "database: #{DB.kind == 0 ? DB.path : DB.config.describe}"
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
