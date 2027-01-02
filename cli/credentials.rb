# rusp credentials:edit | show | diff | fetch | keys | help [-e ENV]
#
# The encrypted credentials (lib/rusp/crypto/credentials.rb has the file
# format):
#
#   rusp credentials:edit                  # config/credentials.yml.enc in $VISUAL or $EDITOR
#   rusp credentials:edit -e production    # config/credentials/production.yml.enc and .key
#   rusp credentials:show [-e ENV]         # the decrypted text the app reads in ENV
#   rusp credentials:fetch PATH [-e ENV]   # one value (aws.access_key_id)
#   rusp credentials:keys [-e ENV]         # every value's path
#   rusp credentials:diff --enroll         # `git diff` shows credentials decrypted
#
# Without -e the environment is RUSP_ENV (development when unset), and the
# file is that environment's own when it exists. The key: RUSP_MASTER_KEY,
# then RAILS_MASTER_KEY, then the key file next to the content
# (config/credentials/<env>.key, else config/master.key). Key material is
# never printed.
#
# `rusp build` embeds the encrypted files and gives the store a method
# per name the app reads (credentials.aws.access_key_id): compile_credentials.
module RuspCLI
  CREDENTIALS_GITATTRIBUTES = "config/credentials/*.yml.enc diff=rails_credentials\nconfig/credentials.yml.enc diff=rails_credentials\n"

  # The text of a new credentials file.
  #: (bool) -> String
  def self.credentials_template(secret)
    t = +"# smtp:\n#   user_name: my-smtp-user\n#   password: my-smtp-password\n#\n# aws:\n#   access_key_id: 123\n#   secret_access_key: 345\n"
    return t unless secret
    t << "\n# Used as the base secret for all message verifiers and encryptors, including the one protecting cookies.\n"
    t << "secret_key_base: #{Rusp::Credentials.generate_secret}\n"
    t
  end

  #: (Array[String]) -> void
  def self.credentials_command(argv)
    cmd = argv[0].to_s
    args = argv[1..].to_a.map(&:to_s)
    env = ""
    given = false
    enroll = false
    disenroll = false
    rest = [""]
    rest.pop
    i = 0
    while i < args.size
      a = args[i].to_s
      if a == "-e" || a == "--environment"
        env = args[i + 1].to_s
        given = true
        i += 1
      elsif a.start_with?("--environment=")
        env = a.delete_prefix("--environment=")
        given = true
      elsif a.start_with?("-e") && a.length > 2
        env = a.byteslice(2, a.bytesize - 2).to_s
        given = true
      elsif a == "--enroll"
        enroll = true
      elsif a == "--disenroll"
        disenroll = true
      else
        rest << a
      end
      i += 1
    end
    die("#{cmd}: -e needs an environment (e.g. -e production)") if given && env.empty?
    env = credentials_expand_env(env) if given
    env = Rusp::Credentials.env_name unless given
    case cmd
    when "credentials:edit" then credentials_edit(env, given)
    when "credentials:show" then credentials_show(env)
    when "credentials:fetch" then credentials_fetch(env, rest[0].to_s)
    when "credentials:keys" then credentials_keys(env)
    when "credentials:diff" then credentials_diff(rest[0].to_s, enroll, disenroll)
    else help("credentials:edit")
    end
  end

  # "prod" -> "production" (an environment of config/environments/ is taken as is).
  #: (String) -> String
  def self.credentials_expand_env(name)
    return name if File.exist?("config/environments/#{name}.rb")
    full = %w[production development test].find { |e| e.start_with?(name) }
    full.nil? ? name : full
  end

  # [content file, key file]: for `edit -e ENV`, ENV's own files; else the
  # ones the app reads in ENV.
  #: (String, bool) -> Array[String]
  def self.credentials_paths(env, own)
    if own
      f = ENV["RUSP_MASTER_KEY_FILE"].to_s
      return [Rusp::Credentials.env_content_path(env), f.empty? ? Rusp::Credentials.env_key_path(env) : f]
    end
    content = Rusp::Credentials.env_content_path(env)
    content = Rusp::Credentials::MAIN unless File.exist?(content)
    [content, Rusp::Credentials.key_path_for(content)]
  end

  # The key: the variable, else the key file ("" when neither).
  #: (String) -> String
  def self.credentials_key_value(key_path)
    k = Rusp::Credentials.env_key
    return k unless k.empty?
    File.exist?(key_path) ? File.read(key_path).strip : ""
  end

  #: (String) -> String
  def self.credentials_missing_key(key_path)
    "Missing encryption key to decrypt file with. Ask your team for your master key and write it to " \
      "#{key_path} or put it in the ENV['RAILS_MASTER_KEY'] (or RUSP_MASTER_KEY)."
  end

  # The decrypted text of a file, or the reason it cannot be read (and exit).
  #: (String, String) -> String
  def self.credentials_read(content, key)
    Rusp::Credentials.decrypt(File.read(content), key)
  rescue Rusp::CredentialsError => e
    die("Couldn't decrypt #{content}. Perhaps you passed the wrong key?") if e.message.start_with?("Couldn't decrypt")
    die("#{content}: #{e.message}")
  end

  # Writes the encrypted file (through a temporary file, then a rename).
  #: (String, String, String) -> void
  def self.credentials_write(content, plain, key)
    mkdir_p(File.dirname(content))
    tmp = content + ".tmp"
    File.write(tmp, Rusp::Credentials.encrypt(plain, key))
    File.rename(tmp, content)
  end

  # A new key in key_path (0600), kept out of git.
  #: (String) -> String
  def self.credentials_add_key(key_path)
    key = Rusp::Credentials.generate_key
    say "Adding #{key_path} to store the encryption key."
    say ""
    say "Save this in a password manager your team can access."
    say ""
    say "If you lose the key, no one, including you, can access anything encrypted with it."
    say ""
    credentials_write_key(key_path, key)
    credentials_ignore_key(key_path)
    key
  end

  # A key file, private from its creation: a new one is created mode 600
  # with O_EXCL (never through a file or a link already at the path); one
  # that replaces a key is written so beside it, then renamed over it.
  #: (String, String) -> void
  def self.credentials_write_key(key_path, key)
    mkdir_p(File.dirname(key_path))
    unless File.exist?(key_path) || File.symlink?(key_path)
      credentials_write_private(key_path, key)
      return
    end
    fresh = key_path + ".new"
    File.delete(fresh) if File.exist?(fresh) || File.symlink?(fresh)
    credentials_write_private(fresh, key)
    File.rename(fresh, key_path)
  end

  # A new file only its owner can read, from the moment it exists (written
  # first and chmod'ed after, a key or the decrypted credentials would sit
  # at the umask's mode, often world-readable, and stay so if the process
  # died in between). O_EXCL: it fails rather than write through an
  # existing file or a link planted at the path.
  #: (String, String) -> void
  def self.credentials_write_private(path, data)
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(data) }
  end

  # .gitignore gets "/<dir>/*.key" unless it already leaves the key out.
  #: (String) -> void
  def self.credentials_ignore_key(key_path)
    dir = File.dirname(key_path)
    pattern = "/#{dir}/*.key"
    unless File.exist?(".gitignore")
      say "IMPORTANT: Don't commit #{key_path}. Add this to your ignore file:"
      say pattern
      say ""
      return
    end
    gi = File.read(".gitignore")
    covered = gi.lines.any? do |l|
      t = l.strip
      t == pattern || t == "#{dir}/*.key" || t == "/#{key_path}" || t == key_path
    end
    return if covered
    say "Ignoring #{pattern} so it won't end up in Git history:"
    say ""
    File.write(".gitignore", gi + (gi.empty? || gi.end_with?("\n") ? "" : "\n") + "\n# Ignore key files for decrypting credentials and more.\n#{pattern}\n\n")
    status("append", ".gitignore")
    say ""
  end

  # rusp new: config/master.key and config/credentials.yml.enc with a secret_key_base.
  #: () -> void
  def self.credentials_new_app
    # RUSP_NEW_CREDENTIALS: a directory whose master.key and
    # credentials.yml.enc every new app gets instead of fresh ones, so two
    # apps generated alike are the same files (Rusp's test suites: their
    # builds are then served from the test build cache)
    fixed = ENV["RUSP_NEW_CREDENTIALS"].to_s
    if !fixed.empty? && File.file?(File.join(fixed, "master.key")) && File.file?(File.join(fixed, "credentials.yml.enc"))
      Dir.mkdir("config") unless Dir.exist?("config")
      File.binwrite(Rusp::Credentials::MASTER_KEY, File.binread(File.join(fixed, "master.key")))
      File.chmod(0o600, Rusp::Credentials::MASTER_KEY)
      File.binwrite(Rusp::Credentials::MAIN, File.binread(File.join(fixed, "credentials.yml.enc")))
      status("create", "config/master.key (keep it secret; it is in .gitignore)")
      status("create", "config/credentials.yml.enc")
      return
    end
    key = credentials_key_value(Rusp::Credentials::MASTER_KEY)
    if key.empty?
      key = Rusp::Credentials.generate_key
      credentials_write_key(Rusp::Credentials::MASTER_KEY, key)
      status("create", "config/master.key (keep it secret; it is in .gitignore)")
    end
    credentials_write(Rusp::Credentials::MAIN, credentials_template(true), key)
    status("create", "config/credentials.yml.enc")
  end

  # $VISUAL, else $EDITOR, as words ("code --wait" -> ["code", "--wait"]).
  #: () -> Array[String]
  def self.credentials_editor
    e = ENV["VISUAL"].to_s.strip
    e = ENV["EDITOR"].to_s.strip if e.empty?
    words = [""]
    words.pop
    cur = +""
    quote = ""
    started = false
    i = 0
    while i < e.length
      c = e[i].to_s
      if !quote.empty?
        if c == quote
          quote = ""
        elsif c == "\\" && quote == "\"" && i + 1 < e.length
          i += 1
          cur << e[i].to_s
        else
          cur << c
        end
      elsif c == "'" || c == "\""
        quote = c
        started = true
      elsif c == "\\" && i + 1 < e.length
        i += 1
        cur << e[i].to_s
        started = true
      elsif c == " " || c == "\t"
        words << cur.dup if started
        cur = +""
        started = false
      else
        cur << c
        started = true
      end
      i += 1
    end
    words << cur.dup if started
    words
  end

  #: (String, bool) -> void
  def self.credentials_edit(env, given)
    paths = credentials_paths(env, given)
    content = paths[0].to_s
    key_path = paths[1].to_s
    key = credentials_key_value(key_path)
    if key.empty?
      die(credentials_missing_key(key_path)) if File.exist?(content)
      key = credentials_add_key(key_path)
    end
    legacy = false
    if File.exist?(content)
      plain = credentials_read(content, key)
      legacy = Rusp::Credentials.legacy_key?(key)
      if legacy && !Rusp::Credentials.env_key.empty?
        die("#{content} is in the earlier format, under the 64-character key in #{Rusp::Credentials.env_key_name}. " \
            "Rewriting it takes a new 32-character key in #{key_path}: put the old key in #{key_path}, unset " \
            "#{Rusp::Credentials.env_key_name}, run rusp credentials:edit again, then deploy with the new key.")
      end
    else
      plain = credentials_template(!(given && (env == "development" || env == "test")))
      credentials_write(content, plain, key)
      say "Adding #{content} to store encrypted credentials."
      say ""
    end
    credentials_configure_diffing
    editor = credentials_editor
    if editor.empty?
      say "No $VISUAL or $EDITOR to open file in. Assign one like this:"
      say ""
      say "VISUAL=\"code --wait\" rusp credentials:edit#{given ? " -e #{env}" : ""}"
      say ""
      say "For editors that fork and exit immediately, it's important to pass a wait flag;"
      say "otherwise, the file will be saved immediately with no chance to edit."
      return
    end
    say "Editing #{content}..."
    edited = credentials_run_editor(editor, content, plain)
    if legacy
      # the earlier format: rewritten under a new key, in the current one
      key = Rusp::Credentials.generate_key
      credentials_write_key(key_path, key)
      credentials_write(content, edited, key)
      say "File encrypted and saved."
      status("update", "#{key_path}: a new key (#{content} is now in the current format, which takes a 32-character key).")
      say "              Deploy with the new key (RAILS_MASTER_KEY or RUSP_MASTER_KEY where the server reads it)."
    else
      credentials_write(content, edited, key) if edited != plain
      say "File encrypted and saved."
    end
    begin
      Rusp::Credentials.parse(edited)
    rescue Rusp::CredentialsError => e
      say "WARNING: Invalid YAML in '#{content}'."
      say ""
      say "  #{e.message}"
      say ""
      say "Your application will not be able to load '#{content}' until the error has been fixed."
    end
  end

  # The decrypted text through the editor: a private temporary copy
  # (credentials_write_private), removed on every way out -- the editor
  # failing, an exception, TERM or HUP while it runs (Ctrl-C and Ctrl-backslash
  # are the editor's own while it runs, as with system(3)). Answers the
  # edited text, or exits with "nothing saved".
  $rusp_cli_cred_signal = ""

  #: (Array[String], String, String) -> String
  def self.credentials_run_editor(editor, content, plain)
    mkdir_p("tmp")
    tmp = "tmp/#{Rusp::Credentials.generate_key[0, 12]}-#{File.basename(content, ".enc")}"
    $rusp_cli_cred_signal = ""
    trap("INT") { nil }
    trap("TERM") { $rusp_cli_cred_signal = "TERM" }
    unless windows_host? # (Windows has no SIGQUIT or SIGHUP)
      trap("QUIT") { nil }
      trap("HUP") { $rusp_cli_cred_signal = "HUP" }
    end
    ok = false
    edited = plain
    begin
      credentials_write_private(tmp, plain)
      ok = system(*editor, tmp)
      edited = File.read(tmp) if ok && File.exist?(tmp)
    ensure
      File.delete(tmp) if File.exist?(tmp) || File.symlink?(tmp)
    end
    die("Aborted changing file: nothing saved. (SIG#{$rusp_cli_cred_signal})") unless $rusp_cli_cred_signal.empty?
    die("Aborted changing file: nothing saved. (the editor, #{editor[0]}, failed)") unless ok
    edited
  end

  #: (String) -> String
  def self.credentials_plain(env)
    paths = credentials_paths(env, false)
    content = paths[0].to_s
    key_path = paths[1].to_s
    key = credentials_key_value(key_path)
    die("Missing '#{key_path}' to decrypt credentials. See `rusp credentials:help`.") if key.empty?
    die("File '#{content}' does not exist. Use `rusp credentials:edit` to change that.") unless File.exist?(content)
    credentials_read(content, key)
  end

  #: (String) -> void
  def self.credentials_show(env)
    text = credentials_plain(env)
    print text
    print "\n" unless text.empty? || text.end_with?("\n")
    $stdout.flush
  end

  #: (String, String) -> void
  def self.credentials_fetch(env, path)
    die("usage: rusp credentials:fetch PATH (e.g. aws.access_key_id)") if path.empty?
    t = credentials_tree(credentials_plain(env))
    die("Invalid or missing credential path: #{path}") unless t.kinds.key?(path)
    case t.kind(path)
    when "map", "list" then say credentials_inspect(t, path)
    when "nil" then say ""
    else say t.text(path)
    end
  end

  # A value as the YAML loader's Ruby object prints with #inspect:
  # {"access_key_id" => "AKIA", "port" => 5432}, ["a", 2], :sym, nil.
  #: (Rusp::CredentialTree, String) -> String
  def self.credentials_inspect(t, path)
    case t.kind(path)
    when "str" then t.text(path).inspect
    when "nil" then "nil"
    when "sym" then ":" + t.text(path)
    when "map"
      "{" + t.children(path + ".").map { |n| n.inspect + " => " + credentials_inspect(t, path + "." + n) }.join(", ") + "}"
    when "list"
      items = [""]
      items.pop
      k = 0
      while k < t.text(path).to_i
        items << credentials_inspect(t, path + "." + k.to_s)
        k += 1
      end
      "[" + items.join(", ") + "]"
    else t.text(path)
    end
  end

  #: (String) -> Rusp::CredentialTree
  def self.credentials_tree(text)
    Rusp::Credentials.tree(text)
  rescue Rusp::CredentialsError => e
    die(e.message)
  end

  #: (String) -> void
  def self.credentials_keys(env)
    credentials_parse(credentials_plain(env)).keys.sort.each { |k| say k }
  end

  #: (String) -> Hash[String, String]
  def self.credentials_parse(text)
    Rusp::Credentials.parse(text)
  rescue Rusp::CredentialsError => e
    die(e.message)
  end

  # ---- git diff of credentials ------------------------------------------------------

  #: () -> bool
  def self.credentials_diff_enrolled?
    File.exist?(".gitattributes") && File.read(".gitattributes").include?(CREDENTIALS_GITATTRIBUTES)
  end

  # rusp credentials:diff --enroll / --disenroll, or PATH: what git's
  # textconv runs on a credentials file (its text decrypted, or as it is
  # when it cannot be decrypted).
  #: (String, bool, bool) -> void
  def self.credentials_diff(path, enroll, disenroll)
    unless path.empty?
      env = credentials_env_of(path)
      key = credentials_key_value(Rusp::Credentials.key_path_for(env.empty? ? Rusp::Credentials::MAIN : Rusp::Credentials.env_content_path(env)))
      raw = File.exist?(path) ? File.read(path) : ""
      text = ""
      begin
        text = Rusp::Credentials.decrypt(raw, key) unless key.empty? || raw.strip.empty?
      rescue Rusp::CredentialsError
        text = ""
      end
      print(text.empty? ? raw : text)
      $stdout.flush
      return
    end
    if disenroll
      if credentials_diff_enrolled?
        left = File.read(".gitattributes").sub(CREDENTIALS_GITATTRIBUTES, "")
        if left.strip.empty?
          File.delete(".gitattributes")
        else
          File.write(".gitattributes", left)
        end
        say "Disenrolled project from credentials file diffing!"
      else
        say "Project is not enrolled in credentials file diffing."
      end
    end
    if enroll
      if credentials_diff_enrolled?
        say "Project is already enrolled in credentials file diffing."
      else
        ga = File.exist?(".gitattributes") ? File.read(".gitattributes") : ""
        File.write(".gitattributes", ga + (ga.empty? || ga.end_with?("\n") ? "" : "\n") + CREDENTIALS_GITATTRIBUTES)
        say "Enrolled project in credentials file diffing!"
        say ""
        say "Rusp will configure the Git diff driver for credentials when running `rusp credentials:edit`. See `rusp credentials:help` for more information."
      end
    end
    say "usage: rusp credentials:diff --enroll | --disenroll | PATH" unless enroll || disenroll
  end

  # The environment a credentials file belongs to ("" for the main one):
  # git hands textconv a temporary copy named after the file.
  #: (String) -> String
  def self.credentials_env_of(path)
    envs = Dir.glob("config/environments/*.rb").sort.map { |f| File.basename(f, ".rb") }
    env = envs.find { |e| path.end_with?("#{e}.yml.enc") }
    return env unless env.nil?
    m = path.match(%r{config/credentials/(.+)\.yml\.enc\z})
    m ? m[1].to_s : ""
  end

  # An enrolled project gets git's diff driver configured (it lives in
  # .git/config, which is not shared) when credentials are edited.
  #: () -> void
  def self.credentials_configure_diffing
    return unless credentials_diff_enrolled?
    return if system("git", "config", "--get", "diff.rails_credentials.textconv", out: File::NULL, err: File::NULL)
    cmd = File.exist?("bin/rusp") ? "bin/rusp credentials:diff" : "rusp credentials:diff"
    return unless system("git", "config", "diff.rails_credentials.textconv", cmd)
    say "Configured Git diff driver for credentials."
  end

  # ---- rusp build ------------------------------------------------------------------

  # What app code reads off the credentials:
  # Rusp.credentials.aws.access_key_id, Rails.application.credentials.api_key!.
  CREDENTIALS_CHAIN = /(?:\bRusp|\bRails\.application|\bApplication)\.credentials((?:\.[a-z_]\w*[!?]?)+)(\s*\[\s*[:"'])?/
  CREDENTIALS_ALIAS = /(@?[a-z_]\w*)\s*=\s*(?:Rusp|Rails\.application|(?:Rusp::|Rails::)?Application)\.credentials\s*$/
  CREDENTIALS_CALLS = /\A((?:\.[a-z_]\w*[!?]?)+)(\s*\[\s*[:"'])?/
  # Calls on the store itself, and names a generated method must not take
  # (Object's, and what queries and collections answer).
  CREDENTIALS_STORE_METHODS = %w[fetch dig key? keys to_h config section value! section! value?]
  CREDENTIALS_NOT_NAMES = %w[class send object_id hash freeze frozen? dup clone inspect to_s to_str to_sym to_i to_f to_a to_json
                             as_json display method methods tap then itself nil? is_a? kind_of? instance_of? respond_to?
                             equal? eql? extend p puts print raise format require load sleep loop exit abort system
                             catch throw lambda proc binding caller rand open select map flat_map sort sort_by values
                             group_by uniq compact reverse reject filter min max min_by max_by sum each_with_object inject
                             reduce partition zip tally include? first last count size length each where order group
                             limit offset joins find find_by pluck ids exists? empty? any? all? none? present? blank?
                             presence try in? initialize]
  # What a value (a String) answers: credentials.api_key.strip reads a value.
  CREDENTIALS_VALUE_CALLS = %w[to_s to_str to_i to_f to_sym present? blank? presence nil? empty? strip split length size
                               bytesize upcase downcase start_with? end_with? include? gsub sub match? chars bytes freeze
                               dup b force_encoding unpack1 then tap inspect lines delete_prefix delete_suffix chomp
                               squish encode unpack hash == tr each_char each_line]

  # The decrypted files the build can read (each whose key is here); the
  # second value says whether that was every embedded file, which typed
  # methods need.
  $rusp_cli_cred_complete = true

  #: () -> Array[Rusp::CredentialTree]
  def self.credentials_build_trees
    out = [Rusp::CredentialTree.new]
    out.pop
    $rusp_cli_cred_complete = true
    files = Dir.glob("config/credentials/*.yml.enc").sort
    files.unshift(Rusp::Credentials::MAIN) if File.exist?(Rusp::Credentials::MAIN)
    files.each do |f|
      key = Rusp::Credentials.key_for(f)
      if key.empty?
        $rusp_cli_cred_complete = false
        next
      end
      begin
        out << Rusp::Credentials.tree(Rusp::Credentials.decrypt(File.read(f), key))
      rescue Rusp::CredentialsError
        $rusp_cli_cred_complete = false
      end
    end
    out
  end

  # The kinds a path has in the files ("map", "int", ...).
  #: (Array[Rusp::CredentialTree], String) -> Array[String]
  def self.credentials_kinds_at(trees, path)
    out = [""]
    out.pop
    trees.each { |t| out << t.kind(path) if t.kinds.key?(path) }
    out
  end

  # The kinds every path ending in `name` has, in every file.
  #: (Array[Rusp::CredentialTree], String) -> Array[String]
  def self.credentials_kinds_of(trees, name)
    out = [""]
    out.pop
    trees.each do |t|
      t.kinds.each do |p, k|
        next unless p == name || p.end_with?("." + name)
        kk = k == "true" || k == "false" ? "bool" : k
        out << kk unless out.include?(kk)
      end
    end
    out
  end

  # name => "value" | "section" for each method app code calls on the
  # credentials (or a nested mapping of them).
  #: (Array[Rusp::CredentialTree]) -> Hash[String, String]
  def self.credentials_method_uses(trees)
    uses = { "" => "" }
    uses.delete("")
    chains = [["", ""]]
    chains.pop
    # (and the tests, and the code `rusp runner` was given)
    files = (Dir.glob("{app,config,lib,test}/**/*.rb") + Dir.glob("app/**/*.erb") + Dir.glob("#{gen_dir}/runner_script.rb")).sort
    files.each do |f|
      src = File.read(f)
      next unless src.include?("credentials")
      # `creds = Rails.application.credentials`, then creds.aws.access_key_id
      aliases = [""]
      aliases.pop
      src.scan(CREDENTIALS_ALIAS).each { |m| aliases << m[0].to_s unless aliases.include?(m[0].to_s) }
      src.lines.each do |line|
        next if line.lstrip.start_with?("#")
        line.scan(CREDENTIALS_CHAIN).each do |m|
          chains << [m[0].to_s, m[1].nil? ? "" : "["]
        end
        aliases.each do |name|
          at = line.index(name + ".")
          while at
            before = at > 0 ? line[at - 1].to_s : ""
            after = line[at + name.length, line.length - at - name.length].to_s
            m = after.match(CREDENTIALS_CALLS)
            chains << [m[1].to_s, m[2].nil? ? "" : "["] if m && !before.match?(/[\w.@:]/)
            at = line.index(name + ".", at + 1)
          end
        end
      end
    end
    return uses if chains.empty?
    chains.each do |pair|
      segs = pair[0].to_s.delete_prefix(".").split(".")
      bracket = !pair[1].to_s.empty?
      path = ""
      k = 0
      while k < segs.size
        seg = segs[k].to_s
        base = seg.delete_suffix("!").delete_suffix("?")
        break if CREDENTIALS_STORE_METHODS.include?(seg) || CREDENTIALS_NOT_NAMES.include?(seg) || CREDENTIALS_NOT_NAMES.include?(base)
        path = path.empty? ? base : path + "." + base
        known = credentials_kinds_at(trees, path)
        section = if known.include?("map")
                    true
                  elsif !known.empty?
                    false
                  elsif k + 1 >= segs.size
                    bracket
                  else
                    !CREDENTIALS_VALUE_CALLS.include?(segs[k + 1].to_s)
                  end
        section = false if seg.end_with?("?")
        uses[seg] = section || uses[seg] == "section" ? "section" : "value"
        break unless section
        k += 1
      end
    end
    uses
  end

  # A generated method's body. A name whose values are all one kind, in
  # every embedded file, gets a typed reader (String, Integer, Float,
  # bool); another reads credentials[name], whose value is typed at run time.
  #: (Array[Rusp::CredentialTree], String, String) -> String
  def self.credentials_method_body(trees, name, use)
    base = name.delete_suffix("!").delete_suffix("?")
    return "value?(#{base.dump})" if name.end_with?("?")
    kinds = $rusp_cli_cred_complete ? credentials_kinds_of(trees, base) : [""].first(0)
    one = kinds.size == 1 ? kinds[0].to_s : ""
    if name.end_with?("!")
      return "section!(#{base.dump})" if use == "section"
      return one == "str" ? "string_at!(#{base.dump})" : "value!(#{base.dump})"
    end
    return "section(#{base.dump})" if use == "section"
    case one
    when "str" then "string_at(#{base.dump})"
    when "int" then "integer_at(#{base.dump})"
    when "float" then "float_at(#{base.dump})"
    when "bool" then "bool_at(#{base.dump})"
    else "self[#{base.dump}]"
    end
  end

  # tmp/rusp/credentials.rb: the encrypted files (the key comes from the
  # environment or the key files at run time) and the store's methods.
  # Answers whether the app reads credentials.
  #: () -> bool
  # tmp/rusp/credentials_keys.txt: each path the credentials have and its
  # kind ("aws.access_key_id str"), never a value: what the language
  # server's checks hold `Rusp.credentials.aws.acess_key_id` against. Left
  # out when a file could not be read (the checks then say nothing).
  #: (Array[Rusp::CredentialTree]) -> void
  def self.credentials_write_keys(trees)
    path = "#{gen_dir}/credentials_keys.txt"
    unless $rusp_cli_cred_complete
      File.delete(path) if File.exist?(path)
      return
    end
    lines = [""].first(0)
    trees.each { |t| t.kinds.each { |k, v| lines << "#{k} #{v}" unless lines.include?("#{k} #{v}") } }
    File.write(path, lines.sort.join("\n") + "\n")
  end

  def self.compile_credentials
    envs = Dir.glob("config/credentials/*.yml.enc").sort
    main = File.exist?(Rusp::Credentials::MAIN)
    used = app_source_match?(/(?:\bRusp|\bRails\.application|\bApplication)\.credentials\b/)
    unless main || !envs.empty? || used
      File.delete("#{gen_dir}/credentials_keys.txt") if File.exist?("#{gen_dir}/credentials_keys.txt")
      return false
    end
    lib = File.join(RUSP_HOME, "lib")
    code = +"# Generated by `rusp build` from config/credentials.yml.enc and config/credentials/*.yml.enc. Do not edit.\n"
    code << "require_relative #{File.join(lib, "rusp/crypto/credentials").dump}\n"
    code << "Rusp::Credentials.embed(#{File.read(Rusp::Credentials::MAIN).strip.dump})\n" if main
    envs.each do |f|
      code << "Rusp::Credentials.embed_env(#{File.basename(f, ".yml.enc").dump}, #{File.read(f).strip.dump})\n"
    end
    trees = credentials_build_trees
    credentials_write_keys(trees)
    # the names as Symbols (credentials.keys, to_h, :symbol values)
    names = [""]
    names.pop
    trees.each do |t|
      t.kinds.each do |p, k|
        p.split(".").each { |seg| names << seg unless seg.match?(/\A\d+\z/) || names.include?(seg) }
        names << t.text(p) if k == "sym" && !names.include?(t.text(p))
      end
    end
    code << "Rusp::Credentials.symbols({ #{names.sort.map { |n| "#{n.dump} => :#{n.dump}" }.join(", ")} })\n" unless names.empty?
    uses = credentials_method_uses(trees)
    unless uses.empty?
      code << "\nmodule Rusp\n  class CredentialStore\n"
      uses.keys.sort.each do |name|
        code << "    def #{name}\n      #{credentials_method_body(trees, name, uses[name].to_s)}\n    end\n\n"
      end
      code = code.chomp + "  end\nend\n"
    end
    File.write("#{gen_dir}/credentials.rb", code)
    true
  end
end
