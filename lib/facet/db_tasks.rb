# Database tasks of a built app, run as `bin/<app> db:<task>` (which is
# what `facet db:<task>` does after building):
#
#   db:migrate            apply pending migrations (handled by Facet.run)
#   db:rollback [STEP=n]  undo the last n migrations (default 1)
#   db:seed               run db/seeds.rb
#   db:create / db:drop   the PostgreSQL/MySQL database (SQLite: the file)
#   db:reset              delete the database, migrate, seed
#   db:version            the current schema version
#   db:status             every migration, up or down
#   db:migrate VERSION=x  migrate (or roll back) to version x
#   db:migrate:redo       roll back STEP=n (default 1) and migrate again
#   db:migrate:up VERSION=x / db:migrate:down VERSION=x   one migration
#   db:schema:dump        db/schema.rb (Rails' format) and db/schema.sql
#   db:schema:load        the db/schema.rb compiled into this build
#   db:structure:dump     db/structure.sql
#
# Rollbacks use facet/record's migration engine: `change` blocks are
# reverted from their recorded inverse operations, `up`/`down` migrations
# run their `down`. Also: db:setup, db:migrate:status, db:schema:dump.
module Facet
  # One engine for schema changes: facet/record's migrations (reversible
  # `change` blocks, explicit up/down, recorded inverse operations). This
  # module is the command-line front end over it.
  module DbTasks
    # Handles a db: task from the command line and exits; any other
    # argument list falls through to Facet.run.
    def self.dispatch(argv)
      task = argv.find { |a| a.start_with?("db:") && a != "db:migrate" }
      if task.nil? && argv.include?("db:migrate") && Facet.version_arg >= 0
        Facet.migrate!(Facet.version_arg)
        puts "migrated to #{Facet.version_arg}"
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
        when "db:version" then puts "Current version: #{Facet.applied_versions.last || 0}"
        when "db:status" then status
        when "db:setup", "db:prepare", "db:migrate:status", "db:schema:dump", "db:structure:dump" then Facet.run_db_command(task)
        when "db:migrate:redo"
          rollback(step_arg(argv))
          n = Facet.migrate!
          puts "#{n} migration(s) applied"
        when "db:migrate:up", "db:migrate:down"
          v = Facet.version_arg
          raise Facet::Error, "#{task} needs VERSION=" if v < 0
          n = Facet.migrate_one!(v, task == "db:migrate:up")
          puts n == 0 ? "#{v} was already #{task == "db:migrate:up" ? "up" : "down"}" : "#{task == "db:migrate:up" ? "migrated" : "rolled back"} #{v} #{name_of(v)}"
        when "db:schema:load"
          v = Facet.load_schema!
          puts "loaded db/schema.rb (version #{v})"
        else
          $stderr.puts "unknown task #{task} (db:migrate, db:rollback, db:seed, db:reset, db:version, db:status, " \
                       "db:create, db:drop, db:setup, db:migrate:status, db:migrate:redo, db:migrate:up, db:migrate:down, db:schema:dump, db:schema:load, db:structure:dump)"
          code = 1
        end
      rescue Facet::Error => e
        $stderr.puts "facet: #{e.message}"
        code = 1
      end
      exit(code)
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
      if Facet.applied_versions.empty?
        puts "Nothing to roll back."
        return
      end
      done = Facet.applied_versions.reverse.first(steps)
      steps = done.size
      n = Facet.rollback!(steps)
      done.first(n).each { |v| puts "rolled back #{v} #{name_of(v)}" }
      puts "#{n} migration(s) rolled back"
    end

    # db/seeds.rb may hold plain statements and/or `Facet.seed do ... end`
    # blocks; `facet build` wraps the file in FacetSeeds.run, so neither
    # runs at boot.
    def self.seed
      Facet.migrate!
      Record.ensure_search_indexes!
      file = FacetSeeds.run
      blocks = Facet.seed!
      puts file || blocks > 0 ? "seeded" : "no db/seeds.rb"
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
      n = Facet.migrate!
      puts "#{n} migration(s) applied"
      seed
    end

    def self.status
      done = Facet.applied_versions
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
