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

  #: (String, String) -> void
  def self.credentials_write_key(key_path, key)
    mkdir_p(File.dirname(key_path))
    File.write(key_path, key)
    File.chmod(0o600, key_path)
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
    say "      append  .gitignore"
    say ""
  end

  # rusp new: config/master.key and config/credentials.yml.enc with a secret_key_base.
  #: () -> void
  def self.credentials_new_app
    key = credentials_key_value(Rusp::Credentials::MASTER_KEY)
    if key.empty?
      key = Rusp::Credentials.generate_key
      credentials_write_key(Rusp::Credentials::MASTER_KEY, key)
      say "      create  config/master.key (keep it secret; it is in .gitignore)"
    end
    credentials_write(Rusp::Credentials::MAIN, credentials_template(true), key)
    say "      create  config/credentials.yml.enc"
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
    mkdir_p("tmp")
    tmp = "tmp/#{Rusp::Credentials.generate_key[0, 12]}-#{File.basename(content, ".enc")}"
    File.write(tmp, plain)
    File.chmod(0o600, tmp)
    ok = system(*editor, tmp)
    edited = File.exist?(tmp) ? File.read(tmp) : plain
    File.delete(tmp) if File.exist?(tmp)
    die("Aborted changing file: nothing saved. (the editor, #{editor[0]}, failed)") unless ok
    if legacy
      # the earlier format: rewritten under a new key, in the current one
      key = Rusp::Credentials.generate_key
      credentials_write_key(key_path, key)
      credentials_write(content, edited, key)
      say "File encrypted and saved."
      say "      update  #{key_path}: a new key (#{content} is now in the current format, which takes a 32-character key)."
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
    data = credentials_parse(credentials_plain(env))
    v = data[path]
    unless v.nil?
      say v
      return
    end
    lead = path + "."
    under = data.keys.select { |k| k.start_with?(lead) }.sort
    die("Invalid or missing credential path: #{path}") if under.empty?
    under.each { |k| say "#{k.delete_prefix(lead)}: #{data[k]}" }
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
    return if system("sh", "-c", "git config --get diff.rails_credentials.textconv >/dev/null 2>&1")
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

  # The decrypted values the build can read (every file whose key is
  # here), to tell a nested mapping from a value; {} without keys.
  #: () -> Hash[String, String]
  def self.credentials_build_data
    out = { "" => "" }
    out.delete("")
    files = Dir.glob("config/credentials/*.yml.enc").sort
    files.unshift(Rusp::Credentials::MAIN) if File.exist?(Rusp::Credentials::MAIN)
    files.each do |f|
      key = Rusp::Credentials.key_for(f)
      next if key.empty?
      begin
        Rusp::Credentials.parse(Rusp::Credentials.decrypt(File.read(f), key)).each { |k, v| out[k] = v }
      rescue Rusp::CredentialsError
        nil
      end
    end
    out
  end

  # name => "value" | "section" for each method app code calls on the
  # credentials (or a nested mapping of them).
  #: () -> Hash[String, String]
  def self.credentials_method_uses
    uses = { "" => "" }
    uses.delete("")
    chains = [["", ""]]
    chains.pop
    # (and the tests, and the code `rusp runner` was given)
    files = (Dir.glob("{app,config,lib,test}/**/*.rb") + Dir.glob("app/**/*.erb") + Dir.glob("build/runner_script.rb")).sort
    files.each do |f|
      src = File.read(f)
      next unless src.include?("credentials")
      # `creds = Rails.application.credentials`, then creds.aws.access_key_id
      aliases = [""]
      aliases.pop
      src.scan(CREDENTIALS_ALIAS).each { |m| aliases << m[0].to_s unless aliases.include?(m[0].to_s) }
      src.lines.each_with_index do |line, n|
        next if line.lstrip.start_with?("#")
        if line.match?(/credentials\[\s*:\w+\s*\]\s*\[/)
          $stderr.puts "rusp: #{f}:#{n + 1}: credentials[:a][:b] has no value at [:a] (a nested mapping): write credentials.dig(:a, :b) or credentials.a[:b]"
        end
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
    data = credentials_build_data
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
        lead = path + "."
        section = if data.key?(path)
                    false
                  elsif data.keys.any? { |p| p.start_with?(lead) }
                    true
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

  # build/credentials.rb: the encrypted files (the key comes from the
  # environment or the key files at run time) and the store's methods.
  # Answers whether the app reads credentials.
  #: () -> bool
  def self.compile_credentials
    envs = Dir.glob("config/credentials/*.yml.enc").sort
    main = File.exist?(Rusp::Credentials::MAIN)
    used = app_source_match?(/(?:\bRusp|\bRails\.application|\bApplication)\.credentials\b/)
    return false unless main || !envs.empty? || used
    lib = File.join(RUSP_HOME, "lib")
    code = +"# Generated by `rusp build` from config/credentials.yml.enc and config/credentials/*.yml.enc. Do not edit.\n"
    code << "require_relative #{File.join(lib, "rusp/crypto/credentials").dump}\n"
    code << "Rusp::Credentials.embed(#{File.read(Rusp::Credentials::MAIN).strip.dump})\n" if main
    envs.each do |f|
      code << "Rusp::Credentials.embed_env(#{File.basename(f, ".yml.enc").dump}, #{File.read(f).strip.dump})\n"
    end
    uses = credentials_method_uses
    unless uses.empty?
      code << "\nmodule Rusp\n  class CredentialStore\n"
      uses.keys.sort.each do |name|
        base = name.delete_suffix("!").delete_suffix("?")
        body = if name.end_with?("?")
                 "value?(#{base.dump})"
               elsif name.end_with?("!")
                 uses[name] == "section" ? "section!(#{base.dump})" : "value!(#{base.dump})"
               else
                 uses[name] == "section" ? "section(#{base.dump})" : "self[#{base.dump}]"
               end
        code << "    def #{name}\n      #{body}\n    end\n\n"
      end
      code = code.chomp + "  end\nend\n"
    end
    File.write("build/credentials.rb", code)
    true
  end
end
