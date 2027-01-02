# The build-time half of the application layout an existing app brings
# (docs/migrating.md; the run-time aliases are lib/rusp/support/compat.rb):
#
#   - base classes under their alias names (ActiveJob::Base, ActionMailer::Base,
#     ActionCable::Channel::Base, ActionCable::Connection::Base) count as
#     Rusp::Job, Rusp::Mailer, Rusp::Channel, Rusp::CableConnection where
#     the build reads class lineages (compat_canonical);
#   - app/channels/application_cable/{connection,channel}.rb: loaded
#     first, the connection registered, and `identified_by` names readable
#     in every channel (compat_channel_files, compat_cable_code);
#   - lib/tasks/*.rake: `rusp tasks` lists them, `rusp task NAME` (or
#     `rusp NAME`) compiles them with the app, as `rusp runner` does, and
#     runs one (compat_tasks, compat_run_task).
module RuspCLI
  # Standard-library classes an app may use without requiring them (as an
  # existing app does, its framework having loaded them): [pattern, the
  # Spinel package that defines it]. JSON, Base64, Digest and SecureRandom
  # are Rusp's own and always there (lib/rusp.rb); Set is Spinel's own
  # (its set package, a Ruby Set in place of the built-in one, is not
  # pulled in).
  COMPAT_STDLIB = [
    [/\bStringIO\b/, "stringio"],
    [/\bDate(Time)?\.|\bDate(Time)?\b\s*[,)\]]|\.to_date\b|\.to_datetime\b/, "date"],
    [/\bTime\.(parse|iso8601|xmlschema|strptime|rfc2822|httpdate)\b|\.iso8601\b/, "time"],
    [/\bURI(\.|::)/, "uri"], [/\bCGI\./, "cgi"], [/\bShellwords\b|\.shellescape\b|\.shellsplit\b/, "shellwords"],
    [/\bPathname\b/, "pathname"], [/\bBigDecimal\b|\.to_d\b/, "bigdecimal"], [/\bBenchmark\./, "benchmark"],
    [/\bForwardable\b|\bdef_delegators?\b/, "forwardable"], [/\bSingleton\b/, "singleton"],
    [/\b(Simple)?Delegator\b/, "delegate"], [/\bTempfile\b/, "tempfile"], [/\bFileUtils\b/, "fileutils"],
    [/\bERB::(Util|Escape)\b/, "erb"], [/\bTimeout\./, "timeout"], [/\bIPAddr\b/, "ipaddr"], [/\bCSV\b/, "csv"], [/\bStringScanner\b/, "strscan"],
    # (Rusp's own, lib/rusp/stdlib: Digest's instances and Digest::SHA2 beyond the one-shot class methods)
    [/\bDigest::SHA2\b/, "digest/sha2"], [/\bDigest::\w+\.(new|file)\b|\bDigest::(Class|Base|Instance)\b|\bDigest\.hexencode\b/, "digest"]
  ]

  # The `require` lines for the standard-library classes the app's code
  # uses (string literals and comments aside; test/ too for a test build),
  # for the manifest: the app needs no `require "stringio"` of its own.
  #: (bool) -> String
  def self.compat_stdlib_requires(tests)
    src = +""
    files = app_glob("app/**/*.rb") + Dir.glob("{config,lib}/**/*.rb") + app_glob("app/**/*.erb") + app_routes_files
    files += Dir.glob("test/**/*.rb") if tests
    files.sort.each do |f|
      text = File.read(f)
      text = text.scan(/<%=?(.*?)-?%>/m).map { |x| x[0].to_s }.join("\n") if f.end_with?(".erb") # (a template's Ruby, not its HTML's quotes)
      text.each_line do |l|
        code = gen_strip_comment(l.chomp).gsub(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/, "\"\"")
        src << code << "\n" unless code.strip.empty?
      end
    end
    out = +""
    done = [""].first(0)
    COMPAT_STDLIB.each do |c|
      lib = c[1].to_s
      next if done.include?(lib) || !c[0].match?(src)
      done << lib
      out << "require #{lib.dump}\n"
    end
    out
  end

  # A superclass name as the build's lineage tables know it.
  #: (String) -> String
  def self.compat_canonical(sup)
    case sup
    when "ActiveJob::Base" then "Rusp::Job"
    when "ActionMailer::Base" then "Rusp::Mailer"
    when "ActionCable::Channel::Base" then "Rusp::Channel"
    when "ActionCable::Connection::Base" then "Rusp::CableConnection"
    when "ActiveRecord::Base" then "Rusp::Record"
    when "ActionController::Base", "ActionController::API" then "Rusp::Controller"
    else sup
    end
  end

  # app/channels with the base classes first: application_connection.rb,
  # application_cable/connection.rb and channel.rb, then the channels.
  #: () -> Array[String]
  def self.compat_channel_files
    first = ["app/channels/application_connection.rb", "app/channels/application_cable/connection.rb",
             "app/channels/application_cable/channel.rb"].select { |f| File.exist?(f) }
    first + (app_glob("app/channels/**/*.rb").sort - first)
  end

  # The connection class of the channel files ("" for none):
  # ApplicationConnection, or ApplicationCable::Connection (written as
  # `module ApplicationCable` + `class Connection`, or with the path).
  #: (Array[String]) -> String
  def self.compat_connection_class(files)
    files.each do |f|
      src = File.read(f)
      return "ApplicationConnection" if src.match?(/^\s*class\s+ApplicationConnection\b/)
      return "ApplicationCable::Connection" if src.match?(/^\s*class\s+ApplicationCable::Connection\b/)
      return "ApplicationCable::Connection" if src.match?(/^\s*module\s+ApplicationCable\b/) && src.match?(/^\s*class\s+Connection\b/)
    end
    ""
  end

  # channel_registry's tail: the connection factory, and for each
  # `identified_by` name of an ApplicationCable::Connection a reader in
  # ApplicationCable::Channel that asks the channel's connection.
  #: (Array[String]) -> String
  def self.compat_cable_code(files)
    conn = compat_connection_class(files)
    return "" if conn.empty?
    code = +"Rusp.cable_connection { #{conn}.new }\n"
    return code unless conn == "ApplicationCable::Connection"
    names = [""].first(0)
    files.each do |f|
      File.read(f).scan(/^\s*identified_by\s+(.+)$/).each do |m|
        m[0].to_s.scan(/:(\w+)/).each { |n| names << n[0].to_s unless names.include?(n[0].to_s) }
      end
    end
    base = files.any? do |f|
      src = File.read(f)
      src.match?(/^\s*class\s+ApplicationCable::Channel\b/) || (src.match?(/^\s*module\s+ApplicationCable\b/) && src.match?(/^\s*class\s+Channel\b/))
    end
    return code if names.empty? || !base
    code << "\nclass ApplicationCable::Channel\n"
    names.each do |n|
      code << "  def #{n}\n    c = connection\n    c.is_a?(ApplicationCable::Connection) ? c.#{n} : nil\n  end\n\n"
    end
    code << "end\n"
    code
  end

  # ---- lib/tasks/*.rake ----------------------------------------------------------

  # One task: [full name, description, deps joined by ",", method name, file:line].
  # The tasks' code is read from lib/tasks/**/*.rake line by line:
  # `namespace :x do`, `desc "..."`, `task :name do`, `task name: :dep do`,
  # `task name: [:a, :b] do`, `task :name => :dep`, a task without a block
  # (only its prerequisites). `:environment` is always there (the app is
  # compiled in), so it is no prerequisite. Task arguments
  # (`task :x, [:arg]`) are refused: read ENV instead.
  #: () -> Array[Array[String]]
  def self.compat_tasks
    out = [["", "", "", "", ""]].first(0)
    compat_task_source(out)
    out
  end

  # The rake files' Ruby: a class RuspTasks whose methods are the tasks
  # (their bodies as written, so helpers and constants of the files work),
  # filling `tasks`. Answers the code.
  #: (Array[Array[String]]) -> String
  def self.compat_task_source(tasks)
    code = +"class RuspTasks\n"
    Dir.glob("lib/tasks/**/*.rake").sort.each do |f|
      code << "  # #{f}\n"
      ns = [["", ""]].first(0) # [indent, name]
      desc = ""
      body_indent = -1
      n = 0
      File.read(f).each_line do |raw|
        n += 1
        line = raw.chomp
        indent = line.length - line.lstrip.length
        st = line.strip
        if body_indent >= 0
          if indent == body_indent && st.match?(/\A(end\b|\})/)
            code << "  end\n"
            body_indent = -1
          else
            code << "  " << compat_task_line(line) << "\n"
          end
          next
        end
        if (m = st.match(/\Anamespace\s*\(?\s*:?["']?([\w-]+)["']?\s*\)?\s*do\z/))
          ns << [indent.to_s, m[1].to_s]
          next
        end
        if !ns.empty? && indent == ns.last[0].to_i && st == "end"
          ns.pop
          next
        end
        if (m = st.match(/\Adesc\s*\(?\s*["'](.*)["']\s*\)?\z/))
          desc = m[1].to_s
          next
        end
        one = st.match(/\Atask\s*\(?\s*(.*?)\s*\)?\s*\{(\s*\|[^|]*\|)?(.*)\}\s*\z/) # task(:x) { ... } on one line
        m = one.nil? ? st.match(/\Atask\s*\(?\s*(.*?)\s*\)?\s*(do|\{)(\s*\|[^|]*\|)?\z/) : nil
        bare = one.nil? && m.nil? ? st.match(/\Atask\s*\(?\s*(.*?)\s*\)?\z/) : nil
        if one || m || bare
          spec = one ? one[1].to_s : (m ? m[1].to_s : bare[1].to_s)
          if spec.match?(/,\s*\[/)
            die("#{f}:#{n}: task arguments are not supported; read ENV in the task instead")
          end
          parsed = compat_task_spec(spec)
          next if parsed[0].empty?
          full = (ns.map { |x| x[1].to_s } + [parsed[0]]).join(":")
          meth = "t_" + full.gsub(/[^\w]/, "_")
          tasks << [full, desc, parsed[1], meth, "#{f}:#{n}"]
          desc = ""
          code << "  def #{meth}\n"
          if one
            code << "    " << compat_task_line(one[3].to_s.strip) << "\n  end\n"
          elsif m
            body_indent = indent
          else
            code << "  end\n"
          end
          next
        end
        code << "  " << compat_task_line(line) << "\n" # helpers, constants, requires of the app's own files
      end
    end
    code << "\n  def initialize\n    @done = [\"\"]\n    @done.clear\n  end\n\n"
    code << "  def invoke(name)\n    return if @done.include?(name)\n    @done << name\n    case name\n"
    tasks.each do |t|
      deps = t[2].to_s.split(",").reject { |d| d.empty? }
      code << "    when #{t[0].dump}\n"
      deps.each do |d|
        full = d.include?(":") || !t[0].include?(":") ? d : (t[0].split(":")[0..-2] + [d]).join(":")
        full = d unless tasks.any? { |x| x[0] == full }
        code << "      invoke(#{full.dump})\n"
      end
      code << "      #{t[3]}\n"
    end
    code << "    else\n      $stderr.puts \"rusp: no task \#{name} (rusp tasks lists them)\"\n      exit(1)\n    end\n  end\nend\n\n"
    code << "RuspTasks.new.invoke(ARGV[0].to_s)\n"
    code
  end

  # `:name`, `"name"`, `name: :dep`, `name: [:a, :b]`, `:name => :dep` ->
  # [name, deps joined by ","] (:environment dropped).
  #: (String) -> Array[String]
  def self.compat_task_spec(spec)
    s = spec.strip
    name = ""
    rest = ""
    if (m = s.match(/\A:?["']?([\w:-]+?)["']?(?::\s+|\s*=>\s*)(.+)\z/))
      name = m[1].to_s
      rest = m[2].to_s
    elsif (m = s.match(/\A:?["']?([\w:-]+)["']?\z/))
      name = m[1].to_s
    end
    deps = rest.scan(/:?["']?([\w:-]+)["']?/).map { |x| x[0].to_s }.reject { |d| d == "environment" || d.empty? }
    [name, deps.join(",")]
  end

  # A task body's line: Rake::Task["x"].invoke runs the task here.
  #: (String) -> String
  def self.compat_task_line(line)
    out = +""
    rest = line
    while (m = rest.match(/Rake::Task\[\s*(["'][^"']+["'])\s*\]\.(invoke|execute)\b/))
      out << m.pre_match << "invoke(" << m[1].to_s << ")"
      rest = m.post_match
    end
    out << rest
    out
  end

  # Is there a task of this name (`rusp NAME` runs it)?
  #: (String) -> bool
  def self.compat_task?(name)
    return false if name.empty? || !Dir.exist?("lib/tasks")
    compat_tasks.any? { |t| t[0] == name }
  end

  # `rusp tasks` / `rusp -T`: the app's tasks with their descriptions.
  #: () -> void
  def self.compat_list_tasks
    tasks = compat_tasks
    if tasks.empty?
      say "No tasks yet: rusp generate task NAME writes lib/tasks/NAME.rake. Rusp's own commands: rusp help"
      return
    end
    w = tasks.map { |t| t[0].length }.max.to_i
    tasks.each { |t| say "rusp #{t[0].ljust(w)}  # #{t[1].empty? ? "(no description) " + t[4] : t[1]}" }
  end

  # `rusp task NAME [args]` (and `rusp NAME`): the rake files compiled with
  # the app (tmp/rusp/rake_tasks.rb, as `rusp runner` compiles a script), then
  # the task and its prerequisites run once each. ARGV after the name is
  # the task's.
  #: (Array[String]) -> void
  def self.compat_run_task(args)
    name = args[0].to_s
    die("usage: rusp task NAME (rusp tasks lists them)") if name.empty?
    tasks = [["", "", "", "", ""]].first(0)
    code = compat_task_source(tasks)
    die("no task #{name} in lib/tasks/*.rake (rusp tasks lists them)") unless tasks.any? { |t| t[0] == name }
    mkdir_p(gen_dir)
    File.write("#{gen_dir}/rake_tasks.rb", "# Generated by `rusp task` from lib/tasks/*.rake. Do not edit.\n" + code)
    run_runner(["#{gen_dir}/rake_tasks.rb", name] + args[1..].to_a)
  end

  # `rusp generate task NAME [action...]`: lib/tasks/NAME.rake, written
  # the first time (the folder too), a `namespace :NAME` with one task per
  # action. `rusp destroy task NAME` removes it.
  #: (String, Array[String]) -> void
  def self.compat_gen_task(name, actions)
    ns = underscore(name).delete_suffix("_tasks")
    acts = actions.empty? ? ["run"] : actions
    body = acts.map { |a| "  desc \"TODO\"\n  task #{a}: :environment do\n  end\n" }.join("\n")
    write("lib/tasks/#{ns}.rake", "# rusp tasks lists these, rusp #{ns}:#{acts[0]} runs one (compiled with the app).\nnamespace :#{ns} do\n#{body}end\n")
  end

  # `rusp dbconsole` (or `rusp db`): the shell of the database the app uses
  # in RUSP_ENV (default development): sqlite3, psql or mysql, as
  # config/database.yml, DATABASE_URL or DATABASE_PATH say.
  #: (Array[String]) -> void
  def self.compat_dbconsole(args)
    env = ENV["RUSP_ENV"].to_s
    env = "development" if env.empty?
    url = ENV["DATABASE_URL"].to_s
    adapter = "sqlite3"
    database = ENV["DATABASE_PATH"].to_s
    if url.empty? && File.exist?("config/database.yml")
      data = yml_read("config/database.yml")
      cfg = data.is_a?(Hash) ? data[env] : nil
      if cfg.is_a?(Hash)
        adapter = db_adapter_family(cfg["adapter"].to_s)
        url = cfg["url"].to_s
        database = cfg["database"].to_s if database.empty?
      end
    end
    adapter = "postgresql" if url.start_with?("postgres")
    adapter = "mysql2" if url.start_with?("mysql")
    case adapter
    when "postgresql"
      exec("psql", url.empty? ? database : url, *args)
    when "mysql2"
      die("rusp dbconsole: for MySQL, run mysql with the settings of config/database.yml") if database.empty?
      exec("mysql", database, *args)
    else
      database = "db/#{env}.sqlite3" if database.empty?
      die("no database at #{database} yet (rusp db:migrate creates it)") unless File.exist?(database)
      exec("sqlite3", database, *args)
    end
  rescue SystemCallError => e
    die("rusp dbconsole: #{e.message} (is the database's own shell installed?)")
  end
end
