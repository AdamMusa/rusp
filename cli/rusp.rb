# The `rusp` command: project generator, code generators and build tool.
# It is plain Ruby, run by the machine's own Ruby (the gem's launcher,
# exe/rusp, or bin/rusp in a clone); only the apps it builds are compiled,
# by Spinel.
#
#   rusp new blog
#   rusp generate scaffold Post title:string body:text published:boolean
#   rusp generate model Comment post:references body:text
#   rusp generate controller Pages home about
#   rusp build            # -> bin/<app>, one self-contained executable
#   rusp server           # build, then run in development mode
#   rusp test             # compile and run test/**/*_test.rb
#   rusp routes | rusp db:migrate | rusp db:rollback | rusp doctor
#   rusp help COMMAND     # every command
# RUSP_HOME, SPINEL, RUSP_VERSION, RUSP_CACHE_DIR and RUSP_CLI: read from
# the environment the launcher sets (cli/portable_config.rb), or cli/config.rb
# from cli/build.sh in a clone.
if ENV["RUSP_HOME"].to_s.empty?
  require_relative "config" unless defined?(RUSP_HOME)
else
  require_relative "portable_config"
end
require_relative "lsp_launch" # `rusp lsp` from an editor: the recorded server, exec'd before the rest loads
# Every file the command reads (the app's sources, templates, config) is
# UTF-8, whatever the locale says: under LANG=C (CI, a bare shell, cron) Ruby
# would read them as US-ASCII, and a non-ASCII character would stop a regexp.
Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = nil
# Windows: Ruby writes a file opened as text with CRLF line ends. What the
# command writes (the app's files, bin/ scripts MSYS2's sh runs, the
# sources and C it hands Spinel) is written as it is, LF, as on every
# other system; files are still read as text there (a CRLF source reads
# as LF).
if RUBY_PLATFORM.match?(/mingw|mswin/)
  module RuspWriteAsIs
    # mode with "b" (binary: no newline translation) when it writes
    def self.mode(m)
      if m.is_a?(String)
        return m if m.match?(/[bt]/) || !m.match?(/\A[wa]|\+/)
        m[0] + "b" + m[1..].to_s
      elsif m.is_a?(Integer) && (m & (File::WRONLY | File::RDWR)) != 0
        m | File::BINARY
      else
        m
      end
    end

    module Write
      def write(name, data, *rest, **opts)
        opts[:mode] = RuspWriteAsIs.mode(opts[:mode] || "w") if rest.empty?
        super(name, data, *rest, **opts)
      end
    end

    module Open
      def open(name, *rest, **opts, &blk)
        if rest.empty?
          opts[:mode] = RuspWriteAsIs.mode(opts[:mode]) if opts.key?(:mode)
        else
          rest = [RuspWriteAsIs.mode(rest[0]), *rest[1..]]
        end
        super(name, *rest, **opts, &blk)
      end

      def new(name, *rest, **opts, &blk)
        if rest.empty?
          opts[:mode] = RuspWriteAsIs.mode(opts[:mode]) if opts.key?(:mode)
        else
          rest = [RuspWriteAsIs.mode(rest[0]), *rest[1..]]
        end
        super(name, *rest, **opts, &blk)
      end
    end
  end
  File.singleton_class.prepend(RuspWriteAsIs::Write)
  File.singleton_class.prepend(RuspWriteAsIs::Open)
end
$rusp_t0 ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) # (the launcher sets it at its first line)
$rusp_nested = !ENV["RUSP_NESTED"].to_s.empty? # run by another rusp command (self_command), which says the time
# when this command started, for the programs it runs (rusp console's "ready in")
ENV["RUSP_STARTED_AT"] = (Time.now.to_f - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - $rusp_t0)).to_s unless $rusp_nested
autoload :YAML, "yaml" # config/*.yml at build time, loaded by the commands that read one
module RuspCLI
  # Where the rusp command writes an app's generated sources, stamps and
  # development binary: tmp/rusp/ (git-ignored with the rest of tmp/). An
  # app has no build/ folder: `rusp build`'s one visible output is bin/<app>.
  GEN_DIR = "tmp/rusp"

  #: () -> String
  def self.gen_dir
    GEN_DIR
  end
end
require_relative "app_root" # where the app is: a command run inside it moves to its folder
require_relative "host" # Rusp::Digest, Base64, SecureRandom, Crypto on Ruby's standard library
require_relative "../lib/rusp/crypto/credentials"
require_relative "../lib/rusp/telemetry/events"
require_relative "../lib/rusp/support/error_pages" # public/404.html and the rest (rusp new, rusp check --fix)
require_relative "stubs" # what a new controller, view and route say (rusp generate, and rusp lsp's quick fixes)
require_relative "ui" # how every command prints: status lines, colour, errors
require_relative "devloop" # rusp server: the browser's error page and live reload, the checks on each change

module RuspCLI
  CONTENT_TYPES = {
    ".css" => "text/css; charset=utf-8", ".js" => "text/javascript; charset=utf-8",
    ".html" => "text/html; charset=utf-8", ".txt" => "text/plain; charset=utf-8",
    ".json" => "application/json", ".svg" => "image/svg+xml", ".png" => "image/png",
    ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".gif" => "image/gif",
    ".ico" => "image/x-icon", ".webp" => "image/webp", ".woff2" => "font/woff2",
    ".map" => "application/json", ".xml" => "application/xml", ".pdf" => "application/pdf",
    ".mp3" => "audio/mpeg", ".mp4" => "video/mp4", ".webm" => "video/webm", ".woff" => "font/woff",
    ".avif" => "image/avif", ".wasm" => "application/wasm", ".mjs" => "text/javascript; charset=utf-8"
  }

  def self.say(msg)
    return if $rusp_say_mute # (rusp convert: a step's own lines, unless --verbose)
    $rusp_out_lock.synchronize do
      $stdout.print "\r\e[2K" if $rusp_spinner_on # (a spinner's line is cleared first: it redraws below)
      puts msg
      $stdout.flush
    end
  end

  # Stops an app command run outside any app (RuspAppRoot.enter moved a
  # command run inside one to its folder).
  def self.need_app!
    die(RuspAppRoot.missing(Dir.pwd)) unless File.exist?("config/routes.rb")
  end

  def self.die(msg)
    error_msg(msg) # red, with any further line (usage, hint) dimmed (cli/ui.rb)
    check_record_die(msg) # `rusp build --check` (cli/check.rb)
    exit(1)
  end

  def self.write(path, content, force: false)
    return if gen_skipped?(path) # rusp new --skip-docker, rusp generate --skip-test... (cli/commands.rb)
    existed = File.exist?(path)
    if existed && File.read(path) == content
      status("identical", path)
      return
    end
    if existed && !force && !$rusp_gen_force
      if $rusp_gen_keep || !%w[generate g].include?($rusp_cli_cmd)
        status("skip", "#{path} (exists)")
      else
        status("conflict", path)
        $rusp_gen_conflicts << path
      end
      return
    end
    mkdir_p(File.dirname(path))
    File.write(path, content)
    status(existed ? "force" : "create", path)
  end

  def self.mkdir_p(dir)
    return if dir.empty? || dir == "." || Dir.exist?(dir)
    mkdir_p(File.dirname(dir))
    Dir.mkdir(dir)
  end

  # ---- names -------------------------------------------------------------------

  def self.underscore(s)
    s.gsub(/([a-z\d])([A-Z])/, "\\1_\\2").gsub("::", "/").downcase
  end

  def self.camelize(s)
    s.split("/").map { |p| p.split("_").map(&:capitalize).join }.join("::")
  end

  IRREGULAR = { "person" => "people", "man" => "men", "woman" => "women", "child" => "children", "mouse" => "mice",
                "ox" => "oxen", "shelf" => "shelves", "leaf" => "leaves", "half" => "halves", "wolf" => "wolves",
                "knife" => "knives", "life" => "lives", "wife" => "wives", "thief" => "thieves", "status" => "statuses",
                "bus" => "buses", "alias" => "aliases", "quiz" => "quizzes", "index" => "indices", "matrix" => "matrices",
                "vertex" => "vertices", "datum" => "data", "medium" => "media", "analysis" => "analyses", "crisis" => "crises" }

  def self.pluralize(w)
    i = w.rindex("_")
    last = i ? w[(i + 1)..].to_s : w
    head = i ? w[0, i + 1].to_s : ""
    IRREGULAR.each { |s, p| return head + p if last == s }
    IRREGULAR.each { |_s, p| return w if last == p }
    if w.end_with?("y") && !"aeiou".include?(w[w.length - 2].to_s) then w[0, w.length - 1] + "ies"
    elsif w.end_with?("s") then w
    elsif w.end_with?("x") || w.end_with?("ch") || w.end_with?("sh") then w + "es"
    else w + "s"
    end
  end

  def self.humanize(s)
    s.delete_suffix("_id").tr("_", " ").capitalize
  end

  # ---- ERB -> Ruby -------------------------------------------------------------

  # Block helpers whose `do ... end` body is captured from the output buffer:
  # `<%= render "card" do %>`, `<% content_for :title do %>`, `<% cache @post do %>`.
  # The compiler passes the buffer (`__o`) as the first argument.
  BLOCK_HELPERS = {
    "render" => "view_render_block", "content_for" => "content_for_block", "cache" => "cache_block",
    "turbo_frame_tag" => "turbo_frame_tag_block", "link_to" => "link_to_block",
    "content_tag" => "content_tag_block", "slot" => "slot_block", "button_tag" => "button_tag_block",
    "capture" => "capture_block"
  }
  # Per model, what a streamed template loop may read (compile_attributes
  # fills it, stream_views reads it): "Model|col:slot:bool;...|assoc:Target;...".
  STREAM_FACTS = [""]
  # The C functions of compiled streamed rows (stream_loop), for tmp/rusp/views.rb.
  STREAM_ROWS = [""]
  # The column-list constants of the streamed loops (RuspRows::RS<k>_*).
  STREAM_CONSTS = [""]
  # Per compiled row, how many loop invariants it takes (stream_loop).
  STREAM_ROW_ARGS = [""]
  # The next relation site number (gen_relation_sites).
  RELATION_SITES = [0]
  # Of those, the ones that make sense in a non-output tag (`<% ... do %>`).
  STATEMENT_BLOCK_HELPERS = %w[content_for cache slot]
  RUBY_WORDS = %w[if unless else elsif end do while until for in and or not then case when begin rescue ensure
                  return yield self nil true false def class module super next break redo retry defined? alias undef
                  __o __content locals local_assigns]
  # Render options that are never partial locals.
  RENDER_OPTIONS = %w[partial collection locals object as layout status content_type json html plain body location
                      spacer_template formats template cached target targets method]

  # Rewrites one Ruby snippet from a template, outside string literals:
  #   render ...        -> view_render ...   (partials with locals, collections, components)
  #   yield / yield :x  -> layout content / rusp_yield(:x)   (content_for, slots)
  #   t(".key")         -> t("posts.index.key")               (lazy lookup, resolved now)
  #   tag(:br)          -> rusp_tag_legacy(:br)              (tag.div stays the builder)
  # and collects the bare identifiers it reads (for partial locals).
  def self.rewrite_code(code, kind, scope, idents)
    out = +""
    i = 0
    n = code.length
    while i < n
      c = code[i].to_s
      if c == "\"" || c == "'"
        j = i + 1
        while j < n && code[j].to_s != c
          j += 1 if code[j].to_s == "\\"
          j += 1
        end
        out << code[i, j - i + 1].to_s
        i = j + 1
      elsif c.match?(/[a-z_]/)
        j = i
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        j += 1 if j < n && (code[j].to_s == "?" || code[j].to_s == "!") && code[j + 1].to_s != "="
        word = code[i, j - i].to_s
        prev = i > 0 ? code[i - 1].to_s : ""
        rest = code[j, n - j].to_s
        bare = !prev.match?(/[\w.@$:]/) && !(rest.start_with?(":") && !rest.start_with?("::"))
        if !bare
          out << word
        elsif word == "render"
          out << "view_render"
        elsif word == "yield"
          if rest.match?(/\A\s*[(:]/)
            out << "rusp_yield"
          elsif kind == "layout"
            out << "Rusp.raw(__content)"
          else
            out << "rusp_yield(nil)"
          end
        elsif word == "t" && !scope.empty? && (m = rest.match(/\A(\(\s*|\s+)(["'])\./))
          out << "t" << m[1].to_s << m[2].to_s << scope << "."
          j += m[0].to_s.length
        elsif word == "tag" && rest.match?(/\A(\(\s*|\s+):\w/)
          out << "rusp_tag_legacy"
        else
          out << word
          idents << word unless rest.start_with?("(") || idents.include?(word)
        end
        i = j
      elsif c == "@" || c == "$" || c == ":"
        # an ivar, global or symbol: copy its name as is
        j = i + 1
        j += 1 if c == ":" && code[j].to_s == ":"
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        out << code[i, j - i].to_s
        i = j
      elsif c == "#"
        out << code[i, n - i].to_s # a comment to the end of the snippet
        i = n
      else
        out << c
        i += 1
      end
    end
    out
  end

  # Compiles one template to the body of a method that appends to `__o`.
  # <%= %> escapes (unless the value is SafeString),
  # <%== %> does not, <%# %> is a comment, -%> eats the newline after it.
  # `<%= helper ... do |f| %>` becomes `helper(__o, ...) do |f|`, so block
  # helpers (form_with) write straight into the buffer. `kind` is one of
  # view, layout, partial, live, component; text templates (`.text.erb`)
  # do not escape.
  def self.compile_erb(src, path, kind = "view", scope = "", text = false, idents = [])
    out = +""
    opened = [""].first(0) # the blocks the tags opened: "wrap" (an app's block helper) or "block"
    pos = 0
    n = src.length
    lineno = 1
    while pos < n
      open_at = src.index("<%", pos)
      text_part = open_at ? src[pos, open_at - pos] : src[pos..]
      text_part = text_part.to_s
      out << "    __o << #{text_part.dump}\n" unless text_part.empty?
      lineno += text_part.count("\n")
      break unless open_at
      close_at = src.index("%>", open_at + 2)
      die("#{path}:#{lineno}: unclosed <%") unless close_at
      tag = src[open_at + 2, close_at - open_at - 2].to_s
      trim = tag.end_with?("-")
      tag = tag[0, tag.length - 1] if trim
      tag_line = lineno
      lineno += tag.count("\n")
      if tag.start_with?("#")
        # comment
      elsif tag.start_with?("==")
        out << "    __o << (#{view_expr(rewrite_code(tag[2..].to_s.strip, kind, scope, idents))}).to_s\n"
      elsif tag.start_with?("=")
        code = tag[1..].to_s.strip
        block = compile_block_helper(code, kind, scope, idents, path, tag_line, false)
        if !block.empty?
          opened << (block.start_with?(APP_BLOCK_HELPER) ? "wrap" : "block")
          out << block.delete_prefix(APP_BLOCK_HELPER)
        elsif code == "yield" && kind == "layout"
          out << "    __o << __content\n"
        elsif text
          out << "    __o << (#{view_expr(rewrite_code(code, kind, scope, idents))}).to_s\n"
        else
          # (parenthesized: `f.label :name` is a command call, which Ruby
          # takes only as a call's sole argument)
          out << "    Rusp.out_into(__o, (#{view_expr(rewrite_code(code, kind, scope, idents))}))\n"
        end
      else
        code = (tag.start_with?("-") ? tag[1..].to_s : tag).strip
        block = compile_block_helper(code, kind, scope, idents, path, tag_line, true)
        if code.match?(/\Aend\b/) && opened.pop == "wrap"
          out << "    #{rewrite_code(code, kind, scope, idents).sub(/\Aend\b/, "end))")}\n" # (closes Rusp.out_into(__o, (helper(...) do)
        else
          opened << "block" if !block.empty? || erb_opens_block?(code)
          out << "    $rusp_view_out = __o\n" if code.match?(/\bcapture\b/) # (x = capture do: the buffer it reads)
          out << (block.empty? ? "    #{rewrite_code(code, kind, scope, idents)}\n" : block)
        end
      end
      pos = close_at + 2
      pos += 1 if trim && src[pos] == "\n"
      pos += 2 if trim && src[pos, 2] == "\r\n"
    end
    out
  end

  # An output tag's expression for the wrapper around it: one that spans
  # lines ends on a line of its own (a heredoc's terminator must stand
  # alone: <%= markdown(<<~MD) %> ... MD).
  #: (String) -> String
  def self.view_expr(rc)
    rc.include?("\n") ? rc + "\n    " : rc
  end

  # `helper args do |x|` / `recv.helper(args) do |x|` -> a call that gets the
  # output buffer first. Answers "" when `code` is not such a block call.
  def self.compile_block_helper(code, kind, scope, idents, path, line, statement)
    m = code.match(/\A(?:([a-z_]\w*)\.)?([a-z_]\w*[?!]?)(.*?)\s+do\s*(\|[^|]*\|)?\z/m)
    return "" unless m
    recv = m[1].to_s
    name = m[2].to_s
    args = m[3].to_s.strip
    if args.start_with?("(") && args.end_with?(")") && view_outer_parens?(args)
      args = args[1, args.length - 2].to_s.strip
    end
    params = m[4].to_s
    if statement
      return "" unless recv.empty? && STATEMENT_BLOCK_HELPERS.include?(name)
    end
    args = rewrite_code(args, kind, scope, idents)
    if name == "cache" && recv.empty?
      # the template and line make two `cache @post` blocks distinct
      site = "#{path.delete_prefix("app/")}:#{line}"
      return "    cache_block(__o, #{site.dump}#{args.empty? ? "" : ", " + args}) do #{params}\n"
    end
    if recv.empty? && !statement && !BLOCK_HELPERS.key?(name) && !buffer_helpers.include?(name)
      # a helper of the app's own (it captures the block and
      # answers the HTML): its answer is written, the buffer is the one its
      # capture reads; compile_erb closes the call at the block's `end`
      return "#{APP_BLOCK_HELPER}    $rusp_view_out = __o\n    Rusp.out_into(__o, (#{name}(#{args}) do #{params}\n"
    end
    call = if recv == "tag" then "tag_block(__o, :#{name}#{args.empty? ? "" : ", " + args})"
           elsif !recv.empty? then "#{recv}.#{name}(__o#{args.empty? ? "" : ", " + args})"
           else "#{BLOCK_HELPERS[name] || name}(__o#{args.empty? ? "" : ", " + args})"
           end
    "    #{call} do #{params}\n"
  end

  # Marks compile_block_helper's answer for a block helper of the app's own.
  APP_BLOCK_HELPER = "\u0001app-block-helper\u0001"

  # The helpers that take the output buffer first (`def form_with(__o, ...)`):
  # Rusp's own, and any an app writes that way.
  $rusp_cli_buffer_helpers = [""].first(0)
  $rusp_cli_buffer_helpers_read = ""

  #: () -> Array[String]
  # A source file's text, read once per process while it stays the same
  # file (its size and time): a build's detections (helpers, parking,
  # Turbo Streams, core extensions, controller scans...) each read the
  # app's files again. A copy each time: a caller may change its String.
  $rusp_cli_src_memo = {}

  #: (String) -> String
  def self.src_read(f)
    st = File.stat(f)
    key = "#{st.size} #{st.mtime.to_f}"
    hit = $rusp_cli_src_memo[f]
    return hit[1].dup if hit && hit[0] == key
    text = File.read(f, encoding: "UTF-8")
    $rusp_cli_src_memo[f] = [key, text]
    text.dup
  end

  BUFFER_HELPER_DEF = /\bdef\s+(?:self\.)?([a-z_]\w*[?!]?)\s*\(\s*__o\b/

  def self.buffer_helpers
    here = Dir.pwd
    return $rusp_cli_buffer_helpers if $rusp_cli_buffer_helpers_read == here
    $rusp_cli_buffer_helpers_read = here
    names = [""].first(0)
    # Rusp's own files (hundreds; the same from one build to the next): their
    # helper names kept in the cache beside each file's size and time,
    # read again only for a file that changed. The app's are read each time.
    memo_path = File.join(RUSP_CACHE_DIR, "buffer_helpers.txt")
    memo = {}
    if File.exist?(memo_path)
      File.read(memo_path).each_line do |l|
        f, key, list = l.chomp.split("\t", 3)
        memo[f.to_s] = [key.to_s, list.to_s]
      end
    end
    changed = false
    Dir.glob(File.join(RUSP_HOME, "{lib,gems}/**/*.rb")).each do |f|
      st = File.stat(f)
      key = "#{st.size} #{st.mtime.to_f}"
      hit = memo[f]
      unless hit && hit[0] == key
        found = File.read(f).scan(BUFFER_HELPER_DEF).map { |x| x[0].to_s }
        hit = [key, found.join(" ")]
        memo[f] = hit
        changed = true
      end
      hit[1].split.each { |n| names << n }
    end
    if changed
      begin
        mkdir_p(File.dirname(memo_path))
        File.write(memo_path + ".new", memo.map { |f, (k, list)| "#{f}\t#{k}\t#{list}\n" }.join)
        File.rename(memo_path + ".new", memo_path)
      rescue SystemCallError
        nil # (a read-only cache: read again next time)
      end
    end
    (app_glob("app/helpers/**/*.rb") + Dir.glob("lib/**/*.rb")).each do |f|
      File.read(f).scan(BUFFER_HELPER_DEF).each { |x| names << x[0].to_s }
    end
    $rusp_cli_buffer_helpers = names.uniq
  end

  # Does a template's code tag open a block its own `end` closes
  # (`items.each do |i|`, `if x`)? (compile_erb matches the `end`s of the
  # app's block helpers.)
  #: (String) -> bool
  def self.erb_opens_block?(code)
    return false if code.match?(/\bend\b/)
    code.match?(/\bdo\s*(\|[^|]*\|)?\z/) || code.match?(/\A(if|unless|case|while|until|for|begin)\b/)
  end

  # Every module of app/helpers (ApplicationHelper, PostsHelper, ...), in
  # file name order (every helper module in every view).
  #: () -> Array[String]
  def self.app_helper_modules
    out = [""].first(0)
    ruby_files("app/helpers").sort_by { |f| app_rel(f) }.each do |f|
      lower_constants(File.read(f).lines).each do |c|
        n = c[0].to_s
        out << n if n.end_with?("Helper") && !out.include?(n) && File.read(f).match?(/^\s*module\s+(::)?#{Regexp.escape(n.split("::").last.to_s)}\b/)
      end
    end
    out
  end

  # ApplicationController's class line with every app/helpers module
  # included (`class ApplicationController < ActionController::Base; include
  # ApplicationHelper; include PostsHelper`): every view can
  # call every helper, and an app's helper wins over a built-in one of the
  # same name. Line for line.
  #: (String) -> String
  def self.include_app_helpers(src)
    mods = app_helper_modules
    return src if mods.empty?
    done = false
    out = +""
    src.each_line do |line|
      if !done && line.match?(/\A\s*class\s+ApplicationController\s*<\s*[\w:]+\s*(#.*)?\n?\z/)
        out << line.sub(/\s*(#.*)?\n?\z/, "") << "; " << mods.map { |m| "include #{m}" }.join("; ") << "\n"
        done = true
      else
        out << line
      end
    end
    out
  end

  # Is "(...)" one group: the paren that opens it closes at the end
  # (`(a, f(b))` yes, `(a) + (b)` no)? Quoted text is skipped.
  #: (String) -> bool
  def self.view_outer_parens?(s)
    depth = 0
    q = ""
    i = 0
    while i < s.length
      c = s[i].to_s
      if !q.empty?
        q = "" if c == q && s[i - 1].to_s != "\\"
      elsif c == "\"" || c == "'"
        q = c
      elsif c == "("
        depth += 1
      elsif c == ")"
        depth -= 1
        return i == s.length - 1 if depth == 0
      end
      i += 1
    end
    false
  end

  def self.method_suffix(name)
    name.gsub(/[^a-zA-Z0-9]/, "_")
  end

  # Every key any `render`, `locals:`, turbo stream or broadcast call in the
  # app passes, so partials can read them as local variables.
  def self.local_keys
    keys = []
    files = app_glob("app/**/*.erb") + app_glob("app/**/*.rb")
    files.each do |f|
      File.read(f).each_line do |line|
        next unless line.match?(/\brender\b|locals:|turbo_stream\.|broadcast_\w+|\bcomponent\b/)
        line.scan(/(?<![:\w])([a-z_]\w*):(?!:)/).each do |k|
          key = k[0].to_s
          keys << key unless keys.include?(key) || RENDER_OPTIONS.include?(key) || RUBY_WORDS.include?(key)
        end
        line.scan(/\bas:\s*:(\w+)/).each { |k| keys << k[0].to_s unless keys.include?(k[0].to_s) }
      end
    end
    keys
  end

  # Strict locals: `<%# locals: (title:, compact: false) -%>`
  # -> [["title", nil], ["compact", "false"]]
  def self.declared_locals(src)
    m = src.match(/<%#\s*locals:\s*\((.*?)\)\s*-?%>/m)
    return [] unless m
    m[1].to_s.split(",").map do |part|
      kv = part.split(":", 2)
      d = kv[1].to_s.strip
      [kv[0].to_s.strip, d.empty? ? nil : d]
    end.select { |kv| !kv[0].to_s.empty? }
  end

  # app/views/**.{html,text,turbo_stream}.erb -> tmp/rusp/views.rb. Every
  # template becomes a method on Rusp::Controller; the build also writes the
  # dispatch methods (`rusp_view`, `rusp_partial`, `rusp_layout`) as plain
  # `case` statements over the template names.
  def self.compile_views
    # folder by folder (the app's first): a template another folder has too
    # (an integration's default view) is the app's
    files = [""].first(0)
    seen_views = [""].first(0)
    app_roots.each do |r|
      Dir.glob(File.join(r, "views/**/*.erb")).sort.each do |f|
        rel_key = app_rel(f)
        next if seen_views.include?(rel_key)
        seen_views << rel_key
        files << f
      end
    end
    keys = local_keys
    code = +"# Generated by `rusp build` from app/views. Do not edit.\n"
    code << "class Rusp::Controller\n"
    regs = []
    views = []
    partials = []
    layouts = []
    nslots = 0
    files.each do |f|
      rel = app_rel(f).delete_prefix("views/")
      format = "html"
      if rel.end_with?(".html.erb")
        rel = rel.delete_suffix(".html.erb")
      elsif rel.end_with?(".text.erb")
        rel = rel.delete_suffix(".text.erb")
        format = "text"
      elsif rel.end_with?(".turbo_stream.erb")
        rel = rel.delete_suffix(".turbo_stream.erb")
        format = "turbo_stream"
      else
        next
      end
      dir = File.dirname(rel)
      base = File.basename(rel)
      suffix = format == "html" ? "" : "." + format
      prefix = format == "html" ? "" : format == "text" ? "t" : "s"
      src = lower_try(File.read(f)) # user.try(:name) (cli/lowering.rb)
      text = format == "text"
      if dir == "layouts" && !base.start_with?("_") # (layouts/_header is a partial: render "layouts/header")
        body = compile_erb(src, f, "layout", "layouts." + base, text)
        m = "__l#{prefix}_" + method_suffix(base)
        code << "  #: (String, String) -> String\n  def #{m}(__o, __content)\n    __s0 = Rusp.view_begin(__o, #{nslots})\n#{body}" \
                "    Rusp.view_end(__o, #{nslots}, __s0)\n    __o\n  end\n\n"
        nslots += 1
        regs << "Rusp::LAYOUTS[#{(base + suffix).dump}] = :#{m}"
        layouts << [base + suffix, m]
      elsif base.start_with?("_")
        local = method_suffix(base[1..].to_s)
        local = "__rusp_object" unless local.match?(/\A[a-z_]\w*\z/) # (_404.html.erb: no local of that name)
        key = (dir == "." ? "" : dir + "/") + base[1..].to_s
        idents = []
        body = compile_erb(src, f, "partial", key.tr("/", "."), text, idents)
        m = "__p#{prefix}_" + method_suffix(key)
        pro = +""
        declared = declared_locals(src)
        declared.each do |kv|
          next if kv[0] == local
          default = kv[1].nil? ? "nil" : kv[1].to_s
          pro << "    #{kv[0]} = locals && locals.key?(:#{kv[0]}) ? locals[:#{kv[0]}] : #{default}\n"
        end
        counters = idents.select { |w| w.end_with?("_counter") }
        (keys + counters).each do |k|
          next if k == local || !idents.include?(k) || declared.any? { |kv| kv[0] == k }
          pro << "    #{k} = locals ? locals[:#{k}] : nil\n"
        end
        pro << "    local_assigns = locals\n" if src.include?("local_assigns")
        code << "  #: (String, untyped, ?untyped) -> String\n  def #{m}(__o, #{local}, locals = nil)\n#{pro}#{body}    __o\n  end\n\n"
        regs << "Rusp::PARTIALS[#{(key + suffix).dump}] = :#{m}"
        partials << [key + suffix, m]
      else
        body = compile_erb(src, f, "view", rel.tr("/", "."), text)
        m = "__v#{prefix}_" + method_suffix(rel)
        code << "  #: (String) -> String\n  def #{m}(__o)\n    __s0 = Rusp.view_begin(__o, #{nslots})\n#{body}" \
                "    Rusp.view_end(__o, #{nslots}, __s0)\n    __o\n  end\n\n"
        nslots += 1
        regs << "Rusp::VIEWS[#{(rel + suffix).dump}] = :#{m}"
        views << [rel + suffix, m]
      end
    end
    # The output buffer is pinned to String: a buffer the compiler cannot
    # prove is a String would make every `__o << "..."` a dynamic dispatch.
    code << "  #: (String, String) -> String\n"
    code << dispatch_method("rusp_view", "name, __o", views, "(__o)", "missing template \#{name} (app/views/\#{name}.html.erb)")
    code << "  #: (String, String, untyped, untyped) -> String\n"
    code << dispatch_method("rusp_partial", "name, __o, obj, locals", partials, "(__o, obj, locals)",
                            "missing partial \#{name} (app/views/<dir>/_<name>.html.erb)")
    code << "  #: (String, String, String) -> String\n"
    code << dispatch_method("rusp_layout", "name, __o, content", layouts, "(__o, content)", "missing layout \#{name}")
    [["rusp_view?", views], ["rusp_partial?", partials], ["rusp_layout?", layouts]].each do |pair|
      list = pair[1]
      code << "  def #{pair[0]}(name)\n"
      code << (list.empty? ? "    false\n" : "    case name\n    when #{list.map { |v| v[0].dump }.join(", ")} then true\n    else false\n    end\n")
      code << "  end\n\n"
    end
    # name -> Symbol for every local a partial can receive (see
    # Rusp::Controller#rusp_local_key): no String#to_sym at run time.
    lnames = keys.dup
    partials.each do |pv|
      b = File.basename(pv[0].split(".").first.to_s)
      [b, b + "_counter"].each { |n| lnames << n unless lnames.include?(n) }
    end
    files.each do |f|
      declared_locals(File.read(f)).each { |kv| lnames << kv[0] unless lnames.include?(kv[0]) }
    end
    # every name can carry a collection's counter (`render @words, as: :word`
    # -> word_counter)
    lnames.dup.each do |n|
      c = n + "_counter"
      lnames << c unless n.end_with?("_counter") || lnames.include?(c)
    end
    lnames = lnames.select { |n| n.match?(/\A[a-z_][a-zA-Z0-9_]*\z/) }
    code << "  def rusp_local_key(name)\n"
    if lnames.empty?
      code << "    nil\n"
    else
      code << "    case name\n"
      lnames.each { |n| code << "    when #{n.dump} then :#{n}\n" }
      code << "    else nil\n    end\n"
    end
    code << "  end\n\n"
    code << "end\n\n" << regs.join("\n") << "\n"
    code << "Rusp.view_slots(#{nslots})\n"
    code << "$rusp_views_digest = #{app_digest.dump}\n"
    jb = compile_jbuilder_views # the JSON templates (cli/jbuilder.rb)
    code << "\n" << jb unless jb.empty?
    File.write("#{gen_dir}/views.rb", code)
    files.size + (jb.empty? ? 0 : jbuilder_files.flatten(1).size)
  end

  # A digest of everything under app/: part of every fragment cache key, so
  # fragments kept in a shared store (one that outlives the processes) are
  # never served by a build whose templates, helpers or models differ.
  #: () -> String
  def self.app_digest
    d = +""
    without_admin_files(app_glob("app/**/*").sort).each do |f|
      next unless File.file?(f)
      d << f << "\0" << Rusp::Digest::SHA256.hexdigest(File.binread(f)) << "\n"
    end
    Rusp::Digest::SHA256.hexdigest(d)[0, 12].to_s
  end

  # Does the app cache (Rusp.cache, a `cache` block, `cached: true`)? Then
  # the memory store's generation table is mapped before the workers fork.
  def self.cache_used?
    src = (app_glob("app/**/*.rb") + Dir.glob("config/*.rb")).sort.map { |f| File.read(f) }.join("\n")
    views = app_glob("app/**/*.erb").sort.map { |f| File.read(f) }.join("\n")
    src.gsub("Rusp.cache_store", "").include?("Rusp.cache") || src.include?("cached: true") || views.match?(/<%-?\s*cache[\s(]/) || views.include?("cached: true")
  end

  # ---- streamed template loops ------------------------------------------------

  # Method names a model may inherit from code other than its own file
  # (ApplicationRecord, abstract models, concerns): a column or association
  # reader of that name is not streamed.
  def self.stream_banned_names
    out = gen_strings
    files = app_glob("app/models/concerns/**/*.rb") + app_glob("app/models/**/*.rb").select do |f|
      src = File.read(f)
      f.end_with?("application_record.rb") || src.match?(/self\.abstract_class\s*=\s*true/) || src.match?(/^\s*primary_abstract_class\b/)
    end
    files.each do |f|
      File.read(f).scan(/^\s*def\s+([a-z_]\w*[?!]?)/).each { |x| out << x[0].to_s unless out.include?(x[0].to_s) }
    end
    out
  end

  # tmp/rusp/views.rb, after compile_attributes: each display-only loop of a
  # view over an instance variable,
  #
  #   <% @messages.each do |m| %> ... <%= m.body %> <%= m.user.name %> ... <% end %>
  #
  # whose body only writes text and expressions that read the loop
  # variable's columns (m.body) and the columns of its belongs_to
  # associations (m.user.name), gets a streamed twin: when the variable
  # holds a relation of the one model that has all those readers, and the
  # relation can be streamed (Rusp::RowStream.open: its belongs_to are
  # joined, nothing runs on load, ...), the cells go straight from the
  # statement into the page with no record. Otherwise the loop runs as
  # written. Readers a model defines itself, typed/enum/serialized columns
  # and anything inherited from elsewhere are never streamed; neither is a
  # variable the templates or helpers use anywhere else.
  def self.stream_views
    STREAM_ROWS.clear
    STREAM_ROW_ARGS.clear
    STREAM_CONSTS.clear
    return 0 unless File.exist?("#{gen_dir}/views.rb") && !STREAM_FACTS.empty?
    src = File.read("#{gen_dir}/views.rb")
    lines = src.lines
    helpers = app_glob("app/helpers/**/*.rb").map { |f| File.read(f) }.join("\n")
    out = +""
    n = 0
    i = 0
    in_view = false
    while i < lines.size
      line = lines[i]
      in_view = line.start_with?("  def __v_") if line.start_with?("  def ")
      m = in_view ? line.match(/\A    @(\w+)\.each do \|([a-z_]\w*)\|\n\z/) : nil
      if m
        ivar = m[1].to_s
        var = m[2].to_s
        j = i + 1
        j += 1 while j < lines.size && lines[j] != "    end\n" && !lines[j].start_with?("  def ")
        body = j < lines.size && lines[j] == "    end\n" ? lines[i + 1, j - i - 1] : nil
        uses = src.scan(/@#{ivar}\b/).size
        twin = body && uses == 1 && !helpers.match?(/@#{ivar}\b/) ? stream_loop(ivar, var, body, n) : ""
        unless twin.empty?
          out << twin
          out << line
          (i + 1..j).each { |k| out << lines[k] }
          out << "    end\n"
          n += 1
          i = j + 1
          next
        end
      end
      out << line
      i += 1
    end
    if STREAM_ROWS.empty? && !STREAM_CONSTS.empty?
      mod = +"# Streamed rows (`rusp build`, stream_loop).\nmodule RuspRows\n"
      STREAM_CONSTS.each { |c| mod << c }
      mod << "end\n\n"
      out = mod + out
    end
    unless STREAM_ROWS.empty?
      # the compiled rows: C functions over Rusp's SQLite and buffer helpers
      mod = +"# Compiled streamed rows (`rusp build`, stream_loop).\nmodule RuspRows\n"
      STREAM_CONSTS.each { |c| mod << c }
      mod << "  ffi_source <<-'C'\n"
      mod << "    #include <string.h>\n    #ifdef SP_RUNTIME_H\n    extern void *rusp_out_handle(const char *dst);\n    extern char *rusp_out_at(void *h);\n"
      mod << "    extern char *rusp_out_need(void *h, char *w, intptr_t more);\n    extern void rusp_out_done(void *h, char *end);\n"
      mod << "    extern char *rusp_row_cell(void *h, char *w, intptr_t st, int col);\n    extern char *rusp_row_slice(void *h, char *w, intptr_t st, int col, intptr_t a, intptr_t b);\n"
      mod << "    extern int rusp_row_has(intptr_t st, int idcol);\n    extern char *rusp_out_str(void *h, char *w, const char *s);\n    #endif\n"
      STREAM_ROWS.each { |f| f.each_line { |fl| mod << "    " << fl } }
      mod << "  C\n"
      STREAM_ROWS.each_index { |k| mod << "  ffi_func :rusp_row_#{k}, [:ptr, :long#{", :ptr" * STREAM_ROW_ARGS[k].to_i}], :long\n" }
      mod << "end\n\n"
      out = mod + out
    end
    File.write("#{gen_dir}/views.rb", out) if n > 0
    n
  end

  # The streamed twin of one loop (up to and including the `else` before
  # the loop as written), or "" when the loop cannot be streamed.
  def self.stream_loop(ivar, var, body, k)
    # what the body reads: "col" or "assoc.col"
    reads = gen_strings
    exprs = gen_strings
    body.each do |l|
      next if l.start_with?("    __o << \"") && l.end_with?("\"\n")
      em = l.match(/\A    Rusp\.out_into\(__o, \((.*)\)\)\n\z/)
      return "" unless em
      e = em[1].to_s
      return "" if e.match?(/["'`%#|\\]/) || e.match?(/\bdo\b/)
      return "" unless stream_scan(e, var, reads, nil, "", gen_typed_table, "")
      exprs << e
    end
    return "" if reads.empty?
    # the one model with every reader
    found = gen_strings
    STREAM_FACTS.each do |f|
      m = f.split("|", -1)[0].to_s
      ok = true
      reads.each { |r| ok = false if stream_slot(m, r).empty? }
      found << m if ok
    end
    return "" unless found.size == 1
    model = found[0].to_s
    # the columns to select: the model's own (in slot order), then per
    # association its id and the columns read; pos: read -> [position, bool, association index]
    assocs = gen_strings
    reads.each do |r|
      d = r.index(".")
      assocs << r[0, d].to_s if d && !assocs.include?(r[0, d].to_s)
    end
    pos = gen_typed_table
    own = reads.select { |r| r.index(".").nil? }.map { |r| stream_slot(model, r).split(":")[0].to_i }.uniq.sort
    reads.each do |r|
      next if r.index(".")
      sl = stream_slot(model, r).split(":")
      pos[r] = [own.index(sl[0].to_i).to_s, sl[1].to_s, "-1"]
    end
    at = own.size
    heads = gen_strings
    idpos = gen_strings
    assocs.each_with_index do |a, ai|
      idpos << at.to_s
      idslot = stream_slot(model, a + ".id")
      return "" if idslot.empty?
      list = [idslot.split(":")[0].to_i]
      reads.each do |r|
        next unless r.start_with?(a + ".")
        sv = stream_slot(model, r).split(":")[0].to_i
        list << sv unless list.include?(sv)
      end
      list = [list[0]] + list[1..].to_a.sort
      reads.each do |r|
        next unless r.start_with?(a + ".")
        sl = stream_slot(model, r).split(":")
        pos[r] = [(at + list.index(sl[0].to_i).to_i).to_s, sl[1].to_s, ai.to_s]
      end
      heads << "[" + list.join(", ") + "]"
      at += list.size
    end
    rs = "__rs#{k}"
    # the column lists are constants (RuspRows::RS<k>_*), made once, not per request
    STREAM_CONSTS << "  RS#{k}_USES = #{assocs.empty? ? "[\"\"].first(0)" : "[" + assocs.map(&:dump).join(", ") + "]"}.freeze\n"
    STREAM_CONSTS << "  RS#{k}_COLS = #{own.empty? ? "[0].first(0)" : "[" + own.join(", ") + "]"}.freeze\n"
    STREAM_CONSTS << "  RS#{k}_HEADS = #{heads.empty? ? "[[0]].first(0)" : "[" + heads.join(", ") + "]"}.freeze\n"
    code = +"    #{rs} = Rusp::RowStream.open(@#{ivar}, #{model.dump}, RuspRows::RS#{k}_USES, RuspRows::RS#{k}_COLS, RuspRows::RS#{k}_HEADS)\n"
    code << "    if #{rs}\n"
    code << "    #{rs}.each_row do |__st|\n"
    # each piece: its generic code and, when a compiled row can write it,
    # its C ("" when not: a boolean, an expression); a run of pieces with a
    # cell becomes one C function (rusp_row_N), the generic code its
    # fallback
    gen = gen_strings
    cpart = gen_strings
    invs = gen_strings
    ei = 0
    body.each do |l|
      if l.start_with?("    __o << \"")
        gen << l
        lit = stream_c_literal(l.strip.delete_prefix("__o << "))
        n = lit[0].to_i
        cpart << (n == 0 ? "" : "  if (!(w = rusp_out_need(h, w, #{n}))) return -1;\n  memcpy(w, \"#{lit[1]}\", #{n});\n  w += #{n};\n")
        next
      end
      e = exprs[ei].to_s
      ei += 1
      r = e.match?(/\A#{var}\.\w+(\.\w+)?\z/) ? e.sub("#{var}.", "") : ""
      pr = r.empty? ? nil : pos[r]
      sm = e.match(/\A#{var}\.(\w+)\.to_s\[(\d+), *(\d+)\]\z/)
      ps = sm ? pos[sm[1].to_s] : nil
      if ps && ps[2].to_s == "-1" && ps[1].to_s != "1" && sm[2].to_s.size <= 9 && sm[3].to_s.size <= 9
        # var.col.to_s[a, b]: the slice written from the cell in place
        gen << "    __st.html_slice_into(__o, #{ps[0]}, #{sm[2]}, #{sm[3]})\n"
        cpart << "  if (!(w = rusp_row_slice(h, w, st, #{ps[0]}, #{sm[2]}L, #{sm[3]}L))) return -1;\n"
      elsif pr
        if pr[1].to_s == "1"
          gen << "    Rusp.out_into(__o, (Rusp::Record.bool_cell(#{stream_value(pr, rs)})))\n"
          cpart << ""
        elsif pr[2].to_s != "-1"
          gen << "    #{rs}.html_into(__o, __st, #{pr[2]}, #{pr[0]})\n"
          cpart << "  if (!rusp_row_has(st, #{idpos[pr[2].to_i]})) return -1;\n  if (!(w = rusp_row_cell(h, w, st, #{pr[0]}))) return -1;\n"
        else
          gen << "    __st.html_into(__o, #{pr[0]})\n"
          cpart << "  if (!(w = rusp_row_cell(h, w, st, #{pr[0]}))) return -1;\n"
        end
      elsif (im = e.match(/\A@\w+\.(\w+)\z/)) && stream_invariant_reader?(im[1].to_s)
        # a column of a record the loop does not change (@room.id): the
        # same text on every row, written once into a String on the first
        # row and copied from it (in the compiled row too)
        iv = invs.size
        invs << e
        gen << "    __o << __inv#{k}_#{iv}\n"
        cpart << "@INV#{iv}"
      else
        rewritten = +""
        stream_scan(e, var, gen_strings, rewritten, model, pos, rs)
        gen << "    Rusp.out_into(__o, (#{rewritten}))\n"
        cpart << ""
      end
    end
    unless invs.empty?
      pre = +""
      invs.each_index { |x| pre << "    __inv#{k}_#{x} = +\"\"\n" }
      pre << "    __invd#{k} = false\n"
      code = pre + code
      first = +"    unless __invd#{k}\n"
      invs.each_with_index { |ex, x| first << "    Rusp.out_into(__inv#{k}_#{x}, (#{ex}))\n" }
      first << "    __invd#{k} = true\n    end\n"
      code << first
    end
    i = 0
    while i < gen.size
      if cpart[i].to_s.empty?
        code << gen[i].to_s
        i += 1
        next
      end
      j = i
      cells = 0
      while j < gen.size && !cpart[j].to_s.empty?
        cells += 1 unless gen[j].to_s.start_with?("    __o << ")
        j += 1
      end
      if cells == 0 || j - i < 2 || $rusp_cli_interpreted # (the interpreter's FFI passes no String to C)
        (i...j).each { |x| code << gen[x].to_s }
      else
        fname = "rusp_row_#{STREAM_ROWS.size}"
        used = gen_strings # the invariants this row copies: extra :ptr arguments
        (i...j).each do |x|
          cp = cpart[x].to_s
          used << cp.delete_prefix("@INV") if cp.start_with?("@INV") && !used.include?(cp.delete_prefix("@INV"))
        end
        params = used.map { |u| ", const char *inv#{u}" }.join
        f = +"intptr_t #{fname}(const char *dst, intptr_t st#{params}) {\n#ifdef SP_RUNTIME_H\n  void *h = rusp_out_handle(dst);\n  if (!h) return -1;\n  char *w = rusp_out_at(h);\n"
        (i...j).each do |x|
          cp = cpart[x].to_s
          f << (cp.start_with?("@INV") ? "  if (!(w = rusp_out_str(h, w, inv#{cp.delete_prefix("@INV")}))) return -1;\n" : cp)
        end
        f << "  rusp_out_done(h, w);\n  return 0;\n#else\n  (void)dst; (void)st;#{used.map { |u| " (void)inv#{u};" }.join}\n  return -1;\n#endif\n}\n"
        STREAM_ROWS << f
        STREAM_ROW_ARGS << used.size.to_s
        # (a PostgreSQL/MySQL statement's handle names its C result store:
        # the row's cells are read there as SQLite's are)
        code << "    if RuspRows.#{fname}(__o, __st.handle#{used.map { |u| ", __inv#{k}_#{u}" }.join}) < 0\n"
        (i...j).each { |x| code << gen[x].to_s }
        code << "    end\n"
      end
      i = j
    end
    code << "    end\n    else\n"
    code
  end

  # A dumped literal ("...", as String#dump writes it) as the contents of
  # a C string literal: [byte length, text]. Bytes outside printable ASCII,
  # and " \\ ?, are written as octal escapes.
  def self.stream_c_literal(lit)
    bytes = [0]
    bytes.clear
    i = 1
    last = lit.bytesize - 1
    while i < last
      c = lit.getbyte(i).to_i
      if c == 92
        d = lit.getbyte(i + 1).to_i
        if d == 117 # \uXXXX or \u{X...}
          hex = ""
          if lit.getbyte(i + 2) == 123
            k = i + 3
            k += 1 while lit.getbyte(k) != 125
            hex = lit.byteslice(i + 3, k - i - 3).to_s
            i = k + 1
          else
            hex = lit.byteslice(i + 2, 4).to_s
            i += 6
          end
          cp = hex.to_i(16)
          if cp < 0x80
            bytes << cp
          elsif cp < 0x800
            bytes << (0xc0 | (cp >> 6)) << (0x80 | (cp & 0x3f))
          elsif cp < 0x10000
            bytes << (0xe0 | (cp >> 12)) << (0x80 | ((cp >> 6) & 0x3f)) << (0x80 | (cp & 0x3f))
          else
            bytes << (0xf0 | (cp >> 18)) << (0x80 | ((cp >> 12) & 0x3f)) << (0x80 | ((cp >> 6) & 0x3f)) << (0x80 | (cp & 0x3f))
          end
          next
        end
        if d == 120 # \xHH
          bytes << lit.byteslice(i + 2, 2).to_s.to_i(16)
          i += 4
          next
        end
        v = case d
            when 110 then 10
            when 116 then 9
            when 114 then 13
            when 101 then 27
            when 97 then 7
            when 98 then 8
            when 102 then 12
            when 118 then 11
            when 115 then 32
            when 48 then 0
            else d
            end
        bytes << v
        i += 2
      else
        bytes << c
        i += 1
      end
    end
    text = +""
    bytes.each do |b|
      if b >= 32 && b < 127 && b != 34 && b != 92 && b != 63
        text << b.chr
      else
        text << "\\" << b.to_s(8).rjust(3, "0")
      end
    end
    [bytes.size.to_s, text]
  end

  # "slot:bool" of read `r` ("col" or "assoc.col") on `model`, "" when the
  # model has no plain reader for it.
  def self.stream_slot(model, r)
    f = STREAM_FACTS.find { |x| x.start_with?(model + "|") }
    return "" if f.nil?
    parts = f.split("|", -1)
    d = r.index(".")
    if d
      a = r[0, d].to_s
      target = ""
      parts[2].to_s.split(";").each { |b| target = b.split(":")[1].to_s if b.split(":")[0].to_s == a }
      return "" if target.empty?
      return stream_slot(target, r[d + 1..].to_s)
    end
    parts[1].to_s.split(";").each do |c|
      cs = c.split(":")
      return cs[1].to_s + ":" + cs[2].to_s if cs[0].to_s == r
    end
    ""
  end

  # The Ruby value of a read at pos [position, bool, association index] in a streamed row.
  def self.stream_value(pr, rs)
    pr[2].to_s == "-1" ? "__st.value(#{pr[0]})" : "#{rs}.cell(__st, #{pr[2]}, #{pr[0]})"
  end

  # Walks expression `e`: every use of the loop variable must be
  # `var.col` or `var.assoc.col` (collected into reads). With `into`, also
  # writes `e` with those reads replaced by the streamed cell's value
  # (positions from `pos`). False when the variable is used any other way.
  def self.stream_scan(e, var, reads, into, model, pos, rs)
    i = 0
    n = e.length
    while i < n
      c = e[i].to_s
      if c.match?(/[A-Za-z_]/)
        j = i
        j += 1 while j < n && e[j].to_s.match?(/\w/)
        j += 1 if j < n && (e[j].to_s == "?" || e[j].to_s == "!") && e[j + 1].to_s != "="
        word = e[i, j - i].to_s
        prev = i > 0 ? e[i - 1].to_s : ""
        if word == var && !prev.match?(/[\w.@$:]/)
          names = gen_strings
          while j < n && e[j].to_s == "." && names.size < 2
            q = j + 1
            q += 1 while q < n && e[q].to_s.match?(/\w/)
            q += 1 if q < n && (e[q].to_s == "?" || e[q].to_s == "!") && e[q + 1].to_s != "="
            break if q == j + 1
            names << e[j + 1, q - j - 1].to_s
            j = q
            # one name if it is a column, two if the first is an association
            break if names.size == 1 && !into.nil? && !stream_slot(model, names[0].to_s).empty?
            break if names.size == 1 && into.nil? && stream_column_anywhere?(names[0].to_s)
          end
          return false if names.empty?
          # not a call with arguments, not an assignment
          return false if j < n && e[j].to_s == "("
          q = j
          q += 1 while q < n && e[q].to_s == " "
          return false if q < n && e[q].to_s == "=" && !["=", "~", ">"].include?(e[q + 1].to_s)
          r = names.join(".")
          if into.nil?
            reads << r unless reads.include?(r)
          else
            pr = pos[r]
            return false if pr.nil?
            v = stream_value(pr, rs)
            if pr[1].to_s == "1"
              v = "Rusp::Record.bool_cell(#{v})"
            elsif e[j, 5] == ".to_s" && !e[j + 5, 1].to_s.match?(/[\w(?!]/)
              # var.col.to_s: the cell as a String, typed
              v = pr[2].to_s == "-1" ? "__st.str_at(#{pr[0]})" : "#{rs}.str_at(__st, #{pr[2]}, #{pr[0]})"
              j += 5
            end
            into << v
          end
          i = j
        else
          into << word unless into.nil?
          i = j
        end
      elsif c == "@" || c == "$" || c == ":"
        j = i + 1
        j += 1 if c == ":" && e[j].to_s == ":"
        j += 1 while j < n && e[j].to_s.match?(/\w/)
        into << e[i, j - i].to_s unless into.nil?
        i = j
      else
        into << c unless into.nil?
        i += 1
      end
    end
    true
  end

  # Is `n` a plain column of any model (then var.n is a column read, not
  # an association)?
  # `@x.name` in a streamed loop may be written once for all rows: `name`
  # is a column of a compiled model that no model defines a method for
  # (a column reader: no side effect, the same value on every row).
  def self.stream_invariant_reader?(n)
    return false unless n == "id" || stream_column_anywhere?(n)
    app_glob("app/models/**/*.rb").none? { |f| File.read(f).match?(/\bdef\s+(self\.)?#{n}\b|attr_\w+\s.*:#{n}\b|alias\w*\s+:?#{n}\b/) }
  end

  def self.stream_column_anywhere?(n)
    STREAM_FACTS.each do |f|
      f.split("|", -1)[1].to_s.split(";").each { |c| return true if c.split(":")[0].to_s == n }
    end
    false
  end

  def self.dispatch_method(name, params, list, args, missing)
    s = +"  def #{name}(#{params})\n"
    unless list.empty?
      s << "    case name\n"
      list.each { |v| s << "    when #{v[0].dump} then #{v[1]}#{args}\n" }
      s << "    else\n  "
    end
    s << "    raise Rusp::Error, \"#{missing}\"\n"
    s << "    end\n" unless list.empty?
    s << "  end\n\n"
    s
  end

  # Class names and public methods of the classes in `dir`.
  #   [[class, parent, [[method, arity], ...], file], ...]
  def self.scan_classes(dir)
    scan_class_files(dir.start_with?("app/") ? app_glob("#{dir}/**/*.rb").sort : Dir.glob("#{dir}/**/*.rb").sort) # (every app folder's)
  end

  def self.scan_class_files(files)
    found = []
    files.each do |f|
      cls = ""
      parent = ""
      priv = false
      meths = []
      File.read(f).each_line do |line|
        if (m = line.match(/^\s*class\s+([A-Z][\w:]*)\s*(?:<\s*([\w:]+))?/))
          found << [cls, parent, meths, f] unless cls.empty?
          cls = m[1].to_s
          parent = m[2].to_s
          priv = false
          meths = []
        elsif line.match?(/^\s*(private|protected)\s*$/)
          priv = true
        elsif !priv && (m = line.match(/^\s*def\s+([a-z_]\w*[?!]?)\s*(\(?)(.*)$/))
          params = m[3].to_s.sub(/\).*\z/, "").strip
          params = "" if m[2].to_s.empty? && !params.empty? && !params.match?(/\A[a-z_]/)
          meths << [m[1].to_s, params]
        end
      end
      found << [cls, parent, meths, f] unless cls.empty?
    end
    found
  end

  # Does the build compile in a tool that is a live view (the admin, the
  # job monitor, the development mail inbox: lib/rusp/view/tool_live.rb)?
  # As tools_compiled decides, without the models read.
  def self.tool_live_used?(mode, dev)
    uses_db = !app_glob("app/models/**/*.rb").empty? || !migration_files.empty?
    return false unless uses_db
    return true if admin_used?
    return false unless mode == "app"
    tool_mounted?("jobs") || (dev && tool_mounted?("mailbox"))
  end

  # app/live/*.rb (Rusp::Live) and app/components/*.rb (Rusp::Component)
  # -> tmp/rusp/live.rb: each class's template as a real method, its event
  # handlers as a `case` dispatch, and a registry of the live classes.
  LIVE_RESERVED = %w[mount handle_event handle_info handle_params initialize render terminate myself update_assigns]
  def self.compile_live(dashboard = false)
    code = +"# Generated by `rusp build` from app/live and app/components. Do not edit.\n"
    LIVE_TIDS.replace(LIVE_TIDS.first(2))
    names = []
    names << "Rusp::DashboardLive" if dashboard
    names << "Rusp::ToolLive" if $rusp_cli_tool_live == true # the admin, job monitor and mail inbox (lib/rusp/view/tool_live.rb)
    count = 0
    classes = scan_classes("app/live") + scan_classes("app/components")
    app_defs = nil
    classes.each do |c|
      cls = c[0].to_s
      file = c[3].to_s
      base = File.basename(file, ".rb")
      live = app_rel(file).start_with?("live/")
      # a plain class beside a live view (`class Item` in items_live.rb: no
      # superclass, nor one of the app's that has one) is no live class
      next if live && plain_class?(cls, classes)
      tpl = [file.sub(/\.rb\z/, ".html.erb"), "app/views/#{live ? "live" : "components"}/#{base}.html.erb"].find { |t| File.exist?(t) }
      # change tracking (cli/live.rb, LiveTrack): what each node of the
      # template reads, what each handler may change
      track = nil
      if live && tpl && ENV["RUSP_LIVE_TRACKING"].to_s != "0"
        app_defs ||= live_app_defs
        track = LiveTrack.for_class(cls, classes, app_defs)
      end
      diff = tpl && live ? compile_live_diff(File.read(tpl), tpl, "live." + base, track) : "" # statics and slots (cli/live.rb)
      code << "class #{cls}\n"
      if live
        names << cls
        events = c[2].reject { |mm| LIVE_RESERVED.include?(mm[0].to_s) }
        code << "  events #{events.map { |e| ":" + e[0].to_s }.join(", ")}\n" unless events.empty?
        code << "  def rusp_dispatch(name, params)\n"
        unless events.empty?
          code << "    case name\n"
          events.each do |e|
            m = track.nil? ? 0 : track.write_mask(e[0].to_s)
            mark = m.zero? ? "" : "@rusp_dirty = @rusp_dirty.to_i | #{m}; "
            code << "    when #{e[0].to_s.dump} then #{mark}#{e[0]}#{e[1].to_s.empty? ? "" : "(params)"}\n"
          end
          code << "    else\n  "
        end
        m = track.nil? ? 0 : track.write_mask("handle_event")
        code << "    @rusp_dirty = @rusp_dirty.to_i | #{m}\n" unless m.zero?
        code << "    handle_event(name, params)\n"
        code << "    end\n" unless events.empty?
        code << "  end\n"
        code << live_mark_method(track) unless track.nil?
      end
      if tpl
        count += 1
        body = compile_erb(File.read(tpl), tpl, live ? "live" : "component", (live ? "live." : "components.") + base)
        code << "  def rusp_template(__o)\n#{body}    __o\n  end\n"
        code << diff
      end
      if live
        code << "  def rusp_handles_params?\n    true\n  end\n" if c[2].any? { |mm| mm[0].to_s == "handle_params" }
        code << live_temporaries(File.read(file), track)
      end
      code << "end\n\n"
    end
    code << "module Rusp\n  def self.live_build(name)\n"
    unless names.empty?
      code << "    case name\n"
      names.each { |n| code << "    when #{n.dump} then #{n}.new\n" }
      code << "    end\n"
    end
    code << "    nil\n" if names.empty?
    code << "  end\nend\n"
    code << "Rusp.live_statics([\n#{LIVE_TIDS.map { |t| "  " + t.dump }.join(",\n")}\n])\n" if LIVE_TIDS.size > 2
    if (ruby_files("app/live") + ruby_files("app/components")).any? { |f| File.read(f).include?("track_presence") }
      # presence in live views (rusp/presence is compiled in: services_used)
      code << "class Rusp::Live
" \
              "  # track_presence(\"room:1\", user.id, { \"name\" => user.name }): this view is in the\n" \
              "  # topic's presence until its socket closes; joins and leaves reach handle_info\n" \
              "  # as { presence: \"diff\" } (read presence_list(topic) again).\n" \
              "  def track_presence(topic, key, meta = {})\n    ch = @rusp_channel\n    return nil if ch.nil?\n" \
              "    ch.rusp_listen(topic.to_s)\n    Rusp::Presence.track(topic.to_s, key.to_s, meta, ch)\n  end\n\n" \
              "  def presence_list(topic)\n    Rusp::Presence.list(topic.to_s)\n  end\nend\n"
    end
    File.write("#{gen_dir}/live.rb", code)
    count
  end

  # Does class `cls` (of scan_classes' list) inherit from nothing, itself or
  # through the app's classes?
  def self.plain_class?(cls, classes)
    seen = []
    c = cls
    while !seen.include?(c)
      seen << c
      entry = classes.find { |x| x[0].to_s == c }
      return false if entry.nil? # (a class outside the list: as before, a live class)
      c = entry[1].to_s
      return true if c.empty?
    end
    false
  end

  # Mailers: `UserMailer.welcome(user)` class-level entry points (they tell
  # `mail` which templates to render), and the preview registry for
  # /rusp/mailers -> tmp/rusp/mailers.rb.
  def self.compile_mailers
    code = +"# Generated by `rusp build` from app/mailers. Do not edit.\n"
    uses_db = !app_glob("app/models/**/*.rb").empty? || !migration_files.empty?
    previews = []
    scan_classes("app/mailers").each do |c|
      cls = c[0].to_s
      if cls.end_with?("Preview")
        c[2].each { |mm| previews << [underscore(cls.delete_suffix("Preview")) + "/" + mm[0].to_s, cls, mm[0].to_s] }
        next
      end
      next if c[2].empty?
      code << "class #{cls}\n"
      c[2].each do |mm|
        name = mm[0].to_s
        params = mm[1].to_s
        next if name == "initialize" || name.end_with?("?") || name.end_with?("!")
        fwd = params.split(",").map do |p|
          p = p.strip
          if (km = p.match(/\A(\w+):/)) then "#{km[1]}: #{km[1]}"
          else p.sub(/\s*=.*\z/, "").sub(/\A&/, "&").sub(/\A\*\*?/) { |s| s }
          end
        end.join(", ")
        # (with the ORM: the arguments as text, for assert_enqueued_email_with)
        pos = params.split(",").map(&:strip).reject { |p| p.empty? || p.match?(/\A(\w+:|&|\*)/) }.map { |p| p.sub(/\s*=.*\z/, "") }
        args = uses_db && !pos.empty? ? "    m.rusp_mailer_args = Rusp.mailer_args_key([#{pos.join(", ")}])\n" : ""
        code << "  def self.#{name}(#{params})\n    m = new\n    m.rusp_mailer_action = #{name.dump}\n#{args}    m.#{name}(#{fwd})\n  end\n"
      end
      code << "end\n\n"
    end
    # inherited `default from:` and `layout` (Rusp.mailer_inherit), parents first
    lineage = scan_class_lineage(ruby_files("app/mailers"), "")
    names = lineage.map { |l| l[0].to_s }
    supers = { "" => "" }
    supers.clear
    lineage.each { |l| supers[l[0].to_s] = l[1].to_s }
    lineage.sort_by { |l| class_depth(supers, l[0].to_s) }.each do |l|
      code << "Rusp.mailer_inherit(#{l[0].to_s.dump}, #{l[1].to_s.dump})\n" if names.include?(l[1].to_s)
    end
    code << "module Rusp\n  def self.mail_previews\n    [#{previews.map { |p| p[0].dump }.join(", ")}]\n  end\n\n"
    code << "  def self.mail_preview(name)\n"
    unless previews.empty?
      code << "    case name\n"
      previews.each { |p| code << "    when #{p[0].dump} then #{p[1]}.new.#{p[2]}\n" }
      code << "    end\n"
    end
    code << "  end\nend\n"
    unless previews.empty?
      code << "\nRusp.routes do\n  get \"/rusp/mailers\", to: \"rusp/mailer_previews#index\"\n" \
              "  get \"/rusp/mailers/*path\", to: \"rusp/mailer_previews#show\"\nend\n"
    end
    File.write("#{gen_dir}/mailers.rb", code)
    previews.size
  end

  # config/database.yml -> tmp/rusp/database.rb: Rusp::DB.compiled_config,
  # one `when` per environment (keys: adapter, database, host,
  # port, username, password, socket, url, ...; `<<: *default` merges;
  # multi-database entries use their `primary`). ERB is limited to
  # <%= ENV["X"] %>, <%= ENV.fetch("X", "d") %> and
  # <%= ENV.fetch("X") { "d" } %>, read when the app starts. Answers the
  # adapters named (plus RUSP_DB_ADAPTERS), which decide the network
  # clients compiled in.
  def self.compile_database_config
    adapters = []
    ENV["RUSP_DB_ADAPTERS"].to_s.split(",").each { |a| adapters << db_adapter_family(a.strip) unless a.strip.empty? }
    code = +"# Generated by `rusp build` from config/database.yml. Do not edit.\n"
    code << "module Rusp\n  module DB\n    #: (String) -> Rusp::DBConfig\n    def self.compiled_config(env)\n      c = DBConfig.new\n"
    named = [["", "", "", ""]].first(0) # [env, name, key, value] of the other databases
    if File.exist?("config/database.yml")
      src = File.read("config/database.yml")
      src = db_erb_env(src, /<%=\s*ENV\.fetch\(\s*["']([A-Za-z0-9_]+)["']\s*\)\s*\{\s*["']([^"']*)["']\s*\}\s*%>/)
      src = db_erb_env(src, /<%=\s*ENV\.fetch\(\s*["']([A-Za-z0-9_]+)["']\s*,\s*["']?([^"')]*)["']?\s*\)\s*%>/)
      src = db_erb_env(src, /<%=\s*ENV\[\s*["']([A-Za-z0-9_]+)["']\s*\]\s*(?:\|\|\s*["']([^"']*)["']\s*)?%>/)
      src = src.gsub(/<%.*?%>/m, "")
      data = begin
        YAML.load(src, aliases: true)
      rescue StandardError => e
        die("config/database.yml: #{e.message}")
      end
      die("config/database.yml: expected a mapping of environments") unless data.is_a?(Hash)
      code << "      case env\n"
      data.each do |env, entry|
        next unless entry.is_a?(Hash)
        e = entry
        if e["primary"].is_a?(Hash)
          # The three-tier form: primary plus named databases (replicas too)
          e.each do |dbname, cfg|
            next if dbname.to_s == "primary" || !cfg.is_a?(Hash)
            cfg.each do |k, v|
              next if v.is_a?(Hash) || v.nil?
              sv = v.is_a?(Array) ? v.map(&:to_s).first.to_s : v.to_s
              named << [env.to_s, dbname.to_s, k.to_s, sv]
              adapters << db_adapter_family(sv) if k.to_s == "adapter"
            end
          end
          e = e["primary"]
        end
        next if e.key?("adapter") == false && e.key?("url") == false && e.values.all? { |v| v.is_a?(Hash) }
        code << "      when #{env.to_s.dump}\n"
        e.each do |k, v|
          next if v.is_a?(Hash) || v.is_a?(Array) || v.nil?
          sv = v.to_s
          code << "        c.set(#{k.to_s.dump}, #{db_config_expr(sv)})\n"
          adapters << db_adapter_family(sv) if k.to_s == "adapter"
          adapters << db_adapter_family(sv.split(":").first.to_s) if k.to_s == "url" && !sv.start_with?("$RUSP_ENV(")
        end
      end
      code << "      end\n"
    end
    code << "      c\n    end\n"
    $rusp_cli_named_dbs = named_databases_code(code, named)
    code << "  end\nend\n"
    File.write("#{gen_dir}/database.rb", code)
    adapters.uniq
  end

  # The named databases of config/database.yml as methods
  # (rusp/record/multi_db); answers [name, migrations path] of each one
  # that is migrated (not a replica).
  def self.named_databases_code(code, named)
    out = [["", ""]].first(0)
    return out if named.empty?
    envs = named.map { |x| x[0] }.uniq
    code << "\n    #: (String) -> Array[String]\n    def self.compiled_database_names(env)\n      case env\n"
    envs.each do |env|
      names = named.select { |x| x[0] == env }.map { |x| x[1] }.uniq
      code << "      when #{env.dump} then [#{names.map(&:dump).join(", ")}]\n"
    end
    code << "      else [\"\"].first(0)\n      end\n    end\n"
    code << "\n    #: (String, String) -> Rusp::DBConfig\n    def self.compiled_named_config(env, name)\n      c = DBConfig.new\n      case env + \"\\t\" + name\n"
    named.map { |x| [x[0], x[1]] }.uniq.each do |pair|
      code << "      when #{(pair[0] + "\t" + pair[1]).dump}\n"
      named.each do |x|
        next unless x[0] == pair[0] && x[1] == pair[1]
        next if %w[replica migrations_paths database_tasks].include?(x[2])
        code << "        c.set(#{x[2].dump}, #{db_config_expr(x[3])})\n"
      end
    end
    code << "      end\n      c\n    end\n"
    code << "\n    #: (String, String, String) -> String\n    def self.compiled_database_option(env, name, key)\n      case env + \"\\t\" + name + \"\\t\" + key\n"
    named.each do |x|
      next unless %w[replica migrations_paths].include?(x[2])
      code << "      when #{(x[0] + "\t" + x[1] + "\t" + x[2]).dump} then #{x[3].dump}\n"
    end
    code << "      else \"\"\n      end\n    end\n"
    named.map { |x| x[1] }.uniq.each do |n|
      replica = named.any? { |x| x[1] == n && x[2] == "replica" && x[3] == "true" }
      next if replica
      mp = named.find { |x| x[1] == n && x[2] == "migrations_paths" }
      out << [n, mp.nil? ? "db/#{n}_migrate" : mp[3].to_s]
    end
    out
  end

  # db/<name>_migrate (each named database's migrations) -> tmp/rusp/migrate_<name>.
  def self.gen_rewrite_named_migrations(name, dir)
    files = gen_strings
    dest_dir = "#{gen_dir}/migrate_#{name}"
    mkdir_p(dest_dir)
    Dir.glob(File.join(dir, "*.rb")).sort.each do |f|
      src = File.read(f)
      cm = src.match(/^\s*class\s+([A-Z]\w*)\s*<\s*ActiveRecord::Migration(\[[\d.]+\])?/)
      die("#{f}: migrations of a named database are ActiveRecord::Migration classes") if cm.nil?
      base = File.basename(f, ".rb")
      version = base.split("_").first.to_s
      die("#{f}: a migration file name starts with its version (20261222120000_create_dogs.rb)") unless version.match?(/\A\d+\z/)
      mname = base[(version.length + 1)..].to_s
      out = gen_rewrite_migration_source(src)
      out << "\nRusp.named_migration(#{name.dump}, #{cm[1]}.new(#{version.to_i}, #{mname.tr("_", " ").dump}))\n"
      dest = File.join(dest_dir, File.basename(f))
      File.write(dest, out)
      files << dest
    end
    files
  end

  # Each match of re (groups: variable, default) as a marker db_config_expr reads.
  def self.db_erb_env(src, re)
    out = src
    while (m = out.match(re))
      out = out[0, m.begin(0).to_i].to_s + "$RUSP_ENV(" + m[1].to_s + "|" + m[2].to_s + ")$" + out[m.end(0).to_i..].to_s
    end
    out
  end

  #: (String) -> String
  def self.db_adapter_family(a)
    case a
    when "postgresql", "postgres", "pg", "postgis" then "postgresql"
    when "mysql2", "mysql", "trilogy", "mariadb" then "mysql2"
    else "sqlite3"
    end
  end

  # A database.yml value as Ruby: a literal, or the ENV lookups in it.
  def self.db_config_expr(v)
    re = /\$RUSP_ENV\(([A-Za-z0-9_]+)\|([^)]*)\)\$/
    return v.dump unless v.match?(re)
    exprs = []
    rest = v
    while (m = rest.match(re))
      pre = rest[0, m.begin(0).to_i].to_s
      exprs << pre.dump unless pre.empty?
      exprs << "(ENV[#{m[1].to_s.dump}] || #{m[2].to_s.dump})"
      rest = rest[m.end(0).to_i..].to_s
    end
    exprs << rest.dump unless rest.empty?
    exprs.join(" + ")
  end

  # config/locales/*.yml -> tmp/rusp/locales.rb: the translations as one
  # literal table, flattened to "fr.posts.created" => "...". YAML is read
  # here, at build time; the app never parses it.
  def self.compile_locales
    files = Dir.glob("config/locales/**/*.yml").sort + Dir.glob("config/locales/**/*.yaml").sort
    locale_file_globs.each do |g|
      Dir.glob(g).sort.each { |f| files << f unless files.include?(f) || File.directory?(f) }
    end
    pairs = []
    files.each do |f|
      data = YAML.load(File.read(f))
      die("#{f}: expected a mapping of locales") unless data.is_a?(Hash)
      flatten_locale("", data, pairs)
    end
    code = +"# Generated by `rusp build` from config/locales. Do not edit.\n"
    unless pairs.empty?
      code << "Rusp::I18n.load_table({\n"
      pairs.each { |p| code << "  #{p[0].dump} => #{p[1].dump},\n" }
      code << "})\n"
    end
    File.write("#{gen_dir}/locales.rb", code)
    files.size
  end

  # The literal globs of `Rusp.locale_files "a/*.yml", ...` in config/**/*.rb.
  #: () -> Array[String]
  def self.locale_file_globs
    out = [""].first(0)
    Dir.glob("config/**/*.rb").sort.each do |f|
      File.read(f).each_line do |l|
        next if l.lstrip.start_with?("#")
        m = l.match(/\bRusp\.locale_files\b(.*)/)
        next if m.nil?
        m[1].to_s.scan(/["']([^"']+)["']/).each { |x| out << x[0].to_s }
      end
    end
    out
  end

  def self.flatten_locale(prefix, v, out)
    if v.is_a?(Hash)
      v.each { |k, x| flatten_locale(prefix.empty? ? k.to_s : prefix + "." + k.to_s, x, out) }
    elsif v.is_a?(Array)
      v.each_with_index { |x, i| flatten_locale(prefix + "." + i.to_s, x, out) }
    elsif !v.nil?
      out << [prefix, v.to_s]
    end
  end

  # public/** -> tmp/rusp/assets.rb (embedded in the binary). Each file is also
  # served under a fingerprinted name (app-<sha>.css, cached forever); the
  # tag helpers emit that name. Rusp's own client (rusp.js, and the
  # vendored Turbo when the views ask for it) is embedded when used.
  def self.compile_assets(dashboard = false)
    files = Dir.glob("public/**/*").select { |f| File.file?(f) }.sort
    code = +"# Generated by `rusp build` from public/. Do not edit.\n"
    srcs = (app_glob("app/**/*.erb") + app_glob("app/**/*.rb")).map { |f| src_read(f) }.join("\n")
    builtin = []
    if dashboard || $rusp_cli_tool_live == true || Dir.exist?("app/live") || srcs.match?(/rusp_javascript_tag|live_render|turbo_stream_from|data-rusp-stream/)
      builtin << ["/rusp.js", File.join(RUSP_HOME, "lib/rusp/assets/rusp.js")]
    end
    if dashboard
      builtin << ["/rusp/dashboard.js", File.join(RUSP_HOME, "lib/rusp/assets/dashboard.js")]
    end
    if dashboard || $rusp_cli_tool_live == true || admin_used? # the tools' one stylesheet and script (lib/rusp/view/tool_ui.rb)
      builtin << ["/rusp-tools.css", File.join(RUSP_HOME, "lib/rusp/assets/tools.css")]
      builtin << ["/rusp-tools.js", File.join(RUSP_HOME, "lib/rusp/assets/tools.js")]
      builtin << ["/rusp-tools.svg", File.join(RUSP_HOME, "lib/rusp/assets/tools.svg")] # the icons (Rusp::ToolIcons)
    end
    if srcs.include?("rich_text_area") # the rich-text editor's script and styles
      builtin << ["/rusp-rich-text.js", File.join(RUSP_HOME, "lib/rusp/assets/rich_text.js")]
      builtin << ["/rusp-rich-text.css", File.join(RUSP_HOME, "lib/rusp/assets/rich_text.css")]
    end
    if srcs.include?("direct_upload") # rusp/storage/direct_uploads' browser half
      builtin << ["/rusp-direct-upload.js", File.join(RUSP_HOME, "lib/rusp/assets/direct_upload.js")]
    end
    if srcs.include?("turbo_include_tag")
      builtin << ["/turbo.min.js", File.join(RUSP_HOME, "lib/rusp/assets/turbo.min.js")]
    end
    if admin_used? # rusp.js for the panel's live view and Turbo Streams
      unless builtin.any? { |b| b[0] == "/rusp.js" }
        builtin << ["/rusp.js", File.join(RUSP_HOME, "lib/rusp/assets/rusp.js")]
      end
    end
    entries = files.map { |f| [f.delete_prefix("public"), f] } + builtin
    compile_tailwind # app/assets/builds/tailwind.css (cli/tailwind.rb)
    # app/assets/<kind>/** (stylesheets, images, fonts...) at /assets/<path under the kind>
    tw_src = tailwind_input[0].to_s # (the Tailwind stylesheet's source is not served: its build is)
    app_glob("app/assets/*/**/*").sort.each do |f|
      next if File.directory?(f) || File.basename(f) == ".keep"
      next if !tw_src.empty? && (app_rel(f) == tw_src.delete_prefix("app/") || app_rel(f).start_with?("assets/tailwind/"))
      url = "/assets/" + app_rel(f).delete_prefix("assets/").split("/", 2)[1].to_s
      entries << [url, f] unless entries.any? { |e| e[0] == url }
    end
    entries.concat(compile_importmap) # config/importmap.rb: app/javascript, vendor/javascript under /assets
    # A JavaScript frontend (cli/frontend.rb): built once, embedded with a
    # gzip copy of each text file; public/ wins a name both have.
    fe = compile_frontend($rusp_cli_dev == true)
    fe.each { |e| entries << [e[0].to_s, e[1].to_s] unless entries.any? { |x| x[0] == e[0] } }
    # Files past BLOB_MIN bytes go into the binary as they are, through the
    # assembler (.incbin), instead of as Ruby string literals: a page of
    # stylesheets, images and sounds compiles in seconds rather than minutes,
    # and a worker copies a file into memory only when it first serves it.
    # Every file is read once, here, and a blob is assembled from a copy of
    # those bytes in tmp/rusp/blobs/ (its length and its ETag come from the same
    # read): the assembler runs minutes later, and a file edited meanwhile
    # must not end up in the binary half old, half new.
    embeds = embed_entries # Rusp.embed_files (rusp/support/embedded): read by the app, not served
    sources = [""]
    sources.clear
    bodies = [""]
    bodies.clear
    (entries.map { |e| e[1].to_s } + embeds.map { |e| e[1].to_s }).each do |f|
      x = File.expand_path(f)
      next if sources.include?(x)
      sources << x
      bodies << File.binread(f)
    end
    blobs = [""]
    blobs.clear
    blob_of = [0]
    blob_of.clear
    blob_files = [""] # (each blob's own file: what the interpreter reads, asset_files_code)
    blob_files.clear
    unless bodies.none? { |b| b.bytesize > BLOB_MIN }
      mkdir_p("#{gen_dir}/blobs")
      Dir.glob("#{gen_dir}/blobs/*").each { |old| File.delete(old) }
    end
    bodies.each do |b|
      if b.bytesize > BLOB_MIN
        snap = File.expand_path("#{gen_dir}/blobs/#{blobs.size}")
        File.binwrite(snap, b)
        blob_of << blobs.size
        blobs << snap
        blob_files << sources[blob_of.size - 1].to_s
      else
        blob_of << -1
      end
    end
    fe.each do |e|
      next if e[2].to_s.empty?
      blobs << File.expand_path(e[2].to_s)
      blob_files << File.expand_path(e[2].to_s)
    end
    code << ($rusp_cli_interpreted ? asset_files_code(blob_files) : asset_blobs_code(blobs)) unless blobs.empty?
    embeds.each do |e|
      k = sources.index(File.expand_path(e[1].to_s)).to_i
      body = bodies[k].to_s
      bi = blob_of[k].to_i
      if bi >= 0
        etag = "\"" + Rusp::Digest::SHA256.hexdigest(body)[0, 16] + "\""
        code << "Rusp.embed_blob(#{e[0].to_s.dump}, #{bi}, #{etag.dump})\n"
      else
        code << "Rusp.embed_file(#{e[0].to_s.dump}, #{body.dump})\n"
      end
    end
    entries.each do |e|
      url = e[0].to_s
      f = e[1].to_s
      ext = File.extname(f).downcase
      ctype = CONTENT_TYPES[ext] || "application/octet-stream"
      k = sources.index(File.expand_path(f)).to_i
      body = bodies[k].to_s
      bi = blob_of[k].to_i
      if bi >= 0
        etag = "\"" + Rusp::Digest::SHA256.hexdigest(body)[0, 16] + "\""
        code << "Rusp.asset_blob(#{url.dump}, #{ctype.dump}, #{bi}, #{etag.dump})\n"
        code << "Rusp.asset_blob(\"/\", #{ctype.dump}, #{bi}, #{etag.dump})\n" if url == "/index.html"
      else
        code << "Rusp.asset(#{url.dump}, #{ctype.dump}, #{body.dump})\n"
        code << "Rusp.asset(\"/\", #{ctype.dump}, #{body.dump})\n" if url == "/index.html"
      end
      fx = fe.find { |x| x[0] == url && x[1] == f }
      if fx
        # a frontend file: its build hashed its names already
        code << "Rusp.asset_cache_control(#{url.dump}, #{fx[3].to_s.dump})\n" unless fx[3].to_s.empty?
        code << "Rusp::IMMUTABLE_ASSETS[#{url.dump}] = \"1\"\n" if fx[3].to_s.include?("immutable")
        gi = fx[2].to_s.empty? ? nil : blobs.index(File.expand_path(fx[2].to_s))
        code << "Rusp.asset_gzip(#{url.dump}, #{gi})\n" if gi
        next
      end
      unless ext == ".html" || url.end_with?("robots.txt") || url.end_with?("favicon.ico")
        digest = Rusp::Digest::SHA256.hexdigest(body)[0, 16]
        dot = url.rindex(".")
        fp = dot && dot > url.rindex("/").to_i ? url[0, dot].to_s + "-" + digest + url[dot..].to_s : url + "-" + digest
        code << "Rusp.fingerprint(#{url.dump}, #{fp.dump})\n"
      end
    end
    File.write("#{gen_dir}/assets.rb", code)
    entries.size
  end

  BLOB_MIN = 512

  # The files the app's settings embed for it to read, as [name, path]:
  #   Rusp.embed_files "docs", "../docs/*.md", "../README.md"
  # in config/application.rb (after the Application class), an initializer
  # or the older config/app.rb (one call per line, String literals: the
  # group, then glob patterns relative to the app; each file is named
  # "<group>/<file name>").
  def self.embed_entries
    out = [["", ""]].first(0)
    files = (["config/application.rb", "config/app.rb"] + Dir.glob("config/initializers/*.rb").sort).select { |f| File.exist?(f) }
    files.each do |cf|
      embed_entries_of(cf, out)
    end
    out
  end

  #: (String, Array[Array[String]]) -> void
  def self.embed_entries_of(cf, out)
    File.read(cf).each_line do |line|
      next if line.lstrip.start_with?("#")
      m = line.match(/\bRusp\.embed_files[\s(]+(.*)/)
      next unless m
      args = m[1].to_s.scan(/"([^"]*)"/).flatten.map(&:to_s)
      next if args.size < 2
      group = args[0].to_s
      args[1..].to_a.each do |pat|
        found = Dir.glob(pat.to_s).select { |f| File.file?(f) }.sort
        status("warn", "Rusp.embed_files #{group.dump}: #{pat.to_s.dump} matches no file") if found.empty?
        found.each do |f|
          name = group + "/" + File.basename(f)
          out << [name, f] unless out.any? { |e| e[0] == name }
        end
      end
    end
    nil
  end

  # The C (an `.incbin` per file, read by the assembler at compile time) and
  # the reader of embedded asset blobs: RuspAssetBlobs.rusp_asset_blob(i).
  def self.asset_blobs_code(paths)
    c = +"module RuspAssetBlobs\n  ffi_source <<-'C'\n"
    # (ELF: .pushsection/.popsection put the compiler's own section back
    # after the blobs; left in .rodata, GNU as stops on the debug line
    # labels of the C that follows under -g, as Fluxpinel compiles it).
    # COFF (Windows) has no section stack: the blobs go to .rdata and .text
    # follows, where the compiler was (left in .rdata, the functions after
    # them would be data).
    c << "    #ifdef __APPLE__\n    #define RUSP_BLOB_SYM(n) \"_\" n\n    #define RUSP_BLOB_SECTION \".const\\n\"\n    #define RUSP_BLOB_END \"\"\n"
    c << "    #elif defined(_WIN32)\n    #define RUSP_BLOB_SYM(n) n\n    #define RUSP_BLOB_SECTION \".section .rdata,\\\"dr\\\"\\n\"\n    #define RUSP_BLOB_END \".text\\n\"\n"
    c << "    #else\n    #define RUSP_BLOB_SYM(n) n\n    #define RUSP_BLOB_SECTION \".pushsection .rodata\\n\"\n    #define RUSP_BLOB_END \".popsection\\n\"\n    #endif\n"
    c << "    #define RUSP_BLOB_DATA \\\n"
    paths.each_with_index do |p, i|
      q = p.gsub("\\", "\\\\\\\\").gsub("\"", "\\\\\\\"")
      c << "      \".p2align 4\\n.globl \" RUSP_BLOB_SYM(\"rusp_blob_#{i}\") \"\\n\" RUSP_BLOB_SYM(\"rusp_blob_#{i}\") \":\\n.incbin \\\"#{q}\\\"\\n\" \\\n"
    end
    c << "      \"\"\n"
    # Under clang the blobs are assembled inside a function that is never
    # called: Spinel's split of the program's C into parts compiled in
    # parallel moves a function into one part, but it declines the whole
    # split for a top-level asm that defines symbols (it would define them
    # in every part), so a release build compiled its C on one core. The
    # function's section is put back after the blobs (Mach-O: .text, where
    # the function is). GCC and Windows keep the top-level asm.
    c << "    #if defined(__clang__) && !defined(_WIN32)\n"
    c << "    #ifdef __APPLE__\n    #define RUSP_BLOB_FN_END \".text\\n\"\n    #else\n    #define RUSP_BLOB_FN_END \".popsection\\n\"\n    #endif\n"
    c << "    __attribute__((naked, used)) void rusp_blobs_holder(void) { __asm__(RUSP_BLOB_SECTION RUSP_BLOB_DATA RUSP_BLOB_FN_END); }\n"
    c << "    #else\n"
    c << "    __asm__(RUSP_BLOB_SECTION RUSP_BLOB_DATA RUSP_BLOB_END);\n"
    c << "    #endif\n"
    paths.each_index { |i| c << "    extern const char rusp_blob_#{i}[];\n" }
    c << "    static const char *const rusp_blob_ptrs[] = {" << paths.each_index.map { |i| "rusp_blob_#{i}" }.join(", ") << "};\n"
    c << "    static const intptr_t rusp_blob_lens[] = {" << paths.map { |p| File.size(p).to_s }.join(", ") << "};\n"
    c << "    const char *rusp_asset_blob(intptr_t i) {\n"
    c << "      if (i < 0 || i >= #{paths.size}) { sp_ffi_bin_len = 0; return \"\"; }\n"
    c << "      sp_ffi_bin_len = (int)rusp_blob_lens[i];\n      return rusp_blob_ptrs[i];\n    }\n"
    c << "  C\n  ffi_func :rusp_asset_blob, [:long], :binstr\nend\n"
    c << "Rusp.asset_loader { |i| RuspAssetBlobs.rusp_asset_blob(i) }\n"
    c
  end

  # The blobs of the sources the interpreter runs (`rusp server`, the
  # db: tasks): read from their files when first served. As C (.incbin),
  # every edit of an asset gave the program other C, which Fluxpinel
  # compiled again (seconds) on the next start of the server or a db: task.
  #: (Array[String]) -> String
  def self.asset_files_code(paths)
    c = +"module RuspAssetBlobs\n  FILES = [\n"
    paths.each { |p| c << "    " << File.expand_path(p).dump << ",\n" }
    c << "  ].freeze\nend\n"
    c << "Rusp.asset_loader { |i| i >= 0 && i < RuspAssetBlobs::FILES.size ? File.binread(RuspAssetBlobs::FILES[i]) : \"\" }\n"
    c
  end

  # config/importmap.rb (the import map's pins, read here at build
  # time) -> tmp/rusp/importmap.rb; answers the JavaScript files to embed as
  # [url, file]: app/javascript/** and vendor/javascript/** at /assets/...
  #   pin "application"                                  # app/javascript/application.js
  #   pin "@hotwired/turbo", to: "turbo.min.js"          # vendor/javascript, or Rusp's own Turbo
  #   pin "chart", to: "https://cdn.example/chart.js", preload: false
  #   pin_all_from "app/javascript/controllers", under: "controllers"
  # JavaScript Rusp vendors (lib/rusp/assets, each with its license): a pin
  # `to:` one of these embeds it, served at /<name>.
  VENDORED_JS = %w[turbo.min.js stimulus.min.js stimulus-loading.js rusp-offline.js]

  # A loop over a directory listing in config/importmap.rb, expanded with
  # the directories there are at build time:
  #   Dir[Rails.root.join("components/*/app/javascript/controllers")].sort.each do |dir|
  #     pin_all_from dir, under: "controllers"
  #   end
  #: (String) -> String
  def self.importmap_expand_loops(src)
    lines = src.lines
    out = +""
    i = 0
    while i < lines.size
      l = lines[i].to_s
      m = l.match(/\A\s*Dir(?:\[|\.glob\(\s*)\s*(?:Rails\.root\.join\(\s*)?["']([^"'#]+)["']\s*\)?\s*[\])](?:\.sort)?\.each\s+do\s*\|(\w+)\|\s*\z/)
      j = i + 1
      j += 1 while m && j < lines.size && lines[j].to_s.strip != "end"
      if m.nil? || j >= lines.size
        out << l
        i += 1
        next
      end
      var = m[2].to_s
      body = lines[(i + 1)...j].to_a
      Dir.glob(m[1].to_s).sort.each do |d|
        next unless File.directory?(d)
        body.each { |b| out << b.gsub(/(?<![\w"'])#{var}(?![\w"'])/, d.dump) }
      end
      i = j + 1
    end
    out
  end

  def self.compile_importmap
    out = [["", ""]].first(0)
    code = +"# Generated by `rusp build` from config/importmap.rb. Do not edit.\n"
    unless File.exist?("config/importmap.rb")
      File.write("#{gen_dir}/importmap.rb", code)
      return out
    end
    roots = ["app/javascript", "vendor/javascript"]
    roots.each do |root|
      # files only: a vendored package is often a folder named like a file (highlight.js/)
      Dir.glob(File.join(root, "**/*.{js,mjs}")).sort.each do |f|
        next unless File.file?(f)
        url = "/assets/" + f.delete_prefix(root + "/")
        out << [url, f] unless out.any? { |e| e[0] == url }
      end
    end
    vendored = [""].first(0)
    ln = -1
    importmap_expand_loops(File.read("config/importmap.rb")).each_line do |raw|
      ln += 1
      line = raw.strip
      line = "" if line.start_with?("#")
      line = line.sub(/\s+#[^"']*\z/, "")
      next if line.empty?
      preload = !line.match?(/preload:\s*false/)
      if (m = line.match(/\Apin_all_from\s+["']([^"']+)["'](.*)\z/))
        dir = m[1].to_s.delete_suffix("/")
        under = importmap_option(m[2].to_s, "under")
        die("config/importmap.rb:#{ln + 1}: #{dir} is not a directory") unless Dir.exist?(dir)
        root = roots.find { |r| dir == r || dir.start_with?(r + "/") }
        if root.nil? && (jm = dir.match(/\A(.+\/app\/javascript)(\/|\z)/))
          # another app root's app/javascript (a component of the app in its own folder)
          root = jm[1].to_s
          Dir.glob(File.join(dir, "**/*.{js,mjs}")).sort.each do |f|
            url = "/assets/" + f.delete_prefix(root.to_s + "/")
            out << [url, f] if File.file?(f) && !out.any? { |e| e[0] == url }
          end
        end
        prefix = ""
        if root.nil?
          # another folder of the app the asset paths include (Stimulus
          # controllers beside view components: pin_all_from
          # "app/components", under: "controllers", to: ""): its files are
          # served under /assets/<to>/
          die("config/importmap.rb:#{ln + 1}: pin_all_from takes a directory of the app") if dir.start_with?("/") || dir.split("/").include?("..")
          root = dir
          to = importmap_option(m[2].to_s, "to").delete_prefix("/").delete_suffix("/")
          prefix = to.empty? ? "" : to + "/"
          Dir.glob(File.join(dir, "**/*.{js,mjs}")).sort.each do |f|
            url = "/assets/" + prefix + f.delete_prefix(dir + "/")
            out << [url, f] if File.file?(f) && !out.any? { |e| e[0] == url }
          end
        end
        Dir.glob(File.join(dir, "**/*.{js,mjs}")).sort.each do |f|
          next unless File.file?(f)
          rel = f.delete_prefix(dir + "/").sub(/\.m?js\z/, "")
          name = rel.end_with?("index") && rel != "index" ? rel.delete_suffix("/index") : rel
          name = under.empty? ? name : (name == "index" ? under : under + "/" + name)
          code << "Rusp.importmap_pin(#{name.dump}, #{("/assets/" + prefix + f.delete_prefix(root.to_s + "/")).dump}, #{preload})\n"
        end
      elsif (m = line.match(/\Apin\s+["']([^"']+)["'](.*)\z/))
        name = m[1].to_s
        to = importmap_option(m[2].to_s, "to")
        to = name + ".js" if to.empty?
        url = ""
        if to.start_with?("https://") || to.start_with?("http://") || to.start_with?("/")
          url = to
        else
          hit = out.find { |e| e[0] == "/assets/" + to }
          if hit
            url = hit[0].to_s
          elsif VENDORED_JS.include?(File.basename(to))
            url = "/" + File.basename(to) # vendored with Rusp: Turbo 8, Stimulus 3 (lib/rusp/assets)
            vendored << File.basename(to) unless vendored.include?(File.basename(to))
          else
            die("config/importmap.rb:#{ln + 1}: pin #{name.dump}: no #{to} in app/javascript or vendor/javascript")
          end
        end
        code << "Rusp.importmap_pin(#{name.dump}, #{url.dump}, #{preload})\n"
      else
        die("config/importmap.rb:#{ln + 1}: expected `pin \"name\"` or `pin_all_from \"dir\"`")
      end
    end
    vendored.each { |f| out << ["/" + f, File.join(RUSP_HOME, "lib/rusp/assets", f)] }
    File.write("#{gen_dir}/importmap.rb", code)
    out
  end

  # `key: "value"` in the rest of a pin line, or "".
  def self.importmap_option(rest, key)
    m = rest.match(/\b#{key}:\s*["']([^"']+)["']/)
    m.nil? ? "" : m[1].to_s
  end

  def self.singularize(w)
    i = w.rindex("_")
    last = i ? w[(i + 1)..].to_s : w
    head = i ? w[0, i + 1].to_s : ""
    IRREGULAR.each { |s, p| return head + s if last == p }
    if w.end_with?("ies") then w[0, w.length - 3] + "y"
    elsif w.end_with?("sses") || w.end_with?("xes") || w.end_with?("ches") || w.end_with?("shes") then w[0, w.length - 2]
    elsif w.end_with?("s") && !w.end_with?("ss") then w[0, w.length - 1]
    else w
    end
  end

  # ---- data layer code generation ---------------------------------------------
  #
  # Spinel cannot define methods at run time, so `rusp build` reads the
  # migrations and the models and writes tmp/rusp/attributes.rb with plain
  # Ruby: attribute readers/writers and dirty helpers, association
  # readers/writers, enum methods, scope methods, a `case` dispatch for
  # callbacks and virtual writers, scope methods on Rusp::Relation that
  # dispatch on the relation's model, and the model registry
  # (Rusp::MODEL_CLASSES["Post"] = Post).

  def self.gen_typed_table
    t = { "" => [""] }
    t.delete("")
    t
  end

  def self.gen_strings
    a = [""]
    a.clear
    a
  end

  def self.gen_col_add(tables, order, table, name, type)
    unless tables.key?(table)
      tables[table] = ["id:integer"]
      order << table
    end
    list = tables[table]
    return if list.any? { |c| c.split(":")[0].to_s == name }
    list << name + ":" + type
  end

  def self.gen_col_remove(tables, table, name)
    list = tables[table]
    return if list.nil?
    list.reject! { |c| c.split(":")[0].to_s == name }
  end

  # Leading `:sym` arguments of a call ("t.string :a, :b, null: false" -> ["a", "b"]).
  def self.gen_symbol_args(rest)
    out = gen_strings
    rest.split(",").each do |part|
      p = part.strip
      m = p.match(/\A:(\w+)\z/) || p.match(/\A"(\w+)"\z/)
      break unless m
      out << m[1].to_s
    end
    out
  end

  # Every database's migrations: db/migrate, then each named database's
  # (db/<name>_migrate, or the migrations_paths of config/database.yml).
  def self.all_migration_files
    files = migration_files
    dirs = Dir.glob("db/*_migrate").sort
    if File.exist?("config/database.yml")
      File.read("config/database.yml").scan(/^\s*migrations_paths:\s*["']?([\w\/.-]+)/).each do |x|
        d = x[0].to_s
        dirs << d unless d == "db/migrate" || dirs.include?(d)
      end
    end
    dirs.each { |d| files.concat(Dir.glob(File.join(d, "*.rb")).sort) }
    files
  end

  # The schema the migrations build: { "posts" => ["id:integer", "title:string", ...] }.
  # `down` blocks and `def down` methods are skipped (they undo what the
  # file does), as are `revert` blocks; `change_table` blocks are read.
  def self.gen_parse_migrations(tables, order)
    all_migration_files.each do |f|
      current = ""
      changing = false
      cur_indent = -1
      skip = -1
      File.read(f).each_line do |raw|
        line = gen_strip_comment(raw.chomp)
        stripped = line.strip
        ind = line.length - line.lstrip.length
        if skip >= 0
          skip = -1 if ind == skip && stripped.match?(/\Aend\b/)
          next
        end
        if stripped.match?(/\A(\w+\.)?down\s*(do\b|\{)/) || stripped.match?(/\Adef\s+down\b/) || stripped.match?(/\Arevert\s*(do\b|\{)/)
          skip = ind unless stripped.include?("}") || stripped.match?(/\bend\z/)
          next
        end
        unless current.empty?
          if ind == cur_indent && stripped.match?(/\Aend\b/)
            current = ""
            changing = false
            next
          end
          m = stripped.match(/\At\.(\w+)\s*(.*)\z/)
          next unless m
          type = m[1].to_s
          rest = m[2].to_s
          if type == "timestamps"
            gen_col_add(tables, order, current, "created_at", "datetime")
            gen_col_add(tables, order, current, "updated_at", "datetime")
          elsif type == "references" || type == "belongs_to"
            gen_symbol_args(rest).each do |n|
              gen_col_add(tables, order, current, n + "_type", "string") if rest.include?("polymorphic: true")
              gen_col_add(tables, order, current, n + "_id", "integer")
            end
          elsif type == "column"
            cm = rest.match(/\A[:"](\w+)"?\s*,\s*[:"](\w+)/)
            gen_col_add(tables, order, current, cm[1].to_s, cm[2].to_s) if cm
          elsif type == "virtual"
            vm = rest.match(/\A[:"](\w+)"?.*type:\s*:(\w+)/)
            gen_col_add(tables, order, current, vm[1].to_s, vm[2].to_s == "boolean" ? "boolean" : "virtual") if vm
          elsif changing && type == "remove"
            gen_symbol_args(rest).each { |n| gen_col_remove(tables, current, n) }
          elsif changing && type == "rename"
            rm = rest.match(/\A[:"](\w+)"?\s*,\s*[:"](\w+)/)
            gen_col_rename(tables, current, rm[1].to_s, rm[2].to_s) if rm
          elsif changing && (type == "remove_references" || type == "remove_belongs_to")
            gen_symbol_args(rest).each do |n|
              gen_col_remove(tables, current, n + "_id")
              gen_col_remove(tables, current, n + "_type")
            end
          elsif changing && type == "remove_timestamps"
            gen_col_remove(tables, current, "created_at")
            gen_col_remove(tables, current, "updated_at")
          elsif !%w[index check_constraint remove_index remove_check_constraint change change_default change_null rename_index].include?(type)
            gen_symbol_args(rest).each { |n| gen_col_add(tables, order, current, n, type) }
          end
          next
        end
        if (m = stripped.match(/\Acreate_table\s*\(?\s*[:"](\w+)"?(.*)\z/))
          current = m[1].to_s
          opts = m[2].to_s
          pk = "id"
          pkm = opts.match(/primary_key:\s*[:"](\w+)/)
          pk = pkm[1].to_s if pkm
          idm = opts.match(/id:\s*:(\w+)/)
          pktype = idm && idm[1].to_s != "integer" && idm[1].to_s != "bigint" ? "string" : "integer"
          tables[current] = opts.include?("id: false") ? gen_strings : [pk + ":" + pktype]
          order << current unless order.include?(current)
          cur_indent = ind
          changing = false
          current = "" unless opts.match?(/\bdo\b/) && !stripped.match?(/\bend\z/)
        elsif (m = stripped.match(/\Achange_table\s*\(?\s*[:"](\w+)"?(.*)\z/))
          current = m[1].to_s
          cur_indent = ind
          changing = true
          current = "" unless m[2].to_s.match?(/\bdo\b/)
        elsif (m = stripped.match(/\Acreate_join_table\s*\(?\s*:(\w+),\s*:(\w+)(.*)\z/))
          a = m[1].to_s
          b = m[2].to_s
          tn = m[3].to_s.match(/table_name:\s*[:"](\w+)/)
          jt = tn ? tn[1].to_s : [a, b].sort.join("_")
          tables[jt] = gen_strings
          order << jt unless order.include?(jt)
          gen_col_add(tables, order, jt, singularize(a) + "_id", "integer")
          gen_col_add(tables, order, jt, singularize(b) + "_id", "integer")
        elsif (m = stripped.match(/\Adrop_table\s*\(?\s*[:"](\w+)/))
          tables.delete(m[1].to_s)
        elsif (m = stripped.match(/\Arename_table\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)/))
          list = tables.delete(m[1].to_s)
          if list
            tables[m[2].to_s] = list
            order << m[2].to_s unless order.include?(m[2].to_s)
          end
        elsif (m = stripped.match(/\Aadd_column\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)"?,\s*:(\w+)/))
          gen_col_add(tables, order, m[1].to_s, m[2].to_s, m[3].to_s)
        elsif (m = stripped.match(/\Aremove_column\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)/))
          gen_col_remove(tables, m[1].to_s, m[2].to_s)
        elsif (m = stripped.match(/\Aremove_columns\s*\(?\s*[:"](\w+)"?,(.*)\z/))
          m[2].to_s.sub(/,?\s*type:.*\z/, "").scan(/:(\w+)/).each { |x| gen_col_remove(tables, m[1].to_s, x[0].to_s) }
        elsif (m = stripped.match(/\Arename_column\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)"?,\s*[:"](\w+)/))
          gen_col_rename(tables, m[1].to_s, m[2].to_s, m[3].to_s)
        elsif (m = stripped.match(/\Aadd_(?:reference|belongs_to)\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)"?(.*)\z/))
          gen_col_add(tables, order, m[1].to_s, m[2].to_s + "_type", "string") if m[3].to_s.include?("polymorphic: true")
          gen_col_add(tables, order, m[1].to_s, m[2].to_s + "_id", "integer")
        elsif (m = stripped.match(/\Aremove_(?:reference|belongs_to)\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)/))
          gen_col_remove(tables, m[1].to_s, m[2].to_s + "_id")
          gen_col_remove(tables, m[1].to_s, m[2].to_s + "_type")
        elsif (m = stripped.match(/\Aadd_timestamps\s*\(?\s*[:"](\w+)/))
          gen_col_add(tables, order, m[1].to_s, "created_at", "datetime")
          gen_col_add(tables, order, m[1].to_s, "updated_at", "datetime")
        elsif (m = stripped.match(/\Aremove_timestamps\s*\(?\s*[:"](\w+)/))
          gen_col_remove(tables, m[1].to_s, "created_at")
          gen_col_remove(tables, m[1].to_s, "updated_at")
        end
      end
    end
  end

  def self.gen_col_rename(tables, table, from, to)
    list = tables[table]
    return if list.nil?
    list.each_index do |i|
      parts = list[i].split(":")
      list[i] = to + ":" + parts[1].to_s if parts[0].to_s == from
    end
  end

  # The text of a balanced (...) / {...} / [...] starting at s[pos] (an
  # opener), without the delimiters; quotes are respected.
  def self.gen_balanced(s, pos)
    open = s[pos].to_s
    close = open == "(" ? ")" : (open == "[" ? "]" : "}")
    depth = 0
    i = pos
    quote = ""
    while i < s.length
      ch = s[i].to_s
      if !quote.empty?
        if ch == "\\"
          i += 2
          next
        end
        quote = "" if ch == quote
      elsif ch == "\"" || ch == "'"
        quote = ch
      elsif ch == open
        depth += 1
      elsif ch == close
        depth -= 1
        return s[pos + 1, i - pos - 1].to_s if depth == 0
      end
      i += 1
    end
    s[pos + 1..].to_s
  end

  # Call arguments that forward a parameter list ("a, b = 1, *r, k: 2, &blk" -> "a, b, *r, k: k, &blk").
  def self.gen_forward_args(params)
    out = gen_strings
    depth = 0
    cur = +""
    parts = gen_strings
    params.each_char do |ch|
      if ch == "(" || ch == "[" || ch == "{"
        depth += 1
      elsif ch == ")" || ch == "]" || ch == "}"
        depth -= 1
      end
      if ch == "," && depth == 0
        parts << cur
        cur = +""
      else
        cur << ch
      end
    end
    parts << cur unless cur.strip.empty?
    parts.each do |p|
      x = p.strip
      if (m = x.match(/\A(\*\*|\*|&)(\w*)/))
        out << m[1].to_s + m[2].to_s
      elsif (m = x.match(/\A(\w+):/))
        out << m[1].to_s + ": " + m[1].to_s
      elsif (m = x.match(/\A(\w+)/))
        out << m[1].to_s
      end
    end
    out.join(", ")
  end

  # scope :name, -> (args) { body }  /  lambda { |args| body }  /  -> do ... end
  # -> [params, body], or [] when the line is not understood.
  def self.gen_scope_lambda(lines, i)
    line = lines[i]
    m = line.match(/\A(\s*)scope\s+:(\w+[?!]?)\s*,\s*(.*)\z/m)
    return gen_strings if m.nil?
    indent = m[1].to_s.length
    rest = m[3].to_s
    tail = rest + lines[(i + 1)..].to_a.join
    params = ""
    pos = 0
    if tail.start_with?("->")
      pos = 2
      pos += 1 while tail[pos] == " "
      if tail[pos] == "("
        params = gen_balanced(tail, pos)
        pos += params.length + 2
        pos += 1 while tail[pos] == " "
      end
    elsif tail.start_with?("lambda") || tail.start_with?("proc")
      pos = tail.start_with?("lambda") ? 6 : 4
      pos += 1 while tail[pos] == " "
    else
      return gen_strings
    end
    if tail[pos] == "{"
      body = gen_balanced(tail, pos).strip
      if body.start_with?("|")
        close = body.index("|", 1).to_i
        params = body[1, close - 1].to_s
        body = body[(close + 1)..].to_s.strip
      end
      return [params, body]
    end
    return gen_strings unless tail[pos, 2] == "do"
    first = tail[(pos + 2)..].to_s.split("\n")[0].to_s.strip
    if first.start_with?("|")
      params = first[1, first.index("|", 1).to_i - 1].to_s
    end
    body = gen_strings
    j = i + 1
    while j < lines.size
      l = lines[j]
      break if l.length - l.lstrip.length == indent && l.strip.match?(/\Aend\b/)
      body << l.chomp
      j += 1
    end
    [params, body.join("\n")]
  end

  # enum :status, [:draft, :published], prefix: true  -> [attr, "draft:0,published:1", prefix, suffix]
  def self.gen_parse_enum(raw)
    line = raw.chomp
    m = line.match(/\A\s*enum\s+:(\w+)\s*,\s*(.*)\z/) || line.match(/\A\s*enum\s+(\w+):\s*(.*)\z/)
    return gen_strings if m.nil?
    attr = m[1].to_s
    rest = m[2].to_s
    pos = rest.index(/[\[{]/)
    return gen_strings if pos.nil?
    inner = gen_balanced(rest, pos)
    opts = rest[(pos + inner.length + 2)..].to_s
    pairs = gen_strings
    if rest[pos] == "{"
      inner.split(",").each do |p|
        pm = p.strip.match(/\A:?"?(\w+)"?\s*(?::|=>)\s*(-?\d+|"[^"]*"|'[^']*')/)
        next unless pm
        v = pm[2].to_s
        v = v[1, v.length - 2].to_s.dump if v.start_with?("'")
        pairs << pm[1].to_s + ":" + v
      end
    else
      names = inner.scan(/\w+/).map { |x| x.to_s }
      names = inner.split(/[\s,]+/).map { |x| x.delete(":").delete("\"").delete("'") }.reject(&:empty?) if names.empty?
      if opts.match?(/\A\s*\.(?:index_by|index_with)\s*\(\s*&:itself\s*\)|\A\s*\.to_h\s*\{\s*\|\s*(\w+)\s*\|\s*\[\s*\1\s*,\s*\1\s*\]\s*\}/)
        # %w[draft ready].index_by(&:itself): each value is its own name, as a String
        names.each { |n| pairs << n + ":" + n.dump }
      else
        names.each_with_index { |n, idx| pairs << n + ":" + idx.to_s }
      end
    end
    prefix = ""
    suffix = ""
    pm = opts.match(/prefix:\s*(true|:(\w+))/)
    prefix = pm[1].to_s == "true" ? attr : pm[2].to_s if pm
    sm = opts.match(/suffix:\s*(true|:(\w+))/)
    suffix = sm[1].to_s == "true" ? attr : sm[2].to_s if sm
    [attr, pairs.join(","), prefix, suffix]
  end

  # ---- model code -> plain Ruby (rusp build) ------------------------------------
  #
  # A model is written with the full model DSL. Before compiling, `rusp build`
  # copies app/models to tmp/rusp/models, replacing each block or lambda the DSL
  # would run with instance_exec (callbacks with blocks, if:/unless:
  # lambdas, association scopes, default_scope, validates_each, normalizes
  # with:, generates_token_for, attribute defaults, reject_if:) by a
  # Rusp::FnRef naming a method it generates in tmp/rusp/attributes.rb. Line
  # numbers stay the same. It also refuses runtime metaprogramming with a
  # file:line message.

  CALLBACK_DSLS = %w[before_validation after_validation before_save around_save after_save before_create around_create
                     after_create before_update around_update after_update before_destroy around_destroy after_destroy
                     after_commit after_create_commit after_update_commit after_destroy_commit after_save_commit
                     after_rollback after_initialize after_find after_touch]
  ASSOC_DSLS = %w[has_many has_one belongs_to has_and_belongs_to_many]
  FN_DSLS = CALLBACK_DSLS + ASSOC_DSLS + %w[validate validates validates! validates_each validates_with default_scope normalizes
                                            attribute generates_token_for accepts_nested_attributes_for validates_presence_of
                                            validates_length_of validates_format_of validates_numericality_of validates_inclusion_of
                                            validates_exclusion_of validates_uniqueness_of validates_comparison_of validates_absence_of
                                            validates_confirmation_of validates_acceptance_of]

  # The kinds below that `rusp build` compiles as tables of the program's
  # names in app/ code (cli/runtime_names.rb); lib/ is required as written.
  RT_REWRITTEN = ["send/public_send with a computed method name", "public_send", "const_get", "constantize", "to_sym on a runtime String",
                  "instance_variable_get/set"]

  # Runtime metaprogramming Spinel cannot compile: [pattern, what].
  METAPROGRAMMING = [
    [/(\.\s*(send|public_send|__send__)\s*(\(|\s+)|(\A|[\s;(=!])(send|__send__)\s*\()(?!\s*(:[\w?!]+|""|'')\s*([,)]|\z))/, "send/public_send with a computed method name"],
    [/\b(public_send|__send__)\b/, "public_send"],
    [/\bdef\s+(self\.)?method_missing\b/, "method_missing"],
    [/\bdef\s+(self\.)?respond_to_missing\?/, "respond_to_missing?"],
    [/\bdefine_(singleton_)?method\b/, "define_method"],
    [/\binstance_variable_(get|set)\b/, "instance_variable_get/set"],
    [/\bconst_get\b/, "const_get"],
    [/\.(safe_)?constantize\b/, "constantize"],
    [/(\A|[^\w.])(eval|class_eval|module_eval|instance_eval|class_exec|module_exec)\s*[\(\s"']/, "eval/class_eval"],
    [/\.extending\b/, "extending (methods added to a relation at run time)"],
    [/\.to_sym\b|\.intern\b/, "to_sym on a runtime String"],
    [/\bObjectSpace\b/, "ObjectSpace"],
    [/^\s*class\s*<<\s*\w/, "class << on an object (singleton classes)"]
  ]

  # file:line for every use of runtime metaprogramming in app code.
  def self.gen_check_metaprogramming(files)
    errs = gen_strings
    files.each do |f|
      heredoc = ""
      # (a define_method loop the build writes out as defs is not reported)
      File.read(f).then { |t| f.start_with?("app/") ? lower_define_method_loops(t) : t }.each_line.with_index do |raw, i|
        line = raw.chomp
        if !heredoc.empty?
          heredoc = "" if line.strip == heredoc
          next
        end
        hm = line.match(/<<[~-]?(['"]?)([A-Z_]+)\1/)
        heredoc = hm[2].to_s if hm
        code = gen_strip_comment(line).gsub(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/) { |q| q[0].to_s * 2 }
        next if code.strip.empty?
        METAPROGRAMMING.each do |pat|
          next unless pat[0].match?(code)
          # (compiled as tables of the program's names in app/ files: cli/runtime_names.rb)
          next if app_roots.any? { |r| f.start_with?(r + "/") } && RT_REWRITTEN.include?(pat[1].to_s) # (any app folder's: rewritten as app/'s)
          next if code.match?(/\A\s*class\s*<<\s*self\b/) # class methods: plain Ruby, compiled
          errs << "#{f}:#{i + 1}: #{pat[1]} is runtime metaprogramming, which Spinel cannot compile " \
                  "(see docs/data-layer.md, \"Limits of the data layer\")"
          break
        end
      end
    end
    errs
  end

  # The line without a trailing # comment (quotes respected).
  def self.gen_strip_comment(line)
    return line unless line.include?("#")
    quote = ""
    i = 0
    while i < line.length
      ch = line[i].to_s
      if !quote.empty?
        if ch == "\\"
          i += 2
          next
        end
        quote = "" if ch == quote
      elsif ch == "\"" || ch == "'"
        quote = ch
      elsif ch == "#"
        return line[0, i].to_s.rstrip
      end
      i += 1
    end
    line
  end

  # Net count of open brackets in code (quotes and regexps skipped).
  def self.gen_depth(code)
    d = 0
    quote = ""
    i = 0
    while i < code.length
      ch = code[i].to_s
      if !quote.empty?
        if ch == "\\"
          i += 2
          next
        end
        quote = "" if ch == quote
      elsif ch == "\"" || ch == "'"
        quote = ch
      elsif ch == "/" && gen_regex_start?(code, i)
        quote = "/"
      elsif ch == "(" || ch == "[" || ch == "{"
        d += 1
      elsif ch == ")" || ch == "]" || ch == "}"
        d -= 1
      end
      i += 1
    end
    d
  end

  # A / that starts a regexp literal (after :, (, ,, =, [, {, |, &, !, or a keyword).
  def self.gen_regex_start?(s, i)
    j = i - 1
    j -= 1 while j >= 0 && s[j] == " "
    return true if j < 0
    "(:,=[{|&!".include?(s[j].to_s) || s[0, j + 1].to_s.match?(/\b(with|without|if|unless|when|and|or|not)\z/)
  end

  # The option key right before position i ("if" for `if: -> {`), or "".
  def self.gen_key_before(s, i)
    m = s[0, i].to_s.match(/(\w+):\s*\z/)
    m ? m[1].to_s : ""
  end

  # Finds the lambdas/procs in a statement: [[start, stop, params, body], ...]
  def self.gen_find_lambdas(s)
    out = []
    quote = ""
    i = 0
    while i < s.length
      ch = s[i].to_s
      if !quote.empty?
        if ch == "\\"
          i += 2
          next
        end
        quote = "" if ch == quote
        i += 1
        next
      end
      if ch == "\"" || ch == "'"
        quote = ch
        i += 1
        next
      end
      if ch == "/" && gen_regex_start?(s, i)
        quote = "/"
        i += 1
        next
      end
      prev = i > 0 ? s[i - 1].to_s : " "
      word_ok = !prev.match?(/[\w.:]/)
      kw = ""
      if s[i, 2] == "->"
        kw = "->"
      elsif word_ok && (m = s[i..].to_s.match(/\A(lambda|proc|Proc\.new)\b/))
        kw = m[1].to_s
      end
      if kw.empty?
        i += 1
        next
      end
      j = i + kw.length
      j += 1 while s[j] == " "
      params = ""
      if kw == "->"
        if s[j] == "("
          params = gen_balanced(s, j)
          j += params.length + 2
          j += 1 while s[j] == " "
        elsif s[j].to_s.match?(/[a-z_*&]/)
          k = j
          k += 1 while k < s.length && s[k] != "{" && s[k, 3] != "do " && s[k, 3] != "do\n"
          params = s[j...k].to_s.strip
          j = k
        end
      end
      if s[j] == "{"
        body = gen_balanced(s, j)
        stop = j + body.length + 2
      elsif s[j, 2] == "do"
        k = s.rindex(/\bend\b/)
        return out if k.nil? || k < j
        body = s[(j + 2)...k].to_s
        stop = k + 3
      else
        i += 1
        next
      end
      b = body.strip
      if b.start_with?("|")
        close = b.index("|", 1).to_i
        params = b[1, close - 1].to_s if params.empty?
        b = b[(close + 1)..].to_s.strip
      end
      out << [i, stop, params.strip, b]
      i = stop
    end
    out
  end

  # The mode of a generated method: "self" (an instance method, the block's
  # first parameter is the record), "class", "args" (instance, every
  # parameter passed), "rel" (a Rusp::Relation method: association scopes,
  # default_scope, uniqueness conditions).
  def self.gen_fn_mode(dsl, key)
    return "rel" if ASSOC_DSLS.include?(dsl) && key.empty?
    return "rel" if dsl == "default_scope" || key == "conditions"
    return "class" if dsl == "normalizes"
    return "args" if key == "reject_if"
    "self"
  end

  # Rewrites one model file; adds the methods it needs to `fns`
  # ([class, name, mode, params, body, around]).
  def self.gen_rewrite_model(src, file, fns)
    lines = src.lines
    out = lines.map { |l| l }
    cls = ""
    i = 0
    while i < lines.size
      line = lines[i]
      if (cm = line.match(/\A\s*class\s+([A-Z][\w:]*)/))
        cls = cm[1].to_s
        i += 1
        next
      end
      m = line.match(/\A(\s*)(\w+!?)(?=[\s(]|\z)(.*)\z/m)
      rest = m ? m[3].to_s.lstrip : ""
      unless m && FN_DSLS.include?(m[2].to_s) && !rest.start_with?("=") && !rest.start_with?(".")
        i += 1
        next
      end
      indent = m[1].to_s
      dsl = m[2].to_s
      code = gen_strip_comment(line.chomp)
      j = i
      block_params = ""
      block_body = ""
      has_do = false
      if (dm = code.match(/\A(.*?)\s+do\s*(\|([^|]*)\|)?\s*\z/))
        # a do ... end block: to the `end` at the statement's indent
        has_do = true
        head = dm[1].to_s
        block_params = dm[3].to_s.strip
        k = i + 1
        body = gen_strings
        while k < lines.size
          l = lines[k]
          break if l.length - l.lstrip.length == indent.length && l.strip.match?(/\Aend\b/)
          body << l.chomp
          k += 1
        end
        die("#{file}:#{i + 1}: no `end` for this block") if k >= lines.size
        block_body = body.join("\n")
        j = k
        stmt = head
        if ASSOC_DSLS.include?(dsl)
          # an association extension (has_many :memberships do def grant_to(users) ... end end):
          # its methods become the association's relation methods (gen_assoc_extensions)
          gen_assoc_extension(cls, head[/\A\s*\w+\s*\(?\s*:(\w+)/, 1].to_s, body, file, i + 1)
          block_body = ""
          has_do = false
          if gen_find_lambdas(stmt).empty?
            out[i] = indent + stmt.strip + "\n"
            ((i + 1)..j).each { |x| out[x] = "\n" }
            i = j + 1
            next
          end
        end
      else
        stmt = code
        while gen_depth(stmt) > 0 || stmt.rstrip.end_with?(",") || stmt.rstrip.end_with?("\\")
          j += 1
          break if j >= lines.size
          stmt = stmt.rstrip.delete_suffix("\\") + "\n" + gen_strip_comment(lines[j].chomp)
        end
      end
      lams = gen_find_lambdas(stmt)
      # a trailing { |r| ... } block (after the name or a closing paren)
      brace_at = -1
      unless has_do
        d = 0
        quote = ""
        p = 0
        while p < stmt.length
          ch = stmt[p].to_s
          if !quote.empty?
            if ch == "\\"
              p += 2
              next
            end
            quote = "" if ch == quote
          elsif ch == "\"" || ch == "'"
            quote = ch
          elsif ch == "{" && d == 0
            q = p - 1
            q -= 1 while q >= 0 && stmt[q] == " "
            pc = q >= 0 ? stmt[q].to_s : ""
            inside = lams.any? { |l| p >= l[0] && p < l[1] }
            if !inside && (pc.match?(/\w/) || pc == ")") && !stmt[0, q + 1].to_s.end_with?("->")
              brace_at = p
              break
            end
            d += 1
          elsif ch == "(" || ch == "[" || ch == "{"
            d += 1
          elsif ch == ")" || ch == "]" || ch == "}"
            d -= 1
          end
          p += 1
        end
      end
      if brace_at >= 0
        body = gen_balanced(stmt, brace_at).strip
        if body.start_with?("|")
          close = body.index("|", 1).to_i
          block_params = body[1, close - 1].to_s.strip
          body = body[(close + 1)..].to_s.strip
        end
        block_body = body
        stmt = stmt[0, brace_at].to_s.rstrip
      end
      if lams.empty? && block_body.empty? && !has_do
        i = j + 1
        next
      end
      new_stmt = +""
      pos = 0
      lams.each do |l|
        break if brace_at >= 0 && l[0] >= brace_at
        key = gen_key_before(stmt, l[0])
        mode = gen_fn_mode(dsl, key)
        name = "rusp_fn_" + fns.size.to_s
        fns << [cls, name, mode, l[2], l[3], ""]
        new_stmt << stmt[pos...l[0]].to_s << "Rusp::FnRef.new(#{name.dump})"
        pos = l[1]
      end
      new_stmt << stmt[pos..].to_s
      if has_do || brace_at >= 0
        mode = dsl == "default_scope" ? "rel" : "self"
        name = "rusp_fn_" + fns.size.to_s
        fns << [cls, name, mode, block_params, block_body, dsl.start_with?("around_") ? "around" : ""]
        ref = "Rusp::FnRef.new(#{name.dump})"
        args = new_stmt.sub(/\A\s*#{Regexp.escape(dsl)}/, "").strip
        args = args[1, args.length - 2].to_s.strip if args.start_with?("(") && args.end_with?(")")
        if %w[validates_each generates_token_for default_scope].include?(dsl)
          new_stmt = indent + dsl + " " + (args.empty? ? "" : args + ", ") + "rusp_fn: " + ref
        else
          new_stmt = indent + dsl + " " + ref + (args.empty? ? "" : ", " + args)
        end
      end
      flat = new_stmt.gsub("\n", " ")
      out[i] = flat.rstrip + "\n"
      ((i + 1)..j).each { |k| out[k] = "\n" }
      i = j + 1
    end
    out.join
  end

  # The methods of association extensions: [model, association, method, params, body].
  $rusp_cli_assoc_exts = [["", "", "", "", ""]].first(0)

  # Records the methods of one extension block (def NAME(params) ... end at
  # the block's first indent, or on one line).
  #: (String, String, Array[String], String, Integer) -> void
  def self.gen_assoc_extension(cls, assoc, body, file, line)
    die("#{file}:#{line}: an association extension needs the association's name as a Symbol") if assoc.empty?
    k = 0
    while k < body.size
      l = body[k].to_s
      if (m = l.match(/\A(\s*)def\s+([a-z_]\w*[?!]?)\s*(?:\((.*)\))?\s*;(.*);\s*end\s*\z/))
        $rusp_cli_assoc_exts << [cls, assoc, m[2].to_s, m[3].to_s, m[4].to_s]
      elsif (m = l.match(/\A(\s*)def\s+([a-z_]\w*[?!]?)\s*(?:\(([^)]*)\))?\s*=\s*(\S.*)\z/)) # def names = pluck(:name)
        $rusp_cli_assoc_exts << [cls, assoc, m[2].to_s, m[3].to_s, m[4].to_s]
      elsif (m = l.match(/\A(\s*)def\s+([a-z_]\w*[?!]?)\s*(?:\((.*)\)|\s+(.*))?\s*\z/))
        ind = m[1].to_s
        lines = gen_strings
        k += 1
        while k < body.size && !(body[k].to_s.start_with?(ind + "end") && body[k].to_s.strip == "end" && body[k].to_s[/\A\s*/].to_s == ind)
          lines << body[k].to_s
          k += 1
        end
        die("#{file}:#{line}: no `end` for `def #{m[2]}` in the association extension") if k >= body.size
        $rusp_cli_assoc_exts << [cls, assoc, m[2].to_s, (m[3] || m[4]).to_s, lines.join("\n")]
      end
      k += 1
    end
  end

  # The extensions' methods on Rusp::Relation: each under its own name,
  # and one method per name that picks it by the relation's association
  # (post.comments: "Post.comments"), else the relation's own method.
  #: () -> String
  def self.gen_assoc_extensions_code
    return "" if $rusp_cli_assoc_exts.empty?
    code = +"class Rusp::Relation\n"
    names = gen_strings
    $rusp_cli_assoc_exts.each do |e|
      own = "rusp_ext_#{e[0].gsub("::", "_")}_#{e[1]}_#{e[2].sub("?", "_p").sub("!", "_b")}"
      code << "  def #{own}#{e[3].empty? ? "" : "(" + e[3] + ")"}\n#{e[4]}\n  end\n\n"
      names << e[2] unless names.include?(e[2])
    end
    names.each do |n|
      code << "  def #{n}(*a, **k, &b)\n    case rusp_assoc_key\n"
      $rusp_cli_assoc_exts.each do |e|
        next unless e[2] == n
        own = "rusp_ext_#{e[0].gsub("::", "_")}_#{e[1]}_#{e[2].sub("?", "_p").sub("!", "_b")}"
        code << "    when #{(e[0] + "." + e[1]).dump} then #{own}(*a, **k, &b)\n"
      end
      code << "    else super\n    end\n  end\n\n"
    end
    code << "end\n"
  end

  CORE_EXT_USE = /\.(blank\?|present\?|presence|squish|to_fs|to_formatted_s|html_safe\??|to_json)(?!\w)|\b\d+\.(seconds?|minutes?|hours?|days?|weeks?|(kilo|mega|giga|tera)?bytes?)\b/

  TIME_EXT_USE = /\b(Time|Date)\.(current|zone|yesterday|tomorrow)\b|\.(ago|from_now|beginning_of_\w+|end_of_\w+)\b|\b\d+\.(months?|years?)\b/

  AS_EXT_USE = /\.(to_sentence|index_by|index_with|many\?|excluding|without|including|second|third|exclude\?|in_groups_of|extract_options!|symbolize_keys|stringify_keys|deep_symbolize_keys|deep_stringify_keys|deep_merge|deep_dup|with_indifferent_access|to_query|humanize|titleize|parameterize|pluralize|singularize|underscore|camelize|dasherize|demodulize|classify|tableize|starts_with\?|ends_with\?|truncate_words|in\?|presence_in)(?![\w?!])/

  def self.gen_uses_as_ext?
    (Dir.glob("{lib,config,db}/**/*.rb") + app_glob("app/**/*.rb") + app_glob("app/**/*.erb") + Dir.glob("test/**/*.rb")).any? do |f|
      src_read(f).each_line.any? { |l| AS_EXT_USE.match?(gen_strip_comment(l.chomp)) }
    end
  end

  def self.gen_uses_time_ext?
    (Dir.glob("{lib,config,db}/**/*.rb") + app_glob("app/**/*.rb") + app_glob("app/**/*.erb") + Dir.glob("test/**/*.rb")).any? do |f|
      File.read(f).each_line.any? { |l| TIME_EXT_USE.match?(gen_strip_comment(l.chomp)) }
    end
  end

  def self.gen_uses_core_ext?
    (Dir.glob("{lib,config,db}/**/*.rb") + app_glob("app/**/*.rb") + app_glob("app/**/*.erb")).any? do |f|
      src_read(f).each_line.any? { |l| CORE_EXT_USE.match?(gen_strip_comment(l.chomp)) }
    end
  end

  # app/models in load order: application_record.rb, then the files that
  # define no model (custom types, plain classes a model's body uses, as
  # `attribute :price, MoneyType.new` does), then the models.
  def self.gen_model_load_order(files)
    sups = gen_typed_table
    files.each do |f|
      File.read(f).scan(/^\s*class\s+([A-Z][\w:]*)\s*<\s*([\w:]+)/).each { |x| (sups[f] ||= gen_strings) << x[1].to_s + "\t" + x[0].to_s }
    end
    models = %w[ApplicationRecord ActiveRecord::Base Rusp::Record]
    changed = true
    while changed
      changed = false
      sups.each_value do |l|
        l.each do |e|
          sup = e.split("\t")[0].to_s
          n = e.split("\t")[1].to_s
          if models.include?(sup) && !models.include?(n)
            models << n
            changed = true
          end
        end
      end
    end
    first = files.select { |f| f.end_with?("/application_record.rb") }
    support = files.select { |f| !first.include?(f) && (sups[f].nil? || sups[f].none? { |e| models.include?(e.split("\t")[0].to_s) }) }
    # superclasses before subclasses (Car < Vehicle needs vehicle.rb first)
    rest = files - first - support
    # a plain class under a model's name (class CourseGeneration::Material
    # beside the CourseGeneration model): after the models
    nested = support.select do |f|
      top = File.read(f)[/^\s*(?:class|module)\s+(?:::)?([A-Z]\w*)::[A-Z]/, 1].to_s
      !top.empty? && models.include?(top)
    end
    support -= nested
    # plain classes, then the models: each after what it inherits from,
    # mixes in or reads as it loads (validates format: { with: Other::RE })
    placed = first + superclass_order(support) + superclass_order(rest)
    placed + superclass_order(nested)
  end

  # app/models -> tmp/rusp/models (rewritten); answers the generated methods.
  def self.gen_preprocess_models
    fns = [[""]]
    fns.clear
    $rusp_cli_assoc_exts = [["", "", "", "", ""]].first(0)
    errs = gen_check_metaprogramming(app_glob("app/**/*.rb").sort + Dir.glob("lib/**/*.rb").sort)
    die(errs.join("\n")) unless errs.empty?
    Dir.glob("#{gen_dir}/models/**/*.rb").each { |f| File.delete(f) }
    $rusp_cli_app_current = [""].first(0)
    app_glob("app/models/**/*.rb").sort.each do |f|
      dest = File.join(gen_dir, app_rel(f))
      mkdir_p(File.dirname(dest))
      src = rt_rewrite(File.read(f), f) # run-time names as tables (cli/runtime_names.rb)
      # a plain class with ActiveModel::Model: a model without a table (cli/lowering.rb)
      src = lower_active_model(src, app_glob("app/models/application_record.rb").empty? ? "Rusp::Record" : "ApplicationRecord")
      src = lower_rails_root_path(lower_try(lower_delegate(lower_define_method_loops(src)))) # define_method loops over a literal, delegate, x.try(:name), Rails.root.join(..).read (cli/lowering.rb)
      # class Current < ActiveSupport::CurrentAttributes: its attributes and delegates as methods (cli/lowering.rb)
      src = lower_current_attributes(src, $rusp_cli_app_current) if src.include?("ActiveSupport::CurrentAttributes")
      File.write(dest, gen_relation_sites(gen_rewrite_model(expand_model_macros(src), f, fns))) # macros: cli/features.rb
    end
    fns
  end

  # Relation sites (Rusp::RelationSite): a model method whose body is one
  # chain of relation builders with literal arguments on one of the
  # model's plain has_many associations,
  #
  #   def latest_messages(n = 40)
  #     messages.includes(:user).order(created_at: :desc, id: :desc).limit(n)
  #   end
  #
  # (an Integer parameter may be the argument of limit/offset) builds the
  # same relation for every owner but for the owner's key: it is built once
  # per worker and argument, then copied per call. The body line is
  # rewritten in place (line numbers stay).
  SITE_BUILDERS = %w[includes preload eager_load order reorder limit offset]

  def self.gen_relation_sites(src)
    lines = src.lines
    assocs = gen_strings
    lines.each do |l|
      m = l.match(/\A\s*has_many\s+:(\w+)\s*\z/)
      assocs << m[1].to_s if m
    end
    return src if assocs.empty?
    out = +""
    i = 0
    while i < lines.size
      d = lines[i].match(/\A(\s*)def ([a-z_]\w*)(\(\s*([a-z_]\w*)(\s*=\s*\d+)?\s*\))?\s*\z/)
      body = i + 2 < lines.size ? lines[i + 1].strip : ""
      if d && lines[i + 2].to_s.match?(/\A#{d[1]}end\s*\z/) && lines[i + 2].to_s.chomp.length == d[1].to_s.length + 3
        param = d[4].to_s
        line = gen_relation_site_line(body, param, assocs)
        unless line.empty?
          out << lines[i] << lines[i + 1][/\A\s*/].to_s << line << "\n" << lines[i + 2]
          i += 3
          next
        end
      end
      out << lines[i]
      i += 1
    end
    out
  end

  # Relation chains on a model class (`x = Article.includes(:author).order(id: :desc).limit(N).offset(E)`,
  # one assignment per line, in a controller): the part before limit/offset
  # (builders with literal arguments only) is built once per worker
  # (Rusp::RelationSite.get_class/put_class); limit and offset, whatever
  # their arguments, still run on each call. A file that locates other
  # files relative to itself is left alone (it would move to tmp/rusp/).
  # `render json: x` on a line of its own -> `rusp_render_json(x)`
  # (Controller#rusp_render_json does exactly what render does for it):
  # render's keyword parameters cost a Hash for **rest and boxed defaults
  # on every call. Only the plain form: another keyword, a modifier, a
  # block or a comment on the line leaves it alone.
  def self.gen_render_json(src)
    src = gen_integration_rewrites(src) # the used integrations' `rewrite` lines (cli/integrations.rb)
    return src unless src.include?("render json:")
    changed = false
    out = +""
    lines = src.lines
    lines.each_with_index do |line, li|
      m = line.match(/\A(\s*)render json: (.+?)\s*\z/)
      expr = m ? m[2].to_s : ""
      if m && gen_plain_expr?(expr) && !gen_continued?(expr, lines, li)
        out << m[1].to_s << "rusp_render_json(" << expr << ")\n"
        changed = true
      else
        out << line
      end
    end
    changed ? out : src
  end

  # Does the expression go on past its line? It ends in an operator, a
  # backslash or a comma, opens a heredoc, or the next line that is not
  # blank or a comment starts a method chain (`.map`, `&.x`): then rewriting this line alone
  # would change what the call receives.
  def self.gen_continued?(expr, lines, li)
    e = expr.rstrip
    return true if e.match?(/(\\|,|[-+*\/%|&^<>=~.]|\s[?:]|\b(and|or|not))\z/) # (`x.valid?` is not an operator)
    return true if e.include?("<<~") || e.include?("<<-") || e.match?(/<<[A-Z_"'`]/)
    j = li + 1
    while j < lines.size
      t = lines[j].to_s.strip
      if t.empty? || t.start_with?("#")
        j += 1
        next
      end
      return t.start_with?(".") || t.start_with?("&.")
    end
    false
  end

  # One complete expression: brackets balanced, strings closed, nothing at
  # the top level that would make it more than one argument or add a
  # modifier (a comma, if/unless/rescue/and/or, a comment, a block).
  def self.gen_plain_expr?(e)
    depth = 0
    i = 0
    n = e.length
    while i < n
      c = e[i]
      if c == "\"" || c == "'"
        q = c
        i += 1
        interp = 0
        while i < n
          d = e[i]
          if d == "\\"
            i += 2
            next
          end
          if q == "\"" && d == "#" && i + 1 < n && e[i + 1] == "{"
            interp += 1
            i += 2
            next
          end
          if interp > 0
            return false if d == "\"" || d == "'"
            interp -= 1 if d == "}"
            i += 1
            next
          end
          break if d == q
          i += 1
        end
        return false if i >= n
        i += 1
        next
      end
      return false if c == "#" || c == "|"
      if c == "(" || c == "[" || c == "{"
        depth += 1
      elsif c == ")" || c == "]" || c == "}"
        depth -= 1
        return false if depth < 0
      elsif depth == 0
        return false if c == ","
        rest = e[i..].to_s
        return false if rest.match?(/\A\s+(if|unless|rescue|and|or|while|until|do)\b/)
      end
      i += 1
    end
    depth == 0 && !e.strip.empty?
  end

  def self.gen_class_sites(src, models)
    return src if models.empty? || src.match?(/require_relative|__dir__|__FILE__/)
    lines = src.lines
    changed = false
    out = +""
    lines.each do |line|
      m = line.match(/\A(\s*)([a-z_]\w*) = ([A-Z]\w*)((?:\.\w+\(.*\))+)\s*\z/)
      rew = m && models.include?(m[3].to_s) ? gen_class_site_line(m[3].to_s, m[4].to_s) : ""
      if rew.empty?
        out << line
      else
        out << m[1].to_s << m[2].to_s << " = " << rew << "\n"
        changed = true
      end
    end
    changed ? out : src
  end

  # [name, args] of each `.name(args)` of a chain (balanced parentheses), or nil.
  def self.gen_chain_calls(chain)
    calls = [[""]]
    calls.clear
    i = 0
    while i < chain.length
      m = chain[i..].to_s.match(/\A\.(\w+)\(/)
      return nil unless m
      name = m[1].to_s
      j = i + m[0].to_s.length
      depth = 1
      k = j
      while k < chain.length && depth > 0
        c = chain[k]
        depth += 1 if c == "("
        depth -= 1 if c == ")"
        return nil if c == "\"" || c == "'" || c == "{" || c == "#"
        k += 1
      end
      return nil if depth != 0
      calls << [name, chain[j, k - 1 - j].to_s]
      i = k
    end
    calls
  end

  def self.gen_class_site_line(model, chain)
    calls = gen_chain_calls(chain)
    return "" if calls.nil? || calls.empty?
    # the fixed prefix, then only limit/offset
    n = 0
    while n < calls.size && SITE_BUILDERS.include?(calls[n][0].to_s) && !%w[limit offset].include?(calls[n][0].to_s)
      args = calls[n][1].to_s.strip
      return "" if args.empty?
      args.split(",").each do |piece|
        a = piece.strip
        return "" unless a.match?(/\A:\w+\z/) || a.match?(/\A\d+\z/) || a.match?(/\A\w+:\s*(:\w+|\d+)\z/)
      end
      n += 1
    end
    return "" if n == 0
    rest = calls[n..].to_a
    rest.each do |c|
      return "" unless %w[limit offset].include?(c[0].to_s) && c[1].to_s.match?(/\A[\w\s+\-*()]+\z/)
    end
    id = RELATION_SITES[0].to_i
    RELATION_SITES[0] = id + 1
    prefix = model + calls[0, n].map { |c| ".#{c[0]}(#{c[1]})" }.join
    suffix = rest.map { |c| ".#{c[0]}(#{c[1]})" }.join
    "(Rusp::RelationSite.get_class(#{id}) || Rusp::RelationSite.put_class(#{id}, #{prefix}))#{suffix}"
  end

  # The rewritten body of one candidate method, or "".
  def self.gen_relation_site_line(body, param, assocs)
    m = body.match(/\A([a-z_]\w*)((?:\.\w+\([^()]*\))+)\z/)
    return "" unless m && assocs.include?(m[1].to_s)
    used_param = false
    m[2].to_s.scan(/\.(\w+)\(([^()]*)\)/).each do |call|
      meth = call[0].to_s
      return "" unless SITE_BUILDERS.include?(meth)
      args = call[1].to_s.strip
      return "" if args.empty?
      args.split(",").each do |piece|
        a = piece.strip
        next if a.match?(/\A:\w+\z/) || a.match?(/\A\d+\z/) || a.match?(/\A\w+:\s*(:\w+|\d+|"[\w ]*")\z/)
        if !param.empty? && a == param && (meth == "limit" || meth == "offset")
          used_param = true
          next
        end
        return ""
      end
    end
    return "" if !param.empty? && !used_param
    id = RELATION_SITES[0].to_i
    RELATION_SITES[0] = id + 1
    key = param.empty? ? "0" : "(#{param}.is_a?(Integer) ? #{param} : -1)"
    "__fk = #{key}; __fr = Rusp::RelationSite.get(#{id}, self, #{m[1].to_s.dump}, __fk); return __fr unless __fr.nil?; " \
      "Rusp::RelationSite.put(#{id}, self, #{m[1].to_s.dump}, __fk, (#{body}))"
  end

  # db/migrate's migration classes -> tmp/rusp/migrate (the [8.0] dropped,
  # registered with its version); db/schema.rb -> tmp/rusp/schema.rb.
  def self.gen_rewrite_migrations
    files = gen_strings
    mkdir_p("#{gen_dir}/migrate")
    migration_files.each do |f|
      src = File.read(f)
      cm = src.match(/^\s*class\s+([A-Z]\w*)\s*<\s*ActiveRecord::Migration(\[[\d.]+\])?/)
      if cm.nil?
        # Rusp.migration V, "name" do ... end -> a class (no instance_eval at run time)
        dest = "#{gen_dir}/migrate/" + File.basename(f)
        File.write(dest, gen_class_form_migrations(src))
        files << dest
        next
      end
      base = File.basename(f, ".rb")
      version = base.split("_").first.to_s
      die("#{f}: a migration file name starts with its version (20261222120000_create_posts.rb)") unless version.match?(/\A\d+\z/)
      name = base[(version.length + 1)..].to_s
      out = gen_rewrite_migration_source(src)
      out << "\nRusp::MIGRATIONS << #{cm[1]}.new(#{version.to_i}, #{name.tr("_", " ").dump})\n"
      dest = "#{gen_dir}/migrate/" + File.basename(f)
      File.write(dest, out)
      files << dest
    end
    if File.exist?("db/schema.rb")
      File.write("#{gen_dir}/schema.rb", gen_class_form_schema(gen_rewrite_migration_source(File.read("db/schema.rb"))))
    elsif File.exist?("#{gen_dir}/schema.rb")
      File.delete("#{gen_dir}/schema.rb")
    end
    files
  end

  # `Rusp.migration 2026..., "name" do` ... `end` (at the left margin) as a
  # Rusp::Migration subclass whose `change` is the block.
  def self.gen_class_form_migrations(src)
    out = +""
    open = ""
    src.each_line do |line|
      m = line.match(/\ARusp\.migration\s*\(?\s*([\d_]+)\s*,\s*("(?:[^"\\]|\\.)*"|'[^']*')\s*\)?\s+do\s*\z/)
      if m && open.empty?
        v = m[1].to_s.delete("_")
        open = "Rusp::MIGRATIONS << RuspMigration#{v}.new(#{v}, #{m[2]})"
        out << "class RuspMigration#{v} < Rusp::Migration; def change\n"
      elsif !open.empty? && line.match?(/\Aend\s*\z/)
        out << "end; end; " << open << "\n"
        open = ""
      else
        out << line
      end
    end
    out
  end

  # db/schema.rb's `ActiveRecord::Schema.define(version: V) do ... end` as a class.
  def self.gen_class_form_schema(src)
    out = +""
    open = ""
    src.each_line do |line|
      m = line.match(/\AActiveRecord::Schema\.define\(version:\s*([\d_]+)\)\s*do\s*\z/)
      if m && open.empty?
        v = m[1].to_s.delete("_")
        open = "Rusp::Schema::DEFINITIONS << RuspCompiledSchema.new(#{v}, \"schema\")"
        out << "class RuspCompiledSchema < Rusp::Migration; def change\n"
      elsif !open.empty? && line.match?(/\Aend\s*\z/)
        out << "end; end; " << open << "\n"
        open = ""
      else
        out << line
      end
    end
    out
  end

  def self.gen_rewrite_migration_source(src)
    src.gsub(/ActiveRecord::(Migration|Schema)\[[\d.]+\]/) { "ActiveRecord::" + $1.to_s }
       .gsub(/->\s*\{\s*("(?:[^"\\]|\\.)*"|'[^']*')\s*\}/) { "Rusp.sql_default(" + $1.to_s + ")" }
       .gsub(/^(\s*)revert\s+([A-Z]\w*)\s*$/) { $1.to_s + "revert " + $2.to_s + ".new" }
  end

  # The parameter list of a generated method and the line binding the
  # record ("self" mode: a block's first parameter is the record).
  def self.gen_fn_def(fn)
    mode = fn[2]
    params = fn[3].split(",").map(&:strip).reject(&:empty?)
    case mode
    when "self"
      first = params.shift
      bind = first.nil? || first == "_" ? "" : "    #{first.delete("*&")} = self\n"
      ["(" + params.join(", ") + ")", bind, params.size]
    when "rel"
      params = ["_rusp_owner"] if params.empty?
      ["(" + params.join(", ") + ")", "", params.size]
    else
      ["(" + params.join(", ") + ")", "", params.size]
    end
  end

  # Names a class body hands to callbacks and conditions by Symbol.
  def self.gen_called_names(body)
    names = gen_strings
    arounds = gen_strings
    body.each_line do |raw|
      line = gen_strip_comment(raw.chomp)
      cm = line.match(/\A\s*((?:before|after|around)_\w+|validate)\s+(.*)\z/)
      if cm
        args = cm[2].to_s
        args.scan(/(?:\A|,)\s*:(\w+[?!]?)/).each do |x|
          (cm[1].to_s.start_with?("around_") ? arounds : names) << x[0].to_s
        end
      end
      mm = integration_model_macros.find { |x| line.match?(/\A\s*#{x[0]}\b/) }
      mm[2].to_s.split.each { |c| names << c } unless mm.nil? # (the conditions an integration's model DSL names)
      next unless line.match?(/\A\s*(before_|after_|around_|validate|validates|has_|belongs_to|accepts_nested|normalizes|attribute)/)
      line.scan(/\b(?:if|unless):\s*(:\w+[?!]?|\[[^\]]*\])/).each do |x|
        x[0].to_s.scan(/:(\w+[?!]?)/).each { |y| names << y[0].to_s }
      end
      line.scan(/\b(?:greater_than|greater_than_or_equal_to|less_than|less_than_or_equal_to|equal_to|other_than|in|within|is|minimum|maximum):\s*:(\w+[?!]?)/).each do |x|
        names << x[0].to_s
      end
    end
    [names.uniq, arounds.uniq]
  end

  # Zero-argument instance methods a class body defines (and its attr_readers).
  def self.gen_zero_arg_methods(body)
    out = gen_strings
    body.scan(/^\s*def\s+([a-z_]\w*[?!]?)\s*(?:\(\s*\))?\s*(?:$|;|=\s)/).each { |x| out << x[0].to_s unless x[0].to_s == "initialize" }
    body.scan(/^\s*attr_(?:reader|accessor)\s+(.*)$/).each do |x|
      x[0].to_s.scan(/:(\w+)/).each { |y| out << y[0].to_s }
    end
    out.uniq
  end

  # `store :settings, accessors: [:a, :b]` / `store_accessor :settings, :a, :b, prefix: true`
  # -> [[store, key, method name], ...]
  def self.gen_store_accessors(body)
    out = []
    body.each_line do |raw|
      line = gen_strip_comment(raw.chomp)
      if (m = line.match(/\A\s*store\s+:(\w+)\s*,(.*)\z/))
        st = m[1].to_s
        am = m[2].to_s.match(/accessors:\s*\[([^\]]*)\]/)
        am[1].to_s.scan(/:(\w+)/).each { |x| out << [st, x[0].to_s, x[0].to_s] } if am
        am2 = m[2].to_s.match(/accessors:\s*%i\[([^\]]*)\]/)
        am2[1].to_s.split.each { |x| out << [st, x, x] } if am2
      elsif (m = line.match(/\A\s*store_accessor\s+:(\w+)\s*,(.*)\z/))
        st = m[1].to_s
        rest = m[2].to_s
        pre = ""
        suf = ""
        if (pm = rest.match(/prefix:\s*(true|:(\w+))/))
          pre = (pm[1].to_s == "true" ? st : pm[2].to_s) + "_"
        end
        if (sm = rest.match(/suffix:\s*(true|:(\w+))/))
          suf = "_" + (sm[1].to_s == "true" ? st : sm[2].to_s)
        end
        rest.sub(/,?\s*(prefix|suffix):.*\z/, "").scan(/:(\w+)/).each { |x| out << [st, x[0].to_s, pre + x[0].to_s + suf] }
      end
    end
    out
  end

  # Writers a model has besides its columns: belongs_to/has_one writers,
  # collection writers and *_ids=, nested attributes, its own `def x=`
  # methods, attr_writer/attr_accessor, has_secure_password, virtual
  # attributes, store accessors, aliases, *_confirmation and acceptance.
  def self.gen_model_writers(body, cols = nil)
    writers = gen_strings
    colnames = cols.nil? ? gen_strings : cols.map { |c| c.split(":")[0].to_s }
    body.each_line do |raw|
      line = gen_strip_comment(raw.chomp)
      if (m = line.match(/\A\s*(belongs_to|has_one)\s+:(\w+)(.*)\z/))
        writers << m[2].to_s unless m[3].to_s.include?("through:")
      elsif (m = line.match(/\A\s*(has_many|has_and_belongs_to_many)\s+:(\w+)/))
        writers << m[2].to_s
        writers << singularize(m[2].to_s) + "_ids"
      elsif (m = line.match(/\A\s*accepts_nested_attributes_for\s+(.*)\z/))
        m[1].to_s.sub(/,\s*\w+:.*\z/, "").scan(/:(\w+)/).each { |x| writers << x[0].to_s + "_attributes" }
      elsif (m = line.match(/\A\s*has_secure_password\b\s*:?(\w+)?/))
        a = m[1].nil? || m[1].to_s.empty? || m[1].to_s == "validations" || m[1].to_s == "reset_token" ? "password" : m[1].to_s
        writers << a << a + "_confirmation" << a + "_challenge"
      elsif !(mm = integration_model_macros.find { |x| line.match?(/\A\s*#{x[0]}\b/) }).nil?
        mm[1].to_s.split.each { |a| writers << a } # (an integration's model DSL: its virtual attributes)
      elsif (m = line.match(/\A\s*attribute\s+:(\w+)/))
        writers << m[1].to_s unless colnames.include?(m[1].to_s)
      elsif (m = line.match(/\A\s*alias_attribute\s+:(\w+)/))
        writers << m[1].to_s
      elsif (m = line.match(/\A\s*delegated_type\s+:(\w+)/))
        writers << m[1].to_s
      end
      if (m = line.match(/\A\s*(validates|validates!)\s+(.*)\z/))
        attrs = m[2].to_s.scan(/(?:\A|,)\s*:(\w+)/).map { |x| x[0].to_s }
        rest = m[2].to_s
        attrs.each { |a| writers << a + "_confirmation" } if rest.match?(/confirmation:\s*(true|\{)/)
        attrs.each { |a| writers << a unless colnames.include?(a) } if rest.match?(/acceptance:\s*(true|\{)/)
      elsif (m = line.match(/\A\s*validates_confirmation_of\s+(.*)\z/))
        m[1].to_s.scan(/(?:\A|,)\s*:(\w+)/).each { |x| writers << x[0].to_s + "_confirmation" }
      elsif (m = line.match(/\A\s*validates_acceptance_of\s+(.*)\z/))
        m[1].to_s.scan(/(?:\A|,)\s*:(\w+)/).each { |x| writers << x[0].to_s unless colnames.include?(x[0].to_s) }
      end
    end
    gen_store_accessors(body).each { |s| writers << s[2] }
    body.scan(/^\s*def\s+([a-z_]\w*)=/).each { |x| writers << x[0].to_s }
    body.scan(/^\s*attr_(?:writer|accessor)\s+(.*)$/).each do |x|
      x[0].to_s.scan(/:(\w+)/).each { |y| writers << y[0].to_s }
    end
    writers << "password" if body.include?("Rusp::SecurePassword")
    writers.uniq
  end

  # Names Rusp::Relation already answers (its own methods and
  # Enumerable's): a scope with one of them gets no relation method.
  def self.gen_reserved_relation_names
    names = gen_strings
    %w[record/relation record/associations record/search].each do |f|
      path = File.join(RUSP_HOME, "lib/rusp/#{f}.rb")
      next unless File.exist?(path)
      File.read(path).scan(/def\s+([a-z_]\w*[?!]?)/).each { |x| names << x[0].to_s }
    end
    %w[class new initialize send then tap freeze hash dup clone inspect to_s map each select reject find
       find_all detect collect flat_map group_by partition sort sort_by min max min_by max_by sum count
       include? each_slice each_with_index each_with_object inject reduce first take drop zip to_h
       tally uniq entries filter_map].each { |n| names << n }
    names.uniq
  end

  # The instance methods Rusp::Record defines (a select alias of the same
  # name gets no reader).
  def self.gen_record_method_names
    names = gen_strings
    %w[record/base record/associations record/callbacks record/validations record/attributes record/json record/search controller/web].each do |f|
      path = File.join(RUSP_HOME, "lib/rusp/#{f}.rb")
      next unless File.exist?(path)
      File.read(path).scan(/^\s*def\s+([a-z_]\w*[?!=]?)/).each { |x| names << x[0].to_s }
    end
    names.uniq
  end

  def self.compile_attributes(fns)
    STREAM_FACTS.clear
    stream_banned = stream_banned_names
    tables = gen_typed_table
    order = gen_strings
    gen_parse_migrations(tables, order)

    # Model classes, with their superclass and (rewritten) source lines.
    names = gen_strings
    supers = gen_strings
    bodies = gen_strings
    files = gen_strings
    Dir.glob("#{gen_dir}/models/**/*.rb").sort.each do |f|
      cur = -1
      File.read(f).each_line do |line|
        if (m = line.match(/\A\s*class\s+([A-Z][\w:]*)\s*<\s*([\w:]+)/))
          names << m[1].to_s
          supers << m[2].to_s
          bodies << ""
          files << f
          cur = bodies.size - 1
        elsif cur >= 0
          bodies[cur] = bodies[cur] + line
        end
      end
    end
    models = gen_strings
    changed = true
    while changed
      changed = false
      names.each_with_index do |n, i|
        next if models.include?(n)
        s = supers[i]
        if s == "ApplicationRecord" || s == "Rusp::Record" || s == "Record" || s == "ActiveRecord::Base" || models.include?(s)
          models << n
          changed = true
        end
      end
    end
    abstracts = gen_strings
    names.each_with_index do |n, i|
      b = bodies[i]
      abstracts << n if n == "ApplicationRecord" || b.match?(/self\.abstract_class\s*=\s*true/) || b.match?(/^\s*primary_abstract_class\b/)
    end
    reserved = gen_reserved_relation_names
    rec_names = gen_record_method_names
    rel_methods = gen_typed_table # name -> ["Class\tparams"]
    assoc_ids = 0
    code = +"# Generated by `rusp build` from db/migrate and app/models. Do not edit.\n"
    registry = +""
    all_src = bodies.join("\n")
    registry << "Rusp::MODEL_CLASSES[\"Rusp::ApiToken\"] = Rusp::ApiToken\n" if all_src.include?("HasApiTokens")
    writers_of = gen_typed_table

    names.each_with_index do |cls, ci|
      next unless models.include?(cls)
      body = bodies[ci]
      lines = body.lines
      clines = lines.map { |l| gen_strip_comment(l.chomp) }
      abstract = abstracts.include?(cls)
      registry << "Rusp::MODEL_CLASSES[#{cls.dump}] = #{cls}\n" unless abstract
      # single-table inheritance: a subclass of a concrete model shares its table
      root = cls
      sti_sub = false
      pi = names.index(supers[ci])
      while pi && models.include?(names[pi]) && !abstracts.include?(names[pi])
        root = names[pi]
        sti_sub = true
        pi = names.index(supers[pi])
      end
      ri = names.index(root).to_i
      tm = bodies[ri].match(/self\.table_name\s*=\s*["':](\w+)/)
      table = tm ? tm[1].to_s : pluralize(underscore(root.split("::").last.to_s))
      own = body.scan(/^\s*def\s+([a-z_]\w*[?!=]?)/).map { |x| x[0].to_s }
      own_class = body.scan(/^\s*def\s+self\.([a-z_]\w*[?!]?)\s*(\(([^)]*)\))?/).map { |x| x[0].to_s + "\t" + x[2].to_s }
      out = +"class #{cls}\n"
      dump = cls.dump
      cols = tables[table]
      colnames = cols.nil? ? gen_strings : cols.map { |c| c.split(":")[0].to_s }
      # Columns whose Ruby value is kept beside the record's slots (typed,
      # serialized, encrypted, normalized, with a declared default): their
      # readers and writers go through read_attribute/write_attribute.
      typed_cols = gen_strings
      clines.each do |line|
        if (tm2 = line.match(/\A\s*(serialize|store|store_accessor|attribute)\s+:(\w+)/))
          typed_cols << tm2[2].to_s
        elsif (tm2 = line.match(/\A\s*(encrypts|normalizes)\s+(.*)\z/))
          tm2[2].to_s.sub(/,\s*\w+:.*\z/, "").scan(/:(\w+)/).each { |x| typed_cols << x[0].to_s }
        end
      end

      if sti_sub
        out << "  def self.base_class; #{root}; end\n"
        out << "  def self.table_info; #{root}.table_info; end\n"
        out << "  def self.table_name; #{table.dump}; end\n"
        out << "  def self.quoted_table; #{("\"" + table + "\"").dump}; end\n"
      end

      # Enums (their attribute reader returns the label).
      enum_attrs = gen_strings
      lines.each do |line|
        e = gen_parse_enum(line)
        next if e.empty?
        attr = e[0]
        enum_attrs << attr
        out << "  def #{attr}; Rusp::Record.enum_label(#{dump}, #{attr.dump}, read_attribute(#{attr.dump})); end\n" unless own.include?(attr)
        out << "  def #{attr}=(v); write_attribute(#{attr.dump}, v); end\n" unless own.include?(attr + "=")
        plural = attr.end_with?("us") || attr.end_with?("ss") ? attr + "es" : pluralize(attr)
        out << "  def self.#{plural}; Rusp::Record.enum_mapping(#{dump}, #{attr.dump}); end\n"
        no_scopes = line.match?(/scopes:\s*false/)
        no_methods = line.match?(/instance_methods:\s*false/)
        e[1].split(",").each do |pair|
          label = pair.split(":", 2)[0].to_s
          val = pair.split(":", 2)[1].to_s
          mname = (e[2].empty? ? "" : e[2] + "_") + label + (e[3].empty? ? "" : "_" + e[3])
          unless no_methods
            out << "  def #{mname}?; read_attribute(#{attr.dump}) == #{val}; end\n"
            out << "  def #{mname}!; update!(#{attr.dump} => #{val}); end\n"
          end
          next if no_scopes
          out << "  def self.#{mname}; where(#{attr}: #{val}); end\n"
          out << "  def self.not_#{mname}; where.not(#{attr}: #{val}); end\n"
          [mname, "not_" + mname].each do |sn|
            (rel_methods[sn] ||= gen_strings) << cls + "\t"
          end
        end
      end

      # Attributes, from the schema. A record keeps its column values in
      # generated ivars, one per column in migration order (Rusp::TableInfo).
      unless abstract || sti_sub
        out << "  def self.table_name; #{table.dump}; end\n" unless tm
        out << "  def self.quoted_table; #{("\"" + table + "\"").dump}; end\n" unless tm
      end
      if cols && !abstract && !sti_sub
        cnames = cols.map { |c| c.split(":")[0].to_s }
        ctypes = cols.map { |c| c.split(":")[1].to_s }
        bools = gen_strings
        ctypes.each_with_index { |t, i| bools << i.to_s if t == "boolean" }
        out << "  RUSP_COLUMNS = [#{cnames.map(&:dump).join(", ")}]\n"
        out << "  def self.rusp_columns; RUSP_COLUMNS; end\n"
        out << (bools.empty? ? "  RUSP_BOOL_SLOTS = Rusp::NO_INDEXES\n" : "  RUSP_BOOL_SLOTS = [#{bools.join(", ")}]\n")
        out << "  def self.rusp_bool_slots; RUSP_BOOL_SLOTS; end\n"
        # Column values in ivars, one per column (no Array per record).
        out << "  #: (Integer) -> untyped\n  def read_slot(s)\n    case s\n"
        cnames.each_index { |i| out << "    when #{i} then @rusp_v#{i}\n" }
        out << "    else @vals[s]\n    end\n  end\n"
        out << "  def slot_set(s, v)\n    case s\n"
        cnames.each_index { |i| out << "    when #{i} then @rusp_v#{i} = v\n" }
        out << "    else @vals[s] = v\n    end\n  end\n"
        out << "  #: (Rusp::SQLite::Statement, Integer) -> void\n  def rusp_fill_cols(st, o)\n"
        cnames.each_index do |i|
          at = i.zero? ? "o" : "o + #{i}"
          out << (ctypes[i] == "boolean" ? "    @rusp_v#{i} = Rusp::Record.bool_cell(st.value(#{at}))\n" : "    @rusp_v#{i} = st.value(#{at})\n")
        end
        out << "  end\n"
        idslot = cnames.index("id")
        out << "  def id; @rusp_v#{idslot}; end\n" if idslot && !own.include?("id")
        cols.each_with_index do |col, slot|
          n = col.split(":")[0].to_s
          type = col.split(":")[1].to_s
          next if n == "id"
          if typed_cols.include?(n) && !enum_attrs.include?(n)
            out << "  def #{n}; read_attribute(#{n.dump}); end\n" unless own.include?(n)
            out << "  def #{n}=(v); write_attribute(#{n.dump}, v); end\n" unless own.include?(n + "=") || type == "virtual"
          elsif !enum_attrs.include?(n)
            # a datetime reads to the second (the stored fraction stays for cache_version and JSON)
            rd = type == "datetime" || type == "timestamp" ? "Rusp::Record.display_time(@rusp_v#{slot})" : "@rusp_v#{slot}"
            out << "  def #{n}; #{rd}; end\n" unless own.include?(n)
            out << "  def #{n}=(v); write_slot(#{slot}, #{n.dump}, v); end\n" unless own.include?(n + "=") || type == "virtual"
          end
          if type == "boolean"
            out << "  def #{n}?; Rusp::Record.truthy?(read_attribute(#{n.dump})); end\n" unless own.include?(n + "?")
          elsif !own.include?(n + "?") && !enum_attrs.include?(n) && !rec_names.include?(n + "?")
            out << "  def #{n}?; !Rusp::Record.blank?(read_attribute(#{n.dump})); end\n"
          end
          gen_dirty_methods(out, n, n, own)
        end
      end

      # What a streamed template loop may read of this model's rows
      # (stream_views): the columns whose reader is the plain slot read
      # generated above, and its plain belongs_to associations.
      if cols && !abstract && !sti_sub
        plain = gen_strings
        cols.each_with_index do |col, slot|
          n = col.split(":")[0].to_s
          next if typed_cols.include?(n) || enum_attrs.include?(n) || own.include?(n) || stream_banned.include?(n)
          plain << "#{n}:#{slot}:#{col.split(":")[1].to_s == "boolean" ? 1 : 0}"
        end
        bts = gen_strings
        clines.each do |line|
          bm = line.match(/\A\s*belongs_to\s+:(\w+)\s*(.*)\z/)
          next unless bm
          a = bm[1].to_s
          opts = bm[2].to_s
          next if own.include?(a) || stream_banned.include?(a) || opts.include?("->") || opts.include?("polymorphic") ||
                  opts.include?("primary_key") || opts.include?("foreign_key")
          cm = opts.match(/class_name:\s*["']([\w:]+)["']/)
          bts << "#{a}:#{cm ? cm[1].to_s : camelize(a)}"
        end
        STREAM_FACTS << "#{cls}|#{plain.join(";")}|#{bts.join(";")}"
      end

      # Associations.
      clines.each do |line|
        m = line.match(/\A\s*(has_many|has_one|belongs_to|has_and_belongs_to_many)\s+:(\w+)(.*)\z/)
        next unless m
        kind = m[1].to_s
        a = m[2].to_s
        through = m[3].to_s.include?("through:")
        if kind == "belongs_to" || kind == "has_one"
          # The reader finds its Association once (slot `assoc_ids` of
          # Rusp::ASSOC_SLOTS) instead of by name on every call.
          out << "  def #{a}; rusp_singular_at(#{assoc_ids}, #{a.dump}); end\n" unless own.include?(a)
          assoc_ids += 1
          out << "  def #{a}=(r); rusp_set_singular(#{a.dump}, r); end\n" unless own.include?(a + "=") || through
          unless through || m[3].to_s.include?("polymorphic: true")
            out << "  def build_#{a}(attrs = nil, **kw); rusp_build_singular(#{a.dump}, attrs.nil? ? kw : attrs); end\n"
            out << "  def create_#{a}(attrs = nil, **kw); rusp_create_singular(#{a.dump}, attrs.nil? ? kw : attrs, false); end\n"
            out << "  def create_#{a}!(attrs = nil, **kw); rusp_create_singular(#{a.dump}, attrs.nil? ? kw : attrs, true); end\n"
          end
          out << "  def reload_#{a}; rusp_reload_singular(#{a.dump}); end\n"
          out << "  def reset_#{a}; rusp_reset_singular(#{a.dump}); end\n"
          if kind == "belongs_to"
            out << "  def #{a}_changed?; rusp_assoc_changed?(#{a.dump}); end\n" unless own.include?(a + "_changed?")
            out << "  def #{a}_previously_changed?; rusp_assoc_previously_changed?(#{a.dump}); end\n"
          end
        else
          out << "  def #{a}; rusp_collection(#{a.dump}); end\n" unless own.include?(a)
          out << "  def #{a}=(list); rusp_set_collection(#{a.dump}, list); end\n" unless own.include?(a + "=")
          ids = singularize(a) + "_ids"
          out << "  def #{ids}; rusp_collection(#{a.dump}).ids; end\n" unless own.include?(ids)
          out << "  def #{ids}=(list); rusp_set_ids(#{a.dump}, list); end\n" unless own.include?(ids + "=")
        end
      end
      clines.each do |line|
        m = line.match(/\A\s*accepts_nested_attributes_for\s+(.*)\z/)
        next unless m
        m[1].to_s.sub(/,\s*\w+:.*\z/, "").scan(/:(\w+)/).each do |x|
          a = x[0].to_s
          out << "  def #{a}_attributes=(attrs); rusp_nested_attributes(#{a.dump}, attrs); end\n" unless own.include?(a + "_attributes=")
        end
      end

      # delegated_type :entryable, types: %w[Message Comment]
      clines.each do |line|
        m = line.match(/\A\s*delegated_type\s+:(\w+)\s*,\s*types:\s*(%w\[([^\]]*)\]|\[([^\]]*)\])/)
        next unless m
        role = m[1].to_s
        types = m[3].nil? ? m[4].to_s.scan(/["'](\w[\w:]*)["']/).map { |x| x[0].to_s } : m[3].to_s.split
        out << "  def #{role}; rusp_singular_at(#{assoc_ids}, #{role.dump}); end\n" unless own.include?(role)
        assoc_ids += 1
        out << "  def #{role}=(r); rusp_set_singular(#{role.dump}, r); end\n" unless own.include?(role + "=")
        out << "  def self.#{role}_types; [" + types.map(&:dump).join(", ") + "]; end\n"
        out << "  def #{role}_class; Rusp::Record.model_class(#{role}_type.to_s); end\n"
        out << "  def #{role}_name; Rusp::Record.underscore(#{role}_type.to_s.split(\"::\").last.to_s); end\n"
        types.each do |t|
          sn = underscore(t.split("::").last.to_s)
          out << "  def #{sn}?; #{role}_type.to_s == #{t.dump}; end\n"
          out << "  def #{sn}; #{sn}? ? #{role} : nil; end\n" unless own.include?(sn)
          out << "  def #{sn}_id; #{sn}? ? #{role}_id : nil; end\n"
          out << "  def self.#{pluralize(sn)}; where(#{role}_type: #{t.dump}); end\n"
          (rel_methods[pluralize(sn)] ||= gen_strings) << cls + "\t"
        end
      end

      # delegate :name, :email, to: :author, prefix: true, allow_nil: true
      clines.each do |line|
        m = line.match(/\A\s*delegate\s+(.*?),\s*to:\s*:(\w+)(.*)\z/)
        next unless m
        target = m[2].to_s
        rest = m[3].to_s
        pre = ""
        if (pm = rest.match(/prefix:\s*(true|:(\w+))/))
          pre = (pm[1].to_s == "true" ? target : pm[2].to_s) + "_"
        end
        nil_ok = rest.match?(/allow_nil:\s*true/)
        m[1].to_s.scan(/:(\w+[?!]?)/).each do |x|
          meth = x[0].to_s
          if nil_ok
            out << "  def #{pre}#{meth}; t = #{target}; t.nil? ? nil : t.#{meth}; end\n"
          else
            out << "  def #{pre}#{meth}; #{target}.#{meth}; end\n"
          end
        end
      end

      # The Attributes API, stores, aliases, secure tokens and passwords.
      vreaders = gen_strings
      clines.each do |line|
        mm = integration_model_macros.find { |x| line.match?(/\A\s*#{x[0]}\b/) }
        unless mm.nil?
          # an integration's model DSL (sluggable :title):
          # its virtual attributes, kept with the record's other extras
          mm[1].to_s.split.each do |a|
            vreaders << a
            out << "  def #{a}; e = @extra; e.nil? ? nil : e[#{a.dump}]; end\n" unless own.include?(a)
            out << "  def #{a}=(v); extra_table[#{a.dump}] = v; rusp_macro_assign(#{mm[0].to_s.dump}, #{a.dump}, v); end\n" unless own.include?(a + "=")
          end
          next
        end
        if (m = line.match(/\A\s*attribute\s+:(\w+)/))
          n = m[1].to_s
          next if colnames.include?(n)
          vreaders << n
          out << "  def #{n}; read_attribute(#{n.dump}); end\n" unless own.include?(n)
          out << "  def #{n}=(v); write_attribute(#{n.dump}, v); end\n" unless own.include?(n + "=")
          out << "  def #{n}?; !Rusp::Record.blank?(read_attribute(#{n.dump})); end\n" unless own.include?(n + "?")
          gen_dirty_methods(out, n, n, own)
        elsif (m = line.match(/\A\s*alias_attribute\s+:(\w+)\s*,\s*:(\w+)/))
          nw = m[1].to_s
          ol = m[2].to_s
          vreaders << nw
          out << "  def #{nw}; read_attribute(#{ol.dump}); end\n" unless own.include?(nw)
          out << "  def #{nw}=(v); write_attribute(#{ol.dump}, v); end\n" unless own.include?(nw + "=")
          out << "  def #{nw}?; !Rusp::Record.blank?(read_attribute(#{ol.dump})); end\n" unless own.include?(nw + "?")
          gen_dirty_methods(out, nw, ol, own)
        elsif (m = line.match(/\A\s*has_secure_token\b\s*:?(\w+)?/))
          n = m[1].nil? || m[1].to_s == "length" || m[1].to_s == "on" ? "token" : m[1].to_s
          out << "  def regenerate_#{n}; rusp_regenerate_token(#{n.dump}); end\n"
        elsif (m = line.match(/\A\s*has_secure_password\b\s*:?(\w+)?/))
          a = m[1].nil? || m[1].to_s == "validations" || m[1].to_s == "reset_token" ? "password" : m[1].to_s
          out << "  def #{a}; e = @extra; e.nil? ? nil : e[#{a.dump}]; end\n" unless own.include?(a)
          vreaders << a << a + "_confirmation" << a + "_challenge"
          out << "  def #{a}=(v); rusp_set_secure_password(#{a.dump}, v); end\n" unless own.include?(a + "=")
          out << "  def #{a}_confirmation; e = @extra; e.nil? ? nil : e[#{(a + "_confirmation").dump}]; end\n"
          out << "  def #{a}_confirmation=(v); extra_table[#{(a + "_confirmation").dump}] = v; end\n"
          out << "  def #{a}_challenge; e = @extra; e.nil? ? nil : e[#{(a + "_challenge").dump}]; end\n"
          out << "  def #{a}_challenge=(v); extra_table[#{(a + "_challenge").dump}] = v; end\n"
          out << "  def authenticate_#{a}(plain); rusp_authenticate(#{a.dump}, plain); end\n"
          out << "  def #{a}_salt; read_attribute(#{(a + "_digest").dump}).to_s[0, 29]; end\n"
          if a == "password"
            out << "  def authenticate(plain); rusp_authenticate(\"password\", plain); end\n" unless own.include?("authenticate")
            out << "  def self.authenticate_by(attrs = nil, **kw); rusp_authenticate_by(\"password\", attrs, kw); end\n" unless own.include?("authenticate_by")
            unless line.match?(/reset_token:\s*false/)
              out << "  def password_reset_token; generate_token_for(\"password_reset\"); end\n"
              out << "  def password_reset_token_expires_in; 900; end\n" # (15 minutes, as Rails 8's has_secure_password)
              out << "  def self.find_by_password_reset_token(t); find_by_token_for(\"password_reset\", t); end\n"
              out << "  def self.find_by_password_reset_token!(t); find_by_token_for!(\"password_reset\", t); end\n"
            end
          end
        end
        if (m = line.match(/\A\s*(validates|validates!|validates_confirmation_of|validates_acceptance_of)\s+(.*)\z/))
          attrs = m[2].to_s.scan(/(?:\A|,)\s*:(\w+)/).map { |x| x[0].to_s }
          rest = m[2].to_s
          conf = m[1].to_s == "validates_confirmation_of" || rest.match?(/confirmation:\s*(true|\{)/)
          acc = m[1].to_s == "validates_acceptance_of" || rest.match?(/acceptance:\s*(true|\{)/)
          attrs.each do |a|
            if conf && !own.include?(a + "_confirmation")
              vreaders << a + "_confirmation"
              out << "  def #{a}_confirmation; e = @extra; e.nil? ? nil : e[#{(a + "_confirmation").dump}]; end\n"
              out << "  def #{a}_confirmation=(v); extra_table[#{(a + "_confirmation").dump}] = v; end\n"
            end
            if acc && !colnames.include?(a) && !own.include?(a)
              vreaders << a
              out << "  def #{a}; e = @extra; e.nil? ? nil : e[#{a.dump}]; end\n"
              out << "  def #{a}=(v); extra_table[#{a.dump}] = v; end\n"
            end
          end
        end
      end
      gen_store_accessors(body).each do |s|
        st = s[0]
        k = s[1]
        meth = s[2]
        vreaders << meth
        out << "  def #{meth}; rusp_store_read(#{st.dump}, #{k.dump}); end\n" unless own.include?(meth)
        out << "  def #{meth}=(v); rusp_store_write(#{st.dump}, #{k.dump}, v); end\n" unless own.include?(meth + "=")
        out << "  def #{meth}_changed?; rusp_store_changed?(#{st.dump}, #{k.dump}); end\n"
        out << "  def #{meth}_was; rusp_store_was(#{st.dump}, #{k.dump}); end\n"
      end

      # Scopes: the lambda's body becomes a class method.
      lines.each_with_index do |line, li|
        sm = line.match(/\A\s*scope\s+:(\w+[?!]?)/)
        next unless sm
        sname = sm[1].to_s
        lam = gen_scope_lambda(lines, li)
        die("app/models: cannot read the lambda of `scope :#{sname}` in #{cls} (write `scope :#{sname}, -> { ... }`)") if lam.empty?
        out << "  def self.#{sname}#{lam[0].empty? ? "" : "(" + lam[0] + ")"}\n    #{lam[1]}\n  end\n"
        (rel_methods[sname] ||= gen_strings) << cls + "\t" + lam[0]
      end
      # Class methods chain on relations too (Post.where(x).recent).
      own_class.each do |entry|
        n = entry.split("\t")[0].to_s
        next if n.start_with?("rusp_") || n.end_with?("=")
        (rel_methods[n] ||= gen_strings) << cls + "\t" + entry.split("\t", 2)[1].to_s
      end

      # Methods made from the class's blocks and lambdas.
      calls0 = gen_strings
      calls1 = gen_strings
      calls2 = gen_strings
      around_fns = gen_strings
      norm = gen_strings
      fns.each do |fn|
        next unless fn[0] == cls && fn[2] != "rel"
        d = gen_fn_def(fn)
        if fn[2] == "class"
          out << "  def self.#{fn[1]}#{d[0]}\n#{fn[4]}\n  end\n"
          norm << fn[1]
          next
        end
        out << "  def #{fn[1]}#{d[0]}\n#{d[1]}#{fn[4]}\n  end\n"
        if fn[5] == "around"
          around_fns << fn[1]
        elsif d[2] == 0
          calls0 << fn[1]
        elsif d[2] == 1
          calls1 << fn[1]
        else
          calls2 << fn[1]
        end
      end
      called = gen_called_names(body)
      names0 = (called[0] + calls0 + gen_zero_arg_methods(body) + vreaders).uniq - called[1]
      names0 << "rusp_password_salt_tail" if body.match?(/^\s*has_secure_password\b/)
      clines.each do |line|
        rm = line.match(/reject_if:\s*:(\w+[?!]?)/)
        calls1 << rm[1].to_s if rm && rm[1].to_s != "all_blank"
      end
      unless names0.empty?
        out << "  def rusp_call(rusp_name)\n    case rusp_name\n" # (not `name`: a method of the model may be called name)
        names0.each { |c| out << "    when #{c.dump} then #{c}\n" }
        out << "    else super\n    end\n  end\n"
      end
      unless calls1.empty?
        out << "  def rusp_call1(rusp_name, a)\n    case rusp_name\n"
        calls1.uniq.each { |c| out << "    when #{c.dump} then #{c}(a)\n" }
        out << "    else super\n    end\n  end\n"
      end
      unless calls2.empty?
        out << "  def rusp_call2(rusp_name, a, b)\n    case rusp_name\n"
        calls2.each { |c| out << "    when #{c.dump} then #{c}(a, b)\n" }
        out << "    else super\n    end\n  end\n"
      end
      unless called[1].empty? && around_fns.empty?
        out << "  def rusp_around(rusp_name, &blk)\n    case rusp_name\n"
        called[1].each { |c| out << "    when #{c.dump} then #{c} { blk.call }\n" }
        around_fns.each { |c| out << "    when #{c.dump} then #{c}(blk)\n" }
        out << "    else super\n    end\n  end\n"
      end
      unless norm.empty?
        out << "  def self.rusp_normalize(fn, value)\n    case fn\n"
        norm.each { |c| out << "    when #{c.dump} then #{c}(value)\n" }
        out << "    else super\n    end\n  end\n"
      end

      # Writers assign_attributes may call (virtual attributes, association writers...).
      writers = gen_model_writers(body, cols)
      writers_of[cls] = writers
      unless writers.empty?
        # Inherit the parent's writers when it has any, else stop here.
        pi = names.index(supers[ci])
        parent_has = false
        while pi && !parent_has
          parent_has = !gen_model_writers(bodies[pi]).empty?
          pi = names.index(supers[pi])
        end
        out << "  def rusp_assign_virtual(key, v)\n    case key\n"
        writers.each { |w| out << "    when #{w.dump} then self.#{w} = v\n" }
        out << (parent_has ? "    else return super\n" : "    else return false\n")
        out << "    end\n    true\n  end\n"
      end
      out << "end\n"
      code << out
    end

    # Scope / enum / class-method dispatch on relations, and the relation
    # methods made from association scopes and default_scope.
    rel = +""
    rel_methods.each do |mname, entries|
      # A name Rusp::Relation already defines keeps its built-in meaning.
      next if reserved.include?(mname)
      params = entries.map { |e| e.split("\t", 2)[1].to_s }.uniq
      sig = params.size == 1 ? params[0] : "*args, **kw"
      fwd = params.size == 1 ? gen_forward_args(params[0]) : "*args, **kw"
      rel << "  def #{mname}#{sig.empty? ? "" : "(" + sig + ")"}\n"
      entries.map { |e| e.split("\t")[0].to_s }.uniq.each do |c|
        rel << "    if @klass == #{c}\n      Rusp::Record.push_scope(self)\n      begin\n" \
               "        return #{c}.#{mname}#{fwd.empty? ? "" : "(" + fwd + ")"}\n      ensure\n        Rusp::Record.pop_scope\n      end\n    end\n"
      end
      rel << "    raise NoMethodError, \"undefined method '#{mname}' for a \" + model_name + \" relation\"\n  end\n"
    end
    rel << gen_assoc_extensions_code.sub(/\Aclass Rusp::Relation\n/, "").sub(/end\n\z/, "") # (association extensions)
    rfns = fns.select { |fn| fn[2] == "rel" }
    rfns.each do |fn|
      d = gen_fn_def(fn)
      rel << "  def #{fn[1]}#{d[0]}\n#{fn[4]}\n  end\n"
    end
    unless rfns.empty?
      rel << "  def rusp_rcall(name, owner)\n    case name\n"
      rfns.each { |fn| rel << "    when #{fn[1].dump} then #{fn[1]}(owner)\n" }
      rel << "    else super\n    end\n  end\n"
    end
    code << "class ActiveRecord::Relation\n" << rel << "end\n" unless rel.empty?

    # validates :email, email: true -> EmailValidator
    vsrc = (app_glob("app/validators/**/*.rb") + app_glob("app/models/**/*.rb")).sort
    vsrc.each do |f|
      File.read(f).scan(/^\s*class\s+([A-Z][\w:]*)Validator\s*<\s*(?:ActiveModel::EachValidator|Rusp::EachValidator)/).each do |x|
        key = underscore(x[0].to_s.split("::").last.to_s)
        registry << "Rusp::EACH_VALIDATORS[#{key.dump}] = #{x[0]}Validator\n"
      end
    end

    # select("... AS n"): a reader `n` on every record (attribute methods
    # for selected aliases).
    allcols = gen_strings
    tables.each_value { |l| l.each { |c| allcols << c.split(":")[0].to_s } }
    aliases = gen_strings
    app_glob("app/**/*.rb").sort.each do |f|
      File.read(f).each_line do |line|
        next unless line.include?("select(") || line.include?("select ")
        line.scan(/\bAS\s+"?([a-z_]\w*)"?/i).each do |x|
          n = x[0].to_s
          aliases << n unless allcols.include?(n) || rec_names.include?(n) || reserved.include?(n) || aliases.include?(n)
        end
      end
    end
    unless aliases.empty?
      code << "class Rusp::Record\n"
      aliases.each { |n| code << "  def #{n}; read_attribute(#{n.dump}); end\n" }
      code << "end\n"
    end

    code << "Rusp::Record.reserve_association_slots(#{assoc_ids})\n"
    code << registry
    # db/seeds.rb is wrapped in RuspSeeds.run by compile_db_tasks, so it
    # never runs at boot.
    File.write("#{gen_dir}/attributes.rb", code)
  end

  # name_changed?, name_was, ... for attribute `n` stored as column `col`.
  def self.gen_dirty_methods(out, n, col, own)
    c = col.dump
    [["#{n}_changed?", "(**o); attribute_changed?(#{c}, **o)"], ["#{n}_was", "; attribute_was(#{c})"],
     ["#{n}_change", "; attribute_change(#{c})"], ["#{n}_in_database", "; attribute_was(#{c})"],
     ["will_save_change_to_#{n}?", "(**o); attribute_changed?(#{c}, **o)"],
     ["saved_change_to_#{n}?", "(**o); saved_change_to_attribute?(#{c}, **o)"],
     ["saved_change_to_#{n}", "; saved_change_to_attribute(#{c})"],
     ["#{n}_before_last_save", "; attribute_before_last_save(#{c})"],
     ["#{n}_previously_changed?", "(**o); saved_change_to_attribute?(#{c}, **o)"],
     ["#{n}_previously_was", "; attribute_before_last_save(#{c})"],
     ["restore_#{n}!", "; restore_attributes([#{c}])"], ["clear_#{n}_change", "; clear_attribute_changes([#{c}])"],
     ["#{n}_before_type_cast", "; attribute_before_type_cast(#{c})"]].each do |pair|
      out << "  def " + pair[0] + pair[1] + "; end\n" unless own.include?(pair[0])
    end
  end

  # Attachments (rusp/storage): for each model that declares
  # `has_one_attached :x` / `has_many_attached :x`, writes plain methods --
  # the `x` reader, an `x=` writer, and save/destroy overrides that attach
  # pending files and purge on destroy -- to tmp/rusp/attachments.rb. Also
  # loads rusp/bcrypt for models with SecurePassword. Answers the
  # manifest lines to add (after the models).
  def self.compile_attachments(lib, root)
    code = +"# Generated by `rusp build` from app/models. Do not edit.\n"
    uses_storage = false
    uses_bcrypt = false
    classes = +""
    app_glob("app/models/**/*.rb").sort.each do |f|
      src = File.read(f)
      uses_bcrypt = true if src.include?("SecurePassword") || src.include?("has_secure_password")
      cm = src.match(/class\s+([A-Z][\w:]*)/)
      next unless cm
      cls = cm[1].to_s
      ones = []
      manys = []
      keep = []
      src.each_line do |line|
        m = line.match(/^\s*has_(one|many)_attached\s+:(\w+)(.*)$/)
        next unless m
        name = m[2].to_s
        (m[1].to_s == "one" ? ones : manys) << name
        keep << name if m[3].to_s.match?(/dependent:\s*(false|nil|:keep)/)
      end
      next if ones.empty? && manys.empty?
      uses_storage = true
      all = ones + manys
      classes << "class #{cls}\n"
      all.each do |n|
        kind = ones.include?(n) ? "AttachedOne" : "AttachedMany"
        classes << "  def #{n}\n    a = @rusp_att_#{n}\n    return a if a\n" \
                   "    a = Rusp::#{kind}.new(self, #{cls.dump}, #{n.dump})\n    @rusp_att_#{n} = a\n    a\n  end\n\n"
        if kind == "AttachedOne"
          classes << "  def #{n}=(file)\n    #{n}.attach(file) unless file.nil?\n  end\n\n"
        else
          classes << "  def #{n}=(files)\n    #{n}.attach_all(files) unless files.nil?\n  end\n\n"
        end
      end
      classes << "  def save(validate: true, context: nil, touch: true)\n    ok = super\n    if ok\n"
      all.each { |n| classes << "      #{n}.rusp_flush\n" }
      classes << "    end\n    ok\n  end\n\n"
      purge = all - keep
      unless purge.empty?
        classes << "  def destroy\n    doomed = " + purge.map { |n| "#{n}.rusp_doomed" }.join(" + ") + "\n" \
                   "    r = super\n    doomed.each(&:purge) if destroyed?\n    r\n  end\n"
      end
      classes << "end\n\n"
    end
    code << classes
    File.write("#{gen_dir}/attachments.rb", code)
    lines = +""
    lines << "require_relative #{File.join(lib, "rusp/crypto/bcrypt").dump}\n" if uses_bcrypt
    lines << "require_relative #{File.join(lib, "rusp/storage/storage").dump}\n" if uses_storage
    lines << "require_relative #{File.join(root, "#{gen_dir}/attachments").dump}\n" if uses_storage
    # (Rusp.storage_service :mirror is a service: storage_mirror; S3, GCS and
    # Azure are integrations: cli/integrations.rb.)
    lines
  end

  # app/channels -> tmp/rusp/channels.rb: each channel's public methods as a
  # `case` (rusp_perform_action: what a client may `perform`), and the
  # registry of channel classes the server builds subscriptions from.
  CHANNEL_HOOKS = %w[subscribed unsubscribed receive initialize rusp_perform_action rusp_perform_view self]
  def self.compile_channels
    code = +"# Generated by `rusp build` from app/channels. Do not edit.\n"
    code << channels_code(app_glob("app/channels/**/*.rb").sort, true)
    File.write("#{gen_dir}/channels.rb", code)
  end

  # ---- telemetry: config/telemetry.rb -> tmp/rusp/telemetry.rb ------------------------------

  TM_KINDS = %w[counter sum last_value summary distribution]
  TM_TEMPLATE = <<~RUBY
    # Telemetry, the dashboard and exporters (docs/telemetry-and-dashboard.md in
    # Rusp). `rusp build` compiles these declarations into plain Ruby
    # (tmp/rusp/telemetry.rb): each line is read, not run.
    Rusp.telemetry do
      # enabled true             # default: on in development only (RUSP_TELEMETRY=1/0 overrides)
      # sample_rate 0.1          # share of traces kept (errors and slow ones always are)
      # slow_ms 500              # a request slower than this is "slow"
      # dashboard true           # compile /rusp/dashboard into release builds too
      #                          #   (production also needs Rusp.dashboard in config/app.rb)
      # prometheus true          # GET /rusp/metrics (RUSP_METRICS_TOKEN protects it)
      # console every: 10        # a summary line on stderr every 10 s
      # otlp "http://127.0.0.1:4318", service: "myapp", every: 10   # OpenTelemetry (job runner)

      # event "orders.placed"    # Rusp::Telemetry.emit("orders.placed", { "total" => 12.5 }, { "plan" => "pro" })
      # counter "orders.placed.count", event: "orders.placed", tags: [:plan]
      # sum "orders.placed.total", event: "orders.placed", measurement: :total
      # distribution "http.latency", event: "rusp.request.stop", measurement: :duration, unit: "ms", tags: [:route]
    end
  RUBY

  # "x" / :x -> x ("" when neither).
  def self.tm_literal(s)
    t = s.to_s.strip
    m = t.match(/\A"([^"]*)"\z/) || t.match(/\A'([^']*)'\z/) || t.match(/\A:([A-Za-z_][\w.]*[?!]?)\z/)
    m ? m[1].to_s : ""
  end

  # [settings, events, metrics]: settings by name; metrics as
  # [kind, name, event, measurement, tags (comma list), unit, description].
  # The telemetry settings (the `Rusp.telemetry do ... end` block the build
  # reads): config/initializers/telemetry.rb, or the older config/telemetry.rb
  # (deprecated: still read, with a warning).
  TELEMETRY_CONFIG = "config/initializers/telemetry.rb"

  #: () -> String
  def self.telemetry_config_file
    return TELEMETRY_CONFIG if File.exist?(TELEMETRY_CONFIG) || !File.exist?("config/telemetry.rb")
    deprecated_path("config/telemetry.rb", TELEMETRY_CONFIG)
  end

  def self.telemetry_config
    cfg = { "enabled" => "", "sample_rate" => "", "slow_ms" => "", "dashboard" => "", "prometheus" => "", "gems" => "",
            "console" => "", "otlp" => "", "otlp_service" => "", "otlp_every" => "" }
    events = [""]
    events.pop
    metrics = [[""]]
    metrics.pop
    path = telemetry_config_file
    return [cfg, events, metrics] unless File.exist?(path)
    names = Rusp::TelemetryEvents::NAMES
    File.read(path).each_line.with_index do |raw, i|
      where = "#{path}:#{i + 1}"
      line = raw.strip
      next if line.empty? || line.start_with?("#") || line == "end" || line.match?(/\ARusp\.telemetry\s*(do|\{)\s*\z/)
      line = line.sub(/\s+#[^"']*\z/, "")
      if (mm = line.match(/\A(enabled|dashboard|prometheus|gems)\s+(true|false)\z/))
        cfg[mm[1].to_s] = mm[2].to_s
      elsif (mm = line.match(/\A(sample_rate|slow_ms)\s+([\d.]+)\z/))
        cfg[mm[1].to_s] = mm[2].to_s
      elsif (mm = line.match(/\Aconsole\s+(?:every:\s*)?(\d+|false|true)\z/))
        v = mm[1].to_s
        cfg["console"] = v == "false" ? "" : v == "true" ? "10" : v
      elsif (mm = line.match(/\Aotlp\s+("[^"]*")(.*)\z/))
        cfg["otlp"] = tm_literal(mm[1].to_s)
        rest = mm[2].to_s
        sv = rest.match(/service:\s*("[^"]*"|:\w+)/)
        cfg["otlp_service"] = tm_literal(sv[1].to_s) if sv
        ev = rest.match(/every:\s*(\d+)/)
        cfg["otlp_every"] = ev[1].to_s if ev
      elsif (mm = line.match(/\Aevent\s+("[^"]*"|:[\w.]+)\z/))
        name = tm_literal(mm[1].to_s)
        die("#{where}: event #{name.inspect} is a framework event") if names.include?(name)
        die("#{where}: bad event name #{name.inspect} (letters, digits, _ and .)") unless name.match?(/\A[\w.]+\z/)
        events << name unless events.include?(name)
      elsif (mm = line.match(/\A(#{TM_KINDS.join("|")})\s+("[^"]*"|:[\w.]+)(.*)\z/))
        kind = mm[1].to_s
        name = tm_literal(mm[2].to_s)
        opts = {}
        mm[3].to_s.scan(/(\w+):\s*("[^"]*"|:[\w.]+|\[[^\]]*\])/).each { |kv| opts[kv[0].to_s] = kv[1].to_s }
        event = tm_literal(opts["event"].to_s)
        die("#{where}: #{kind} #{name.inspect} needs event: \"...\"") if event.empty?
        unless names.include?(event) || events.include?(event)
          die("#{where}: unknown event #{event.inspect} (declare it with `event #{event.inspect}` first, or use a rusp.* event)")
        end
        meas = tm_literal(opts["measurement"].to_s)
        meas = "duration" if meas.empty? && kind != "counter" && names.include?(event)
        die("#{where}: #{kind} #{name.inspect} needs measurement: :name") if meas.empty? && kind != "counter"
        tags = opts["tags"].to_s.delete("[]").split(",").map { |t| tm_literal(t) }.reject(&:empty?)
        tags.each { |t| die("#{where}: bad tag #{t.inspect}") unless t.match?(/\A\w+\z/) }
        die("#{where}: at most 4 tags per metric") if tags.size > 4
        metrics << [kind, name, event, meas, tags.join(","), tm_literal(opts["unit"].to_s), tm_literal(opts["description"].to_s)]
      else
        die("#{where}: cannot read `#{line}` (the settings of docs/telemetry-and-dashboard.md)")
      end
    end
    [cfg, events, metrics]
  end

  # Is the dashboard compiled into this build? Development builds always;
  # release builds when config/telemetry.rb says `dashboard true`, or the
  # app configures access (Rusp.dashboard) in config/.
  def self.dashboard_compiled?(mode, dev)
    return false if mode == "runner"
    cfg = telemetry_config[0]
    return false if cfg["dashboard"] == "false"
    return true if cfg["dashboard"] == "true"
    # An app that mounts Rusp's tools in config/routes.rb has the dashboard
    # exactly when a line mounts it (cli/modules.rb).
    return mode == "app" && tool_mounted?("dashboard") if tools_app?
    return true if mode == "app" && dev
    Dir.glob("config/*.rb").any? { |f| File.read(f).match?(/^\s*Rusp\.dashboard\b/) }
  end

  # tmp/rusp/telemetry.rb: settings, the app's events and metrics, and one
  # generated `case` that updates the metrics of each event.
  def self.compile_telemetry(dashboard, uses_db)
    parsed = telemetry_config
    cfg = parsed[0]
    events = parsed[1]
    metrics = parsed[2]
    names = Rusp::TelemetryEvents::NAMES
    code = +"# Generated by `rusp build` from #{telemetry_config_file}. Do not edit.\n"
    code << "module Rusp\n  module Telemetry\n"
    code << "    FLAGS[0] = #{cfg["enabled"] == "true" ? 1 : cfg["enabled"] == "false" ? 0 : -1}\n"
    code << "    FLAGS[1] = #{cfg["prometheus"] == "true" ? 1 : 0}\n"
    code << "    FLAGS[2] = #{dashboard ? 1 : 0}\n"
    code << "    SETTINGS[0] = #{cfg["sample_rate"].to_f}\n" unless cfg["sample_rate"].empty?
    code << "    SETTINGS[1] = #{cfg["slow_ms"].to_f}\n" unless cfg["slow_ms"].empty?
    code << "    SETTINGS[2] = #{cfg["console"].to_f}\n" unless cfg["console"].empty?
    code << "    SETTINGS[3] = #{cfg["otlp_every"].to_f}\n" unless cfg["otlp_every"].empty?
    code << "    STRINGS[0] = #{cfg["otlp"].dump}\n" unless cfg["otlp"].empty?
    svc = cfg["otlp_service"].empty? ? app_name : cfg["otlp_service"]
    code << "    STRINGS[1] = #{svc.dump}\n"
    code << "\n    def self.spinel_revision\n      #{spinel_revision.dump}\n    end\n"
    # the dispatch: one `when` per event that has metrics
    ids = {}
    events.each_with_index { |e, i| ids[e] = Rusp::TelemetryEvents::FIRST_APP_EVENT + i }
    names.each_with_index { |e, i| ids[e] = i }
    by_event = {}
    metrics.each_with_index do |mt, i|
      id = ids[mt[2].to_s].to_i
      (by_event[id] ||= []) << i
    end
    code << "\n    #: (Integer, Hash[String, Float], Hash[String, String]) -> void\n    def self.rusp_metric_dispatch(id, m, meta)\n"
    unless by_event.empty?
      code << "      case id\n"
      by_event.keys.sort.each do |id|
        code << "      when #{id}\n"
        by_event[id].each do |i|
          mt = metrics[i]
          tags = mt[4].to_s.split(",")
          tag_expr = tags.empty? ? "\"\"" : tags.each_with_index.map { |t, k| "#{(k == 0 ? "" : ",") + t + "="}".dump + " + Telemetry.tag_value(meta, #{t.dump})" }.join(" + ")
          value = mt[0] == "counter" ? (mt[3].to_s.empty? ? "1.0" : "Telemetry.measurement(m, #{mt[3].to_s.dump})") : "Telemetry.measurement(m, #{mt[3].to_s.dump})"
          code << "        Telemetry.record_sample(#{i}, #{tag_expr}, #{value})\n"
        end
      end
      code << "      end\n"
    end
    code << "      nil\n    end\n"
    if File.exist?("config/credentials.yml.enc")
      code << "  end\n\n  module Dashboard\n    def self.credentials_pair\n" \
              "      c = Rusp.credentials\n      [c.dig(:dashboard, :username).to_s, c.dig(:dashboard, :password).to_s]\n    end\n"
    end
    code << "  end\nend\n\n"
    events.each { |e| code << "Rusp::Telemetry.define_event(#{e.dump})\n" }
    metrics.each do |mt|
      args = [mt[1], mt[0], mt[2], mt[3], mt[4], mt[5], mt[6]].map { |x| x.to_s.dump }
      code << "Rusp::Telemetry.define_metric(#{args.join(", ")})\n"
    end
    code << "Rusp::Telemetry.enable! if Rusp::Telemetry.wanted?(#{dashboard})\n"
    File.write("#{gen_dir}/telemetry.rb", code)
    cfg
  end

  # Manifest lines for telemetry, after the service libraries.
  def self.telemetry_requires(m, lib, root, uses_db, dashboard, cfg)
    m << "require_relative #{File.join(root, "#{gen_dir}/telemetry").dump}\n"
    m << "require_relative #{File.join(lib, "rusp/telemetry/db").dump}\n" if uses_db
    report = dashboard || cfg["prometheus"] == "true" || !cfg["console"].empty? || !cfg["otlp"].empty?
    m << "require_relative #{File.join(lib, "rusp/telemetry/report").dump}\n" if report
    # (the OTLP exporter and Sentry are integrations: lib/rusp/integrations/otel, sentry)
    if dashboard
      t = $rusp_cli_tools.find { |x| x[1] == "dashboard" } # (its gem's build-time half: gems/rusp_dashboard/cli.rb)
      send("dashboard_requires", m, uses_db) unless t.nil?
    end
  end

  # The channel classes of `files` -> their rusp_perform_action and the
  # registry (`app` adds the live/Turbo channels the app uses).
  def self.channels_code(files, app)
    code = +""
    names = []
    classes = scan_class_files(files)
    stateless = stateless_classes(classes, %w[Rusp::Channel Rusp::CableConnection])
    classes.each do |c|
      cls = c[0].to_s
      next unless c[1].to_s.end_with?("Channel") || c[1].to_s.end_with?("Connection")
      # A class whose objects hold nothing of their own: one object serves
      # every socket that needs one, and an idle socket needs none
      # (Rusp::Channel#rusp_stateless?).
      code << "class #{cls}\n  def rusp_stateless?\n    true\n  end\nend\n\n" if stateless.include?(cls)
      # A connection class with no `connect` anywhere in its chain: nothing
      # of the app's runs at an upgrade, which the server then answers in
      # C (Rusp::CableConnection#rusp_connects?).
      if c[1].to_s.end_with?("Connection") && !connects?(c, classes)
        code << "class #{cls}\n  def rusp_connects?\n    false\n  end\nend\n\n"
      end
      next unless c[1].to_s.end_with?("Channel")
      names << cls
      acts = c[2].reject { |mm| CHANNEL_HOOKS.include?(mm[0].to_s) }
      next if acts.empty?
      # Actions that read `data` only by key, or hand it whole to transmit
      # or Rusp.broadcast, run on the message's bytes (Rusp::CableData,
      # Channel#rusp_perform_view); a parsed Hash reaches them wrapped.
      view = acts.select { |a| view_safe_action?(c[3].to_s, a[0].to_s, a[1].to_s) }
      code << "class #{cls}\n  def rusp_perform_action(action, data)\n    case action\n"
      acts.each do |a|
        arg = a[1].to_s.empty? ? "" : view.include?(a) ? "(Rusp::CableData.wrap(data))" : "(data)"
        code << "    when #{a[0].to_s.dump} then #{a[0]}#{arg}\n"
      end
      code << "    else super(action, data)\n    end\n  end\n"
      unless view.empty?
        code << "\n  def rusp_perform_view(action, data)\n    case action\n"
        view.each { |a| code << "    when #{a[0].to_s.dump} then #{a[0]}#{a[1].to_s.empty? ? "" : "(data)"}\n" }
        code << "    else return false\n    end\n    true\n  end\n"
      end
      code << "end\n\n"
    end
    code << channel_registry(names, files, app)
    code
  end

  # Whether connection class `c` (scan_class_files) or one of its parents
  # defines `connect`. A parent outside the scanned files other than the
  # framework's own counts as one that does.
  CONNECTION_ROOTS = %w[Rusp::CableConnection CableConnection ActionCable::Connection::Base]
  def self.connects?(c, classes)
    seen = []
    while c
      return true if File.read(c[3].to_s).match?(/^\s*def\s+connect\b/)
      parent = c[1].to_s
      return false if CONNECTION_ROOTS.include?(parent)
      return true if seen.include?(parent)
      seen << parent
      c = classes.find { |k| k[0].to_s == parent || k[0].to_s.split("::").last == parent.split("::").last }
    end
    true
  end

  # An action's code: the lines after its `def` up to the `end` at the
  # def's own indentation (or the rest of a one-line def); nil when it
  # cannot be told.
  def self.method_body(file, name)
    lines = File.read(file).lines
    lines.each_with_index do |line, i|
      m = line.match(/^(\s*)def\s+#{Regexp.escape(name)}(?![\w?!=])(.*)$/)
      next unless m
      ind = m[1].to_s
      rest = m[2].to_s.sub(/\A\s*\([^)]*\)/, "")
      return rest.sub(/\A\s*=/, "") if rest.match?(/\A\s*=(?!=)/) # an endless def
      return rest.sub(/\A\s*;/, "").sub(/\bend\s*\z/, "") if rest.match?(/\A\s*;.*\bend\s*\z/)
      body = +""
      j = i + 1
      while j < lines.size
        l = lines[j]
        return body if l.match?(/^#{Regexp.escape(ind)}end\b/)
        body << l
        j += 1
      end
      return nil
    end
    nil
  end

  # Code an action whose `data` is a view must not hold: anything that
  # could keep `data`, or reach it later, past the action's return.
  VIEW_UNSAFE = /\b(?:binding|eval|instance_eval|instance_exec|instance_variable_set|send|public_send|method|lambda|proc|Proc|Thread|Fiber|define_method|super|yield|after|later)\b|->/
  # Whether action `name` of `file`, taking `param` (its parameter list),
  # uses its data only as a view allows: `data["key"]` / `data[:key]`
  # reads, `data.key?("key")`, `transmit(data)` and `Rusp.broadcast(..., data)`.
  def self.view_safe_action?(file, name, param)
    pr = param.strip
    return true if pr.empty?
    return false unless pr.match?(/\A[a-z_]\w*\z/)
    body = method_body(file, name)
    return false if body.nil? || body.match?(VIEW_UNSAFE)
    q = Regexp.escape(pr)
    # (a key: a String literal with no escape or interpolation, or a Symbol)
    t = body.gsub(/\b#{q}\[\s*(?:"[^"#\x5c]*"|'[^'\x5c]*'|:\w+)\s*\](?!\s*(?:[-+*\/%|&^]|<<|>>|\*\*|\|\||&&)?=(?![=~]))/, "_")
    t = t.gsub(/\b#{q}\.key\?\(\s*(?:"[^"#\x5c]*"|'[^'\x5c]*'|:\w+)\s*\)/, "_")
    t = t.gsub(/\btransmit\s*\(\s*#{q}\s*\)/, "_")
    t = t.gsub(/(\bRusp\.broadcast\s*\((?:[^()]|\([^()]*\))*?,\s*)#{q}(\s*\))/, "\\1_\\2")
    !t.match?(/\b#{q}\b/)
  end

  # The classes of `classes` (scan_class_files) whose source never gives an
  # object state of its own -- no instance variable written, no attribute
  # writer, no module mixed in -- and whose parent is one of `roots` or
  # such a class itself. Read per file: a file with one stateful class
  # makes every class in it stateful.
  STATE_WRITE = /@\w+\s*(?:\|\||&&|[-+*\/%|&^]|<<|>>|\*\*)?=(?![=~>])|\binstance_variable_set\b|\battr_(?:writer|accessor)\b|^\s*(?:include|extend|prepend)\s|\bdefine_method\b|\bsend\s*\(|\bpublic_send\b/
  def self.stateless_classes(classes, roots)
    clean = {}
    classes.each { |c| clean[c[3].to_s] = !File.read(c[3].to_s).match?(STATE_WRITE) unless clean.key?(c[3].to_s) }
    by_name = {}
    classes.each { |c| by_name[c[0].to_s] = c; by_name[c[0].to_s.split("::").last.to_s] ||= c }
    out = []
    changed = true
    while changed
      changed = false
      classes.each do |c|
        cls = c[0].to_s
        next if out.include?(cls) || !clean[c[3].to_s]
        parent = c[1].to_s
        ok = roots.include?(parent)
        unless ok
          pc = by_name[parent] || by_name[parent.split("::").last.to_s]
          ok = !pc.nil? && out.include?(pc[0].to_s)
        end
        next unless ok
        out << cls
        changed = true
      end
    end
    out
  end

  # The channels a client may subscribe to, by name: the app's, plus the
  # live-component and Turbo stream channels when the app uses them (so
  # other apps do not link them).
  def self.channel_registry(names, files, app)
    all = names.dup
    all << "Rusp::LiveChannel" if app && (!scan_classes("app/live").empty? || $rusp_cli_dashboard == true || $rusp_cli_tool_live == true) # the tools are live views
    all << "Turbo::StreamsChannel" if app && uses_turbo_streams?
    code = +""
    unless all.empty? # no channels: no registry (every subscription is rejected)
      code << "Rusp.channels do |name|\n  case name\n"
      all.each { |n| code << "  when #{n.dump}#{n == "Rusp::LiveChannel" ? ", \"Live\"" : ""} then #{n}.new\n" } # (rusp.js subscribes to live views as "Live")
      code << "  end\nend\n"
    end
    code << compat_cable_code(files) # ApplicationConnection / ApplicationCable::Connection (cli/compat.rb)
    code
  end

  def self.uses_turbo_streams?
    (app_glob("app/**/*.erb") + app_glob("app/**/*.rb")).any? { |f| src_read(f).match?(/turbo_stream_from|broadcast_\w+_to/) }
  end

  # ---- controller dispatch (no `send`, no `const_get`, no `method_missing`) ----

  # What the dispatch generator knows about one class or module of the
  # app's controller code, read from its source.
  class CtrlInfo
    attr_accessor :name #: String
    attr_accessor :parent #: String
    attr_accessor :is_module #: bool
    attr_accessor :publics #: Array[String]
    attr_accessor :privates #: Array[String]
    attr_accessor :params #: Hash[String, String]
    attr_accessor :callbacks #: Array[String]
    attr_accessor :arounds #: Array[String]
    attr_accessor :handlers #: Array[String]
    attr_accessor :includes #: Array[String]
    attr_accessor :etaggers #: Array[String]

    def initialize(name, parent, is_module)
      @name = name
      @parent = parent
      @is_module = is_module
      @publics = [""]
      @publics.pop
      @privates = [""]
      @privates.pop
      @params = { "" => "" }
      @params.delete("")
      @callbacks = [""]
      @callbacks.pop
      @arounds = [""]
      @arounds.pop
      @handlers = [""]
      @handlers.pop
      @includes = [""]
      @includes.pop
      @etaggers = [""]
      @etaggers.pop
    end
  end

  CALLBACK_DECLS = %w[before_action after_action prepend_before_action append_before_action
                      prepend_after_action append_after_action]
  AROUND_DECLS = %w[around_action prepend_around_action append_around_action]

  # The symbol (or string) arguments of a declaration, up to its first
  # keyword argument: `before_action :a, :b, only: [:x]` -> ["a", "b"].
  def self.decl_names(args)
    names = [""]
    names.pop
    rest = args.to_s
    kw = rest.index(/\b\w+:\s/)
    rest = rest[0, kw].to_s if kw
    rest.scan(/[:"'](\w+[?!]?)/).each do |x|
      n = x[0].to_s
      names << n unless n.empty? || names.include?(n)
    end
    names
  end

  # Can `def name(params)` be called with no arguments?
  def self.no_arg_callable?(params)
    p = params.strip
    return true if p.empty?
    p.split(",").all? do |a|
      x = a.strip
      x.include?("=") || x.start_with?("*") || x.start_with?("&") || x.match?(/\A\w+:\s*\S/)
    end
  end

  # Reads classes and modules (their public and private methods, callback
  # and rescue_from declarations, includes) from Ruby sources. Nesting is
  # followed by indentation (`module Api` / `class X` ... the `end` at the
  # same column), as Rusp's generators and the Ruby style guide write it.
  def self.scan_controller_sources(files)
    found = [CtrlInfo.new("", "", true)]
    found.pop
    singleton = CtrlInfo.new("", "", true) # stands for `class << self`
    files.each do |f|
      # The open classes/modules: their column, info and visibility.
      st_indent = [0]
      st_indent.pop
      st_info = [singleton]
      st_info.pop
      st_priv = [false]
      st_priv.pop
      heredoc = ""
      # (callbacks, handlers and etags given as blocks read as the methods
      # the build makes of them: cli/lowering.rb)
      lower_controller_blocks(lower_class_settings(src_read(f)), cb_key(f)).each_line do |raw|
        line = raw.chomp
        unless heredoc.empty?
          heredoc = "" if line.strip == heredoc
          next
        end
        if (h = line.match(/<<[~-]?(['"]?)([A-Z_]\w*)\1/))
          heredoc = h[2].to_s
        end
        next if line.strip.start_with?("#")
        indent = line.length - line.lstrip.length
        if line.match?(/\A\s*end\b/)
          if !st_indent.empty? && st_indent.last == indent
            st_indent.pop
            st_info.pop
            st_priv.pop
          end
          next
        end
        if line.match?(/\A\s*class\s*<<\s*self\b/)
          st_indent << indent
          st_info << singleton
          st_priv << true
          next
        end
        if (m = line.match(/\A\s*(class|module)\s+([A-Z][\w:]*)\s*(?:<\s*([A-Z][\w:]*))?/))
          prefix = ""
          st_info.reverse_each do |e|
            if !e.equal?(singleton)
              prefix = e.name + "::"
              break
            end
          end
          info = CtrlInfo.new(prefix + m[2].to_s, m[3].to_s, m[1].to_s == "module")
          found << info
          # A one-line body (`module Api; end`) closes at once.
          unless line.match?(/;\s*end\s*\z/)
            st_indent << indent
            st_info << info
            st_priv << false
          end
          next
        end
        next if st_info.empty?
        info = st_info.last
        next if info.equal?(singleton)
        if line.match?(/\A\s*(private|protected)\s*\z/)
          st_priv[st_priv.size - 1] = true
          next
        elsif line.match?(/\A\s*public\s*\z/)
          st_priv[st_priv.size - 1] = false
          next
        elsif (m = line.match(/\A\s*(?:private|protected)\s+(:\w.*)\z/))
          decl_names(m[1].to_s).each do |n|
            info.publics.delete(n)
            info.privates << n unless info.privates.include?(n)
          end
          next
        end
        if (m = line.match(/\A\s*((?:private|protected)\s+)?def\s+(self\.)?([a-z_]\w*[?!=]?)\s*(\(?)(.*)\z/))
          next unless m[2].to_s.empty?
          name = m[3].to_s
          next if name.end_with?("=")
          params = m[5].to_s
          params = params.sub(/\).*\z/, "") unless m[4].to_s.empty?
          params = "" if m[4].to_s.empty? && !params.match?(/\A[a-z_*&]/)
          params = params.sub(/\s*[;#].*\z/, "") if m[4].to_s.empty?
          info.params[name] = params.strip
          info.etaggers << name if name.start_with?("rusp_etag_") && !info.etaggers.include?(name) # (an `etag { }` block: cli/lowering.rb)
          if st_priv.last || !m[1].to_s.empty?
            info.privates << name unless info.privates.include?(name)
          else
            info.publics << name unless info.publics.include?(name)
          end
          next
        end
        # (a lowered block: `before_action :rusp_cb_k_1; def rusp_cb_k_1` defines the method too)
        if (lm = line.match(/;\s*def\s+(rusp_(?:cb|rescue|etag)_\w+)(\(([^)]*)\))?/))
          info.params[lm[1].to_s] = lm[3].to_s.strip
          info.privates << lm[1].to_s unless info.privates.include?(lm[1].to_s)
        end
        if (m = line.match(/\A\s*(\w+)\s*\(?\s*(.*)\z/))
          word = m[1].to_s
          if CALLBACK_DECLS.include?(word)
            decl_names(m[2].to_s).each { |n| info.callbacks << n unless info.callbacks.include?(n) }
          elsif word == "require_valid_signature" # (a before_action of the framework's: signed URLs)
            info.callbacks << "rusp_require_signature" unless info.callbacks.include?("rusp_require_signature")
          elsif AROUND_DECLS.include?(word)
            decl_names(m[2].to_s).each { |n| info.arounds << n unless info.arounds.include?(n) }
          elsif word == "rescue_from"
            if (w = m[2].to_s.match(/with:\s*[:"']?(\w+[?!]?)/))
              n = w[1].to_s
              info.handlers << n unless info.handlers.include?(n)
            end
          elsif word == "include"
            m[2].to_s.scan(/[A-Z][\w:]*/).each { |inc| info.includes << inc.to_s }
          end
        end
      end
    end
    found
  end

  def self.find_info(infos, name, scope)
    if !scope.empty?
      parts = scope.split("::")
      while !parts.empty?
        full = parts.join("::") + "::" + name
        hit = infos.find { |i| i.name == full }
        return hit if hit
        parts.pop
      end
    end
    infos.find { |i| i.name == name }
  end

  # The class and its ancestors among the scanned classes, nearest first.
  def self.info_chain(infos, info)
    chain = [info]
    cur = info
    while !cur.parent.empty?
      scope = cur.name.include?("::") ? cur.name[0, cur.name.rindex("::").to_i].to_s : ""
      nxt = find_info(infos, cur.parent, scope)
      break if nxt.nil? || nxt.is_module || chain.include?(nxt)
      chain << nxt
      cur = nxt
    end
    chain
  end

  CONTROLLER_BASES = %w[Rusp::Controller Controller ActionController::Base ActionController::API ActionController::Metal]

  def self.controller_info?(infos, info)
    return false if info.is_module
    chain = info_chain(infos, info)
    root = chain.last.parent
    return true if CONTROLLER_BASES.include?(root)
    # A parent outside the scanned sources: trust the naming convention.
    info.name.end_with?("Controller") && root.end_with?("Controller")
  end

  # `def name(params)` as declared in the chain or a module it includes;
  # nil when no scanned source defines it.
  def self.def_params(infos, chain, name)
    chain.each do |c|
      return c.params[name] if c.params.key?(name)
      c.includes.each do |inc|
        mod = find_info(infos, inc, "")
        return mod.params[name] if mod && mod.params.key?(name)
      end
    end
    nil
  end

  # A class's `rusp_<kind>_id(name)` (boot: a name to its number, -1 for
  # none) and `rusp_<kind>(id)` (per request: a `case` over integer
  # literals, which C compiles to a jump table, calling the method).
  # Methods named like a class-body macro: a call with no receiver would
  # compile as the macro, so the generated code calls them on self.
  MACRO_NAMED = %w[attr attr_reader attr_writer attr_accessor include extend prepend private public protected
                   module_function define_method alias_method private_constant]

  #: (String) -> String
  def self.self_call(call)
    name = call[/\A[a-z_]\w*[?!]?/].to_s
    MACRO_NAMED.include?(name) ? "self." + call : call
  end

  def self.dispatch_pair(kind, names, extra, fallback)
    return "" if names.empty?
    s = +"  def self.rusp_#{kind}_id(name)\n    case name\n"
    names.each_with_index { |n, i| s << "    when #{n.dump} then #{i}\n" }
    # Callbacks a framework macro declares are numbered by the framework.
    s << (kind == "callback" ? "    else rusp_framework_callback_id(name)\n" : "    else -1\n")
    s << "    end\n  end\n\n"
    s << "  def rusp_#{kind}(id#{extra})\n    case id\n"
    names.each_with_index { |n, i| s << "    when #{i} then #{self_call(yield(n))}\n" }
    other = if !fallback.empty? then fallback
            elsif kind == "callback" then "rusp_framework_callback(id)"
            else "rusp_no_#{kind}(id)"
            end
    s << "    else #{other}\n    end\n    nil\n  end\n\n"
    s
  end

  # around_action methods: numbered at boot, called per request with the
  # rest of the chain as their block.
  def self.around_dispatch(names)
    return "" if names.empty?
    s = +"  def self.rusp_around_id(name)\n    case name\n"
    names.each_with_index { |n, i| s << "    when #{n.dump} then #{i}\n" }
    s << "    else -1\n    end\n  end\n\n"
    s << "  def rusp_around_callback(id, &blk)\n    case id\n"
    names.each_with_index { |n, i| s << "    when #{i} then #{n} { blk.call }\n" }
    s << "    else rusp_no_callback(id)\n    end\n    nil\n  end\n\n"
    s
  end

  # Ruby for every controller class in `files`: its action, callback and
  # rescue dispatch as `case` statements over literal names, its entry in
  # Rusp::CONTROLLERS, and the app's ApplicationConnection if any.
  def self.dispatch_code(files)
    infos = scan_controller_sources(files)
    # the modules of the Gemfile's gems (a concern's `included do
    # before_action :x end`), and the ones the build mixes into every
    # controller from a gem's load hook (cli/lowering.rb)
    gem_infos = scan_controller_sources(dispatch_gem_files)
    base_mods = [""].first(0)
    $rusp_cli_hook_mixins.each do |l|
      hm = l.delete_prefix("after:").match(/\AActionController::Base\.include\(([\w:]+)\)/)
      base_mods << hm[1].to_s if hm
    end
    code = +""
    regs = +""
    infos.each do |info|
      next unless controller_info?(infos, info)
      chain = info_chain(infos, info)
      # the callbacks, handlers and around callbacks the chain's modules
      # declare (a module including modules too), and the base's
      mods = dispatch_modules(infos + gem_infos, chain)
      if CONTROLLER_BASES.include?(chain.last.parent)
        base_mods.each { |bm| dispatch_module_closure(infos + gem_infos, bm, "", mods) }
      end
      own_mods = dispatch_modules(infos + gem_infos, [info])
      own_mods = mods if CONTROLLER_BASES.include?(info.parent)
      actions = [""]
      actions.pop
      callbacks = [""]
      callbacks.pop
      handlers = [""]
      handlers.pop
      arounds = [""]
      arounds.pop
      own_actions = false
      chain.each_with_index do |c, ci|
        c.publics.each do |a|
          next if a.start_with?("rusp_") || actions.include?(a)
          # made private again nearer the class?
          next if chain[0, ci + 1].any? { |d| d.privates.include?(a) }
          next unless no_arg_callable?(c.params[a].to_s)
          actions << a
          own_actions = true if ci == 0
        end
        c.callbacks.each { |n| callbacks << n unless callbacks.include?(n) }
        c.handlers.each { |n| handlers << n unless handlers.include?(n) }
        c.arounds.each { |n| arounds << n unless arounds.include?(n) }
      end
      mods.each do |mi|
        mi.callbacks.each { |n| callbacks << n unless callbacks.include?(n) }
        mi.handlers.each { |n| handlers << n unless handlers.include?(n) }
        mi.arounds.each { |n| arounds << n unless arounds.include?(n) }
      end
      # A class that declares nothing itself (nor through the modules it
      # includes) inherits its parent's dispatch.
      callbacks = callbacks[0, 0].to_a if info.callbacks.empty? && own_mods.none? { |mi| !mi.callbacks.empty? }
      handlers = handlers[0, 0].to_a if info.handlers.empty? && own_mods.none? { |mi| !mi.handlers.empty? }
      arounds = arounds[0, 0].to_a if info.arounds.empty? && own_mods.none? { |mi| !mi.arounds.empty? }
      actions = actions[0, 0].to_a unless own_actions
      etags = [""].first(0)
      chain.reverse_each { |c| c.etaggers.each { |n| etags << n unless etags.include?(n) } }
      mods.each { |mi| mi.etaggers.each { |n| etags << n unless etags.include?(n) } }
      code << "class #{info.name}\n"
      unless etags.empty?
        # the `etag { }` blocks' values join what fresh_when and stale? put in the ETag
        code << "  def rusp_etag_viewer\n    out = +super\n"
        etags.each { |n| code << "    out << \"|\" << Rusp.etag_source(#{n})\n" }
        code << "    out\n  end\n\n"
      end
      code << dispatch_pair("action", actions, "", "") { |a| a }
      code << dispatch_pair("callback", callbacks, "", "") { |n| n }
      code << around_dispatch(arounds)
      code << dispatch_pair("rescue", handlers, ", error", "raise error") do |n|
        ps = def_params(infos, chain, n)
        # rescue_from handlers take the error, unless declared without parameters.
        !ps.nil? && ps.strip.empty? ? n : "#{n}(error)"
      end
      code << "end\n\n"
      regs << "Rusp::CONTROLLERS[#{info.name.dump}] = #{info.name}\n" if info.name.end_with?("Controller")
    end
    code << regs
    code
  end

  # The Ruby files of the Gemfile's gems the build compiles (lowered copies
  # where cli/lowering.rb made them), for their modules' declarations.
  #: () -> Array[String]
  def self.dispatch_gem_files
    out = [""].first(0)
    $rusp_cli_gem_found.each do |g|
      g.paths.each do |f|
        lf = g.lowered_dir.empty? ? f : File.join(g.lowered_dir, f.delete_prefix(g.dir + "/"))
        out << (File.file?(lf) ? lf : f)
      end
    end
    out.select { |f| File.file?(f) }
  end

  # The modules a chain of classes includes (and the modules they include).
  #: (Array[RuspCLI::CtrlInfo], Array[RuspCLI::CtrlInfo]) -> Array[RuspCLI::CtrlInfo]
  def self.dispatch_modules(infos, chain)
    out = [CtrlInfo.new("", "", true)].first(0)
    chain.each do |c|
      scope = c.name.include?("::") ? c.name[0, c.name.rindex("::").to_i].to_s : ""
      c.includes.each { |inc| dispatch_module_closure(infos, inc, c.name.empty? ? scope : c.name, out) }
    end
    out
  end

  #: (Array[RuspCLI::CtrlInfo], String, String, Array[RuspCLI::CtrlInfo]) -> void
  def self.dispatch_module_closure(infos, name, scope, out)
    mi = find_info(infos, name, scope)
    return if mi.nil? || !mi.is_module || out.include?(mi)
    out << mi
    s = mi.name.include?("::") ? mi.name[0, mi.name.rindex("::").to_i].to_s : ""
    mi.includes.each { |inc| dispatch_module_closure(infos, inc, mi.name.empty? ? s : mi.name, out) }
  end

  # The names of the methods Rusp's lib/ defines, kept in the cache folder
  # by the files' sizes and times (read again when one changes): 4.7 MB of
  # Ruby not read and scanned on every build.
  #: () -> Array[String]
  def self.framework_def_names
    files = Dir.glob(File.join(RUSP_HOME, "lib/**/*.rb")).sort
    key = Rusp::Digest::SHA256.hexdigest(files.map { |f| "#{f} #{File.size(f)} #{File.mtime(f).to_f}" }.join("\n"))[0, 16].to_s
    path = File.join(RUSP_CACHE_DIR, "def_names", key + ".txt")
    begin
      return File.read(path).split("\n") if File.exist?(path)
    rescue SystemCallError
      nil
    end
    names = { "" => true }
    names.delete("")
    files.each { |f| File.read(f).scan(/\bdef\s+(?:self\.)?(\w+)/).each { |x| names[x[0].to_s] = true } }
    begin
      mkdir_p(File.dirname(path))
      tmp = "#{path}.#{Process.pid}"
      File.write(tmp, names.keys.sort.join("\n"))
      File.rename(tmp, path)
    rescue SystemCallError
      nil # (a read-only cache: scanned again next time)
    end
    names.keys
  end

  # Every `*_path` / `*_url` helper the sources call (a bare call, not a
  # method of another object), less the ones they or Rusp define as
  # methods: each becomes a real method on Rusp::Controller.
  def self.route_helper_code(sources)
    defined = { "" => true }
    defined.delete("")
    framework_def_names.each { |n| defined[n] = true }
    # an integration's own helpers (a new_session_path of its own) count only
    # when the app uses that integration: an app of its own keeps them
    gem_files = integrations_used.flat_map { |i| Dir.glob(File.join(i.dir, "*.rb")) }
    (gem_files + sources).each do |f|
      next unless f.end_with?(".rb")
      src_read(f).scan(/\bdef\s+(?:self\.)?(\w+)/).each { |x| defined[x[0].to_s] = true }
    end
    names = [""]
    names.pop
    # (the routes a gem's routing macro names: tmp/rusp/route_macros.rb)
    if File.exist?("#{gen_dir}/route_macros.rb")
      File.read("#{gen_dir}/route_macros.rb").scan(/\bas: "(\w+)"/).each do |x|
        ["_path", "_url"].each { |sfx| names << x[0].to_s + sfx unless defined.key?(x[0].to_s + sfx) || names.include?(x[0].to_s + sfx) }
      end
    end
    sources.each do |f|
      File.read(f).scan(/(?<![\w.@$:])([a-z][a-z0-9_]*_(?:path|url))\b(?![?!]|:[^:])/).each do |x|
        n = x[0].to_s
        names << n unless defined.key?(n) || names.include?(n)
      end
    end
    code = +"class Rusp::Controller\n"
    names.sort.each do |n|
      if n.end_with?("_path")
        code << "  def #{n}(*args)\n    rusp_route_path(#{n.delete_suffix("_path").dump}, args)\n  end\n\n"
      else
        code << "  def #{n}(*args)\n    rusp_route_url(#{n.delete_suffix("_url").dump}, args)\n  end\n\n"
      end
    end
    code << "end\n"
    code
  end

  # app/controllers (and app/channels' ApplicationConnection) -> tmp/rusp/dispatch.rb.
  def self.compile_dispatch
    ctrl = without_admin_files(app_glob("app/controllers/**/*.rb").sort) + app_glob("app/channels/**/*.rb").sort # (gems/rusp_admin/cli.rb)
    # The admin panel's RuspAdminController is itself generated (tmp/rusp/admin.rb,
    # written earlier in `build`); it needs dispatch like any app controller.
    ctrl << "#{gen_dir}/admin_controller.rb" if admin_app_controller? && File.exist?("#{gen_dir}/admin_controller.rb") # (Rusp::Admin::Controller)
    ctrl << "#{gen_dir}/admin.rb" if admin_used? && File.exist?("#{gen_dir}/admin.rb")
    ctrl.concat(offline_dispatch_files) # Rusp::PwaController (cli/offline.rb)
    ctrl << "#{gen_dir}/modules.rb" if File.exist?("#{gen_dir}/modules.rb") # the mounted tools' controllers (cli/modules.rb)
    # (a gem's bare controller, run as a Rack endpoint: Klass.action(:name))
    dispatch_gem_files.each { |f| ctrl << f if File.read(f).match?(/^\s*class\s+[\w:]+\s*<\s*(?:::)?ActionController::Metal\b/) }
    code = +"# Generated by `rusp build` from app/controllers. Do not edit.\n"
    code << dispatch_code(ctrl)
    srcs = (app_glob("app/**/*.rb") + app_glob("app/**/*.erb") + app_glob("app/**/*.jbuilder") + Dir.glob("lib/**/*.rb")).sort
    code << "\n" << route_helper_code(srcs)
    code << view_assigns_code(ctrl)
    File.write("#{gen_dir}/dispatch.rb", code)
  end

  # Instance variables of Rusp's own controller (not the app's assigns).
  CONTROLLER_IVARS = %w[request response params performed action_name controller_path route cookies session flash
                        rendering_view rusp_format rusp_route_params rusp_page_key rusp_page_version]

  # Controller#view_assigns over every instance variable the app's
  # controllers (and their concerns) assign, those set by this request
  # (non-nil) in a Hash by name: only when the app calls view_assigns.
  #: (Array[String]) -> String
  def self.view_assigns_code(ctrl)
    used = app_glob("app/**/*.rb").any? { |f| File.read(f).match?(/\bview_assigns\b/) }
    return "" unless used
    names = gen_strings
    ctrl.each do |f|
      next unless File.file?(f)
      File.read(f).scan(/@([a-z_]\w*)\s*(?:\|\|=|=(?![=~>]))/).each do |x|
        n = x[0].to_s
        names << n unless names.include?(n) || CONTROLLER_IVARS.include?(n) || n.start_with?("rusp_") || n.start_with?("_")
      end
    end
    code = +"\n# Controller#view_assigns: the instance variables the app's controllers assign.\n"
    code << "class Rusp::Controller\n  def view_assigns\n    h = {}\n"
    names.sort.each { |n| code << "    h[#{n.dump}] = @#{n} unless @#{n}.nil?\n" }
    code << "    h\n  end\nend\n"
    code
  end

  # `rusp build app.rb [-o OUT]`: a single-file app (examples/hello,
  # examples/blog). The app is compiled with its generated dispatch, which
  # is loaded right before its `Rusp.run` line.
  def self.build_single(app, out)
    die("no such file: #{app}") unless File.file?(app)
    check_spinel_version
    path = File.expand_path(app)
    dir = File.dirname(path)
    base = File.basename(path, ".rb")
    out = File.join(Dir.pwd, "build", base) if out.empty? # (a single-file app is not an app folder: build/ beside it, as before)
    out = File.expand_path(out)
    out = exe(out) unless out.end_with?(".exe")
    mkdir_p(File.dirname(out))
    gen = out + ".dispatch.rb"
    gem_lines = gems_prepare(dir, "app", false, true) # a Gemfile beside APP.rb (cli/gems.rb), ahead of the dispatch: its concerns' callbacks
    code = +"# Generated by `rusp build` from #{path}. Do not edit.\n"
    code << dispatch_code([path]) << "\n" << route_helper_code([path]) << "\n" << channels_code([path], false)
    File.write(gen, code)
    # Rack middleware its gems register (cli/rack.rb), as a full app's
    rack = rack_stack_code(rack_sources)
    rack_lines = ""
    unless rack.empty?
      File.write(out + ".rack_stack.rb", rack)
      rack_lines = "require_relative #{File.join(RUSP_HOME, "lib/rusp/server/rack").dump}\nrequire_relative #{(out + ".rack_stack").dump}\n"
    end
    main = +"# Generated by `rusp build` from #{path}. Do not edit.\n"
    main << "$rusp_default_env = \"production\"\n" # a release build: RUSP_ENV unset means production
    # the gems right after Rusp itself (their placements reopen its classes)
    main << gem_lines unless File.read(path).match?(/^\s*require_relative\s+["'][^"']*lib\/rusp["']/)
    loaded = false
    gen_render_json(lower_controller_blocks(File.read(path), cb_key(path))).each_line do |line| # blocks as methods (cli/lowering.rb)
      if !loaded && line.match?(/\ARusp\.run\b/)
        main << windows_require
        main << "require_relative #{gen.dump}\n" << rack_lines
        loaded = true
      end
      if (m = line.match(/\A(\s*)require_relative\s+(["'])([^"']+)\2(.*)\z/m))
        target = File.expand_path(m[3].to_s, dir)
        main << m[1].to_s << "require_relative " << target.dump << m[4].to_s
        main << gem_lines if target == File.join(RUSP_HOME, "lib/rusp")
        if target == File.join(RUSP_HOME, "lib/rusp") && File.read(path).match?(/\bRails\.(application|env|root|logger)\b|\bRails::Application\b|\bActiveJob::Base\b|\bActionMailer::Base\b|\bActionCable::/)
          # the alias names (docs/migrating.md)
          main << "require_relative #{File.join(RUSP_HOME, "lib/rusp/support/configuration").dump}\n"
          main << "require_relative #{File.join(RUSP_HOME, "lib/rusp/support/compat").dump}\n"
        end
        if target == File.join(RUSP_HOME, "lib/rusp") && ENV["RUSP_TLS"] == "1" # TLS in the server (lib/rusp/server/tls_server)
          main << "require_relative #{File.join(RUSP_HOME, "lib/rusp/server/tls_server").dump}\n"
        end
        if target == File.join(RUSP_HOME, "lib/rusp") && ENV["RUSP_LOG_FORMAT"] == "json" # (lib/rusp/support/log_json)
          main << "require_relative #{File.join(RUSP_HOME, "lib/rusp/support/log_json").dump}\n"
        end
      else
        main << line.gsub("__dir__", dir.dump)
      end
    end
    main << "\nrequire_relative #{gen.dump}\n" << rack_lines unless loaded
    src = out + ".main.rb"
    File.write(src, gen_class_form_migrations(main))
    status("compile", "#{app} -> #{rel_path(out)}")
    t0 = Time.now
    die("compilation failed") unless spinel_compile(src, out, false)
    status("built", "#{rel_path(out)} (#{human_size(File.size(out))}) in #{elapsed(t0.to_f)}")
    out
  end

  # An app with Ruby files in lib/: `require "name"` resolves there, as
  # the gems' lib/ roots do.
  def self.app_lib_root?
    File.exist?("config/routes.rb") && !Dir.glob("lib/**/*.rb").empty?
  end

  def self.app_name
    File.basename(Dir.pwd).gsub(/[^a-zA-Z0-9_-]/, "_")
  end

  # ---- the app's code folders ------------------------------------------------------

  # app/ and the folders the app adds in the same layout (models/,
  # controllers/, views/, jobs/... under each), in order: those
  # config/application.rb adds (config.paths["app"] << ..., read at build
  # time by rails_path_config, cli/environments.rb), the literal globs of
  # `Rusp.app_folders "components/*/app"` in config/*.rb (a no-op when the
  # app runs), then packs/*/app (the packs layout). Their code is compiled
  # exactly like app/'s.
  $rusp_cli_app_roots = [""].first(0)
  $rusp_cli_app_roots_dir = ""
  $rusp_cli_path_config = [["", ""]].first(0)
  $rusp_cli_path_config_dir = ""

  # rails_path_config of the app here, read once per app.
  #: () -> Array[Array[String]]
  def self.app_path_config
    here = Dir.pwd
    return $rusp_cli_path_config if $rusp_cli_path_config_dir == here
    $rusp_cli_path_config_dir = here
    $rusp_cli_path_config = rails_path_config(".")
    $rusp_cli_path_config
  end

  # The paths of one kind ("app", "code", "migrate", "routes") the app's config adds.
  #: (String) -> Array[String]
  def self.app_paths_of(kind)
    app_path_config.select { |p| p[0] == kind }.map { |p| p[1].to_s }
  end

  #: () -> Array[String]
  def self.app_roots
    here = Dir.pwd
    return $rusp_cli_app_roots + engine_roots if $rusp_cli_app_roots_dir == here
    $rusp_cli_app_roots_dir = here
    roots = ["app"]
    $rusp_cli_app_roots = roots # (integration_app_roots reads the Gemfile, not app/)
    app_paths_of("app").each { |d| roots << d unless roots.include?(d) }
    globs = [""].first(0)
    Dir.glob("config/*.rb").sort.each do |f|
      File.read(f).each_line do |l|
        next if l.lstrip.start_with?("#")
        m = l.match(/\bRusp\.app_folders\b(.*)/)
        next if m.nil?
        m[1].to_s.scan(/["']([^"']+)["']/).each { |x| globs << x[0].to_s.delete_suffix("/") }
      end
    end
    globs << "packs/*/app"
    globs.each do |g|
      Dir.glob(g).sort.each { |d| roots << d if File.directory?(d) && !roots.include?(d) && !d.start_with?("#{gen_dir}/") }
    end
    gems_engine_roots_of_gemfile(".").each { |d| roots << d unless roots.include?(d) } # (a gem engine's: cli/gems.rb)
    # an integration's own app folder (its `app` line: controllers, views,
    # mailers of a provided gem), after the app's
    integration_app_roots.each { |d| roots << d unless roots.include?(d) }
    $rusp_cli_app_roots = roots
    roots + engine_roots
  end

  # The app folders a mounted tool gem's engine put in tmp/rusp/ this build
  # (the last of the app folders: an app file of the same path is used
  # instead; gems/rusp_auth/cli.rb's auth_engine_prepare).
  $rusp_cli_engine_roots = [""].first(0)
  $rusp_cli_engine_first = [""].first(0) # engine controllers loaded right after the app's ApplicationController

  #: () -> Array[String]
  def self.engine_roots
    $rusp_cli_engine_roots.select { |d| File.directory?(d) }
  end

  # Each registered engine ([tool, method] in $rusp_cli_engines, added by a
  # tool gem's build-time half) is prepared when the routes mount its tool
  # (never for the db: tasks), else its build files go.
  #: (bool) -> void
  def self.engines_prepare(db)
    return if db # (the db: tasks read models and migrations only; a running server keeps its engine files)
    $rusp_cli_engine_first = [""].first(0)
    ($rusp_cli_engines || [["", ""]].first(0)).each { |e| send(e[1].to_s, !db && tool_mounted?(e[0].to_s)) }
  end

  # The app's controllers with the engines' base controllers right after
  # ApplicationController (an app controller may subclass one).
  #: (Array[String]) -> Array[String]
  def self.engine_controller_order(files)
    return files if $rusp_cli_engine_first.empty?
    rest = files - $rusp_cli_engine_first
    at = rest.index("app/controllers/application_controller.rb")
    at.nil? ? $rusp_cli_engine_first + rest : rest[0, at + 1] + $rusp_cli_engine_first + rest[(at + 1)..].to_a
  end

  # The namespaces the app's compact definitions assume (`class
  # Api::V1::ChatsController`, `module Admin::PostsHelper`) and no file
  # defines, as modules: the folders imply them. ""
  # when there are none.
  #: () -> String
  def self.implicit_namespaces_code
    files = (app_glob("app/**/*.rb") + Dir.glob("lib/**/*.rb")).sort
    classes = gen_strings # names some file defines as a class: never declared as a module here
    wanted = gen_strings
    files.each do |f|
      lines = File.read(f).lines
      nest = lower_nesting(lines)
      lines.each_with_index do |l, i|
        cm = gen_strip_comment(l.chomp).match(/\A\s*class\s+((?:::)?[A-Z][\w:]*)/)
        next if cm.nil?
        n = cm[1].to_s
        outer = n.start_with?("::") || nest[i].to_s.empty? ? "" : nest[i].to_s + "::"
        classes << outer + n.delete_prefix("::")
      end
      lines.each_with_index do |l, i|
        m = gen_strip_comment(l.chomp).match(/\A\s*(?:class|module)\s+((?:::)?[A-Z]\w*(?:::[A-Z]\w*)+)\b/)
        next if m.nil?
        full = m[1].to_s
        outer = full.start_with?("::") ? "" : nest[i].to_s
        parts = full.delete_prefix("::").split("::")
        (1...parts.size).each do |k|
          n = parts[0, k].join("::")
          n = "#{outer}::#{n}" unless outer.empty?
          wanted << n unless wanted.include?(n)
        end
      end
    end
    fw = %w[Rusp Rails ActiveRecord ActiveModel ActiveSupport ActiveJob ActionController ActionView ActionDispatch ActionMailer ActionCable]
    # (a namespace a file defines as a module is declared too: a compact
    # `module Authentication::SessionLookup` may load before authentication.rb)
    missing = wanted.reject { |n| classes.include?(n) || fw.include?(n.split("::").first.to_s) }.sort_by { |n| n.count(":") }
    return "" if missing.empty?
    out = +"# Generated by `rusp build`: the namespaces the app's files assume. Do not edit.\n"
    missing.each do |n|
      segs = n.split("::")
      out << segs.map { |x| "module #{x}" }.join("; ") << "; " << (["end"] * segs.size).join("; ") << "\n"
    end
    out
  end

  # Files in the order their classes can load: a file whose class's
  # superclass, or a module it includes, another file of the list defines
  # comes after that file (admin/posts_controller.rb after
  # devise_controller.rb); otherwise the order is kept.
  #: (Array[String]) -> Array[String]
  def self.superclass_order(files)
    defs = gen_typed_table # class name (full and last segment) -> files defining it
    sups = gen_typed_table # file -> the superclasses it names
    files.each do |f|
      lines = File.read(f).lines
      lower_constants(lines).each do |c|
        n = c[0].to_s
        (defs[n] ||= gen_strings) << f
        (defs[n.split("::").last.to_s] ||= gen_strings) << f
      end
      in_def = -1 # (the indentation of the def being skipped)
      lines.each do |l|
        m = l.match(/\A\s*class\s+[A-Z][\w:]*\s*<\s*(?:::)?([A-Z][\w:]*)/)
        m = l.match(/\A\s*(?:include|extend|prepend)\s+(?:::)?([A-Z][\w:]*)\s*(?:#.*)?\z/) if m.nil? # (a concern it mixes in)
        (sups[f] ||= gen_strings) << m[1].to_s unless m.nil?
        # constants the class body reads as it loads (GENERATORS = { ruby:
        # RubyGenerator }), not those inside methods: their files first
        code = gen_strip_comment(l.chomp)
        ind = code.length - code.lstrip.length
        if in_def >= 0
          in_def = -1 if ind == in_def && code.strip.match?(/\Aend\b/)
          next
        end
        if code.strip.match?(/\Adef\s/)
          in_def = ind unless code.match?(/\bend\s*\z/) || code.include?(" = ")
          next
        end
        next if code.strip.match?(/\A(class|module)\s/)
        code.gsub(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/, "\"\"").scan(/(?<![\w:])([A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*)/) do |c|
          (sups[f] ||= gen_strings) << c[0].to_s
        end
      end
    end
    placed = gen_strings
    rest = files.dup
    until rest.empty?
      progress = false
      rest.each do |f|
        needs = (sups[f] || gen_strings).map { |x| superclass_defining(defs, x) }.flatten.uniq - [f]
        next unless needs.all? { |x| placed.include?(x) || !files.include?(x) }
        placed << f
        progress = true
      end
      rest -= placed
      next if progress
      placed << rest.shift.to_s # (a cycle: the first of them, then the rest in order again)
    end
    placed
  end

  # The files defining constant X (Tag::NAME_RE: Tag's, when no file
  # defines Tag::NAME_RE itself): X, then its shorter prefixes, each also
  # by its last segment.
  #: (Hash[String, Array[String]], String) -> Array[String]
  def self.superclass_defining(defs, x)
    parts = x.split("::")
    while !parts.empty?
      n = parts.join("::")
      hit = defs[n] || defs[parts.last.to_s]
      return hit if hit
      parts.pop
    end
    gen_strings
  end

  # A file of an app folder as an absolute path (an integration's folder
  # is absolute already).
  #: (String, String) -> String
  def self.app_abs(root, f)
    f.start_with?("/") || f.match?(/\A[A-Za-z]:\//) ? f : File.join(root, f)
  end

  # Dir.glob of a pattern under app/ over every app folder (any other
  # pattern as it is).
  #: (String) -> Array[String]
  def self.app_glob(pattern)
    memo = $rusp_cli_build_memo
    return (memo["glob " + pattern] ||= app_glob_scan(pattern)).dup unless memo.nil? || !pattern.start_with?("app/")
    app_glob_scan(pattern)
  end

  # A build in a fork of `rusp server` (dev_in_fork): the app's files do not
  # change while it runs (it writes tmp/rusp/ only), so what it globs and
  # scans under app/ is looked at once (nil elsewhere: each time).
  $rusp_cli_build_memo = nil

  #: (String) -> Array[String]
  def self.app_glob_scan(pattern)
    return Dir.glob(pattern) unless pattern.start_with?("app/")
    rest = pattern.delete_prefix("app/")
    out = [""].first(0)
    app_roots.each { |r| Dir.glob(File.join(r, rest)).each { |f| out << f } }
    out
  end

  # A file's path inside its app folder: models/note.rb for app/models/note.rb
  # and for components/notes/app/models/note.rb.
  #: (String) -> String
  def self.app_rel(f)
    app_roots.each { |r| return f.delete_prefix(r + "/") if f.start_with?(r + "/") }
    f.sub(/\Aapp\//, "")
  end

  # The routes files of the other app folders (the config/routes.rb beside
  # each) and those config.paths["config/routes.rb"] adds, loaded after
  # config/routes.rb.
  #: () -> Array[String]
  def self.app_routes_files
    out = [""].first(0)
    app_roots.each do |r|
      next if r == "app"
      f = File.join(File.dirname(r), "config/routes.rb")
      out << f if File.file?(f)
    end
    app_paths_of("routes").each { |f| out << f unless out.include?(f) || f == "config/routes.rb" }
    out
  end

  # Folders of an app folder that Rusp compiles by kind; any other folder
  # under app/ (services/, presenters/...) holds plain code.
  APP_KINDS = %w[admin assets avo channels components controllers helpers jobs listeners live mailboxes mailers middleware
                 models notifications policies resources validators views javascript frontend]

  # The Ruby files of plain code: the other folders of every app folder
  # (app/services/...) and the folders config.autoload_paths /
  # eager_load_paths / config.paths.add name, loaded after the models.
  #: () -> Array[String]
  def self.app_code_files
    out = [""].first(0)
    app_roots.each do |r|
      Dir.children(r).sort.each do |c|
        d = File.join(r, c)
        next unless File.directory?(d) && !APP_KINDS.include?(c)
        Dir.glob(File.join(d, "**/*.rb")).sort.each { |f| out << f }
      end
    end
    app_paths_of("code").each { |d| Dir.glob(File.join(d, "**/*.rb")).sort.each { |f| out << f unless out.include?(f) } }
    # config.autoload_lib(ignore: %w[assets tasks]): lib/'s files but those
    # folders', all loaded up front in production
    app_paths_of("lib").each do |ign|
      skip = ign.split.map { |x| x.delete_suffix("/") }
      Dir.glob("lib/**/*.rb").sort.each do |f|
        rel = f.delete_prefix("lib/")
        next if skip.any? { |x| rel == x || rel == x + ".rb" || rel.start_with?(x + "/") }
        out << f unless out.include?(f)
      end
    end
    # (a class after the classes it inherits from, mixes in, or reads as it loads)
    superclass_order(out)
  end

  # Every migration of the primary database: db/migrate, the db/migrate
  # beside each other app folder, and the folders
  # config.paths["db/migrate"] adds; in version order.
  #: () -> Array[String]
  def self.migration_files
    dirs = ["db/migrate"]
    app_roots.each do |r|
      next if r == "app"
      d = File.join(File.dirname(r), "db/migrate")
      dirs << d if File.directory?(d) && !dirs.include?(d)
    end
    app_paths_of("migrate").each { |d| dirs << d unless dirs.include?(d) }
    files = [""].first(0)
    dirs.each { |d| Dir.glob(File.join(d, "*.rb")).each { |f| files << f } }
    files.sort_by { |f| File.basename(f) }
  end

  def self.ruby_files(dir, first = nil)
    files = app_glob("#{dir}/**/*.rb").sort
    if first
      f = "#{dir}/#{first}"
      files = [f] + (files - [f]) if files.include?(f)
    end
    files
  end

  # mode: "app" (bin/<app>, development builds incremental when dev is
  # true) or "test" (tmp/rusp/test_main.rb + the app's tests, see build_tests).
  def self.build(mode = "app", dev = false, compile = true)
    need_app!
    # mode "db": the db: tasks' sources (tmp/rusp/db_main.rb): the app's
    # models, migrations, seeds and the framework's tables, without the
    # Gemfile's gems (none are resolved, nothing is said of them) and
    # without the web side (controllers, channels, dispatch, routes).
    db = mode == "db"
    mode = "app" if db
    engines_prepare(db) # mounted tool gems' app files into tmp/rusp/ (engine_roots), before anything reads app/
    require_adapter_gems(app_db_families) unless $rusp_cli_check # (installs nothing: `rusp check --fix` does; `rusp check` reports)
    check_spinel_lock # rusp.lock (cli/spinel_lock.rb)
    t_all = Time.now.to_f
    mkdir_p(gen_dir)
    mkdir_p("bin")
    File.delete(DEV_SOURCES_STAMP) if File.exist?(DEV_SOURCES_STAMP) # (tmp/rusp/ is rewritten: `rusp server` writes its sources again, cli/devloop.rb)
    dashboard = !db && dashboard_compiled?(mode, dev)
    $rusp_cli_dashboard = dashboard
    $rusp_cli_tool_live = !db && tool_live_used?(mode, dev) # the admin, job monitor or mail inbox: Rusp::ToolLive
    $rusp_cli_dev = dev
    $rusp_cli_interpreted = !compile # sources for Fluxpinel (stream_loop)
    $rusp_cli_tool_lib_line = false # (tool_lib_line: once per manifest)
    $rusp_cli_named_dbs = [["", ""]].first(0)
    nviews = compile_views
    nassets = compile_assets(dashboard)
    compile_locales
    root = Dir.pwd
    lib = File.join(RUSP_HOME, "lib")
    models = ruby_files("app/models", "application_record.rb")
    migrations = migration_files
    uses_db = !models.empty? || !migrations.empty?
    # the tools config/routes.rb mounts (cli/modules.rb); none for the db:
    # tasks (the admin's audit table comes with its migration: admin_requires)
    tools = db ? [""].first(0) : tools_compiled(mode, dev, uses_db)
    tools_auth = uses_db && authorization_used?(tools)
    $rusp_cli_rt_sites = [["", "", "", ""]].first(0) # computed names' sites (cli/runtime_names.rb)
    $rusp_cli_rt_used = [false, false, false]
    $rusp_cli_rt_ivars = [""].first(0)
    $rusp_cli_rack = false
    # model code -> plain Ruby (tmp/rusp/models), migrations -> tmp/rusp/migrate
    fns = uses_db ? gen_preprocess_models : [[""]].first(0)
    models = gen_model_load_order(models).map { |f| File.join(gen_dir, app_rel(f)) }
    migrations = gen_rewrite_migrations if uses_db
    m = +"# Generated by `rusp build`. Do not edit.\n"
    # The environment first (RUSP_ENV, else this build's default), then
    # its config/environments/<env>.rb: settings become the environment
    # variables Rusp reads as it loads (cli/environments in compile_environments).
    # (sources for Fluxpinel: an app error that stops a command is reported with the app's file and line, lib/rusp/support/cli_report.rb)
    m << "require_relative #{File.join(lib, "rusp/support/cli_report").dump}\nRusp::CliReport.install(#{root.dump})\n" unless compile
    m << "$rusp_default_env = #{(mode == "test" ? "test" : (dev || mode == "runner" ? "development" : "production")).dump}\n"
    unless compile
      # The interpreter gets no -D switches (spinel_compile): the features
      # this app uses are switched on here instead.
      m << "RUSP_SPA = true\n" if spa_used?("")
      m << "RUSP_ERROR_PAGES = true\n" unless Dir.glob("public/{400,404,422,500}.html").empty?
      # (the lean master is a C constructor, which a program on the
      # interpreter does not have: its ~90 KB are not loaded)
      m << "RUSP_LEAN_MASTER = false\n"
    end
    m << windows_headers
    m << "require_relative #{File.join(lib, "rusp/support/environment").dump}\n"
    has_config = compile_environments
    # the settings object only for apps with config files (or the alias names, which reopen it)
    custom = custom_settings_code # config.x: the app's own settings (cli/environments.rb)
    $rusp_cli_custom_settings = !custom.empty?
    m << "require_relative #{File.join(lib, "rusp/support/configuration").dump}\n" if has_config || !custom.empty? || compat_names_used?(".")
    m << "require_relative #{File.join(lib, "rusp/support/tool_settings").dump}\n" if has_config && tool_settings_used? # config.admin... (cli/modules.rb)
    unless custom.empty?
      File.write("#{gen_dir}/custom_settings.rb", custom)
      m << "require_relative #{File.join(lib, "rusp/support/custom_settings").dump}\n"
      m << "require_relative #{File.join(root, "#{gen_dir}/custom_settings").dump}\n"
    end
    m << "require_relative #{File.join(root, "#{gen_dir}/environments").dump}\n" if has_config
    m << "require_relative #{File.join(lib, "rusp").dump}\n"
    m << "$LOAD_PATH.unshift(#{stdlib_root.dump})\n" unless compile # (spinel_compile: -I)
    # (before anything draws routes: config/routes.rb has no /up line, cli/modules.rb)
    m << "Rusp.health_check(false)\n" if health_check_off?
    # development builds: their detailed error pages answer only this machine (lib/rusp/server/peer.rb)
    m << "require_relative #{File.join(lib, "rusp/server/peer").dump}\n" if dev && !db
    # `rusp server`'s sources: the error page, the live-reload client, /rusp/dev/live and
    # the views and stylesheets reloaded in place (cli/devloop.rb); not compiled builds
    m << "require_relative #{File.join(lib, "rusp/server/dev_loop").dump}\n" if dev && !compile && !db
    m << "require_relative #{File.join(lib, "rusp/server/dev_reload").dump}\n" if dev && !compile && !db
    m << "require_relative #{File.join(lib, "rusp/support/compat").dump}\n" if compat_names_used?(".") # docs/migrating.md
    m << compat_stdlib_requires(mode == "test") # StringIO, Date, URI... used without a require (cli/compat.rb)
    m << gems_prepare(root, mode, dev, compile) unless db # Gemfile: check, -I roots, requires (cli/gems.rb)
    # (the authentication gem's model macro, once the Gemfile's gems are known: cli/features.rb)
    Dir.glob("#{gen_dir}/models/**/*.rb").each do |f|
      ms = File.read(f)
      File.write(f, expand_auth_macro(ms)) if ms.match?(/^\s*devise[\s(]+:/)
    end
    # (the db tasks resolve no gems, but load the controllers' concerns: an
    # `extend ActiveSupport::Concern` there needs the provided part)
    m << "require_relative #{File.join(lib, "rusp/provided/active_support").dump}\n" << gems_app_options_code(root) if db && gems_app_provided?(root)
    # An app's `require "somegem/..."` (an initializer's) finds the gem Rusp
    # provides on Fluxpinel too (a compiled build gets it from the gems' -I roots)
    integrations.each { |i| m << "$LOAD_PATH.unshift(#{i.dir.dump})\n" if !i.provides.empty? && integration_in_gemfile?(i) } unless compile
    # while_preventing_writes in the app or its gems: the write path's check compiled in
    $rusp_cli_prevent_writes = (Dir.glob("{app,lib,config}/**/*.rb") + dispatch_gem_files).any? { |f| File.read(f).include?("while_preventing_writes") }
    m << "$LOAD_PATH.unshift(#{File.join(root, "lib").dump})\n" if !compile && app_lib_root?
    # The core extensions (blank?/present?/presence/squish, 5.minutes), only
    # when the app uses them (reopening core classes widens every dynamic call).
    # The time conveniences (Time.current, 5.minutes.ago,
    # beginning_of_month), only when the app uses them
    # (Date and Time.parse from Spinel's library, then Rusp's conveniences over them)
    m << "require \"date\"\nrequire \"time\"\nrequire_relative #{File.join(lib, "rusp/support/time_ext").dump}\n" if gen_uses_time_ext?
    # The collection and string conveniences (to_sentence, index_by, humanize), when used
    m << "require_relative #{File.join(lib, "rusp/support/active_support_ext").dump}\n" if gen_uses_as_ext?
    if gen_uses_core_ext?
      m << "require_relative #{File.join(lib, "rusp/support/core_ext").dump}\n"
    end
    # Array/Hash#compact_blank, only for code that calls it
    m << "require_relative #{File.join(lib, "rusp/support/compact_blank").dump}\n" if (Dir.glob("{app,lib,config,db}/**/*.rb") + Dir.glob("app/**/*.erb") + dispatch_gem_files).any? { |f| File.read(f).include?(".compact_blank") }
    m << "require_relative #{File.join(lib, "rusp/record/base").dump}\n" if uses_db
    m << "require_relative #{File.join(lib, "rusp/record/prevent_writes").dump}\n" if uses_db && $rusp_cli_prevent_writes
    # instrument / subscribe for code that names that API (a gem's comes with lib/rusp/provided)
    m << "require_relative #{File.join(lib, "rusp/support/as_notifications").dump}\n" if app_source_match?(/\bActiveSupport::Notifications\b/)
    # average as a BigDecimal: only for code that calls it (Spinel's bigdecimal comes with it, as for
    # an app's own BigDecimal: compat.rb)
    if uses_db && (mode != "app" || app_source_match?(/\.average\b|calculate\(\s*:average\b/))
      m << "require \"bigdecimal\"\n"
      m << "require_relative #{File.join(lib, "rusp/record/average").dump}\n"
    end
    # posts[0], posts.join...: only for code that calls one on a relation (relation_records_used?)
    m << "require_relative #{File.join(lib, "rusp/record/relation_records").dump}\n" if uses_db && (mode != "app" || relation_records_used?)
    # Model.sanitize_sql_* only for code that calls one
    m << "require_relative #{File.join(lib, "rusp/record/sanitize").dump}\n" if uses_db && (app_glob("app/**/*.rb") + Dir.glob("{lib,config}/**/*.rb") + dispatch_gem_files).any? { |f| File.read(f).include?("sanitize_sql") }
    # cli/frontend.rb: the Vite tag helpers
    m << "require_relative #{File.join(lib, "rusp/view/vite").dump}\n" if vite_used?
    if uses_db
      # the PostgreSQL / MySQL clients only when the Gemfile names their gem
      # (rusp_pg, rusp_mysql; config/database.yml must agree: cli/gems.rb)
      db_adapters = compile_database_config
      adapter_requires(m, lib, "postgresql") if gems_adapter_compiled?("postgresql", db_adapters) # gems/rusp_pg
      adapter_requires(m, lib, "mysql2") if gems_adapter_compiled?("mysql2", db_adapters) # gems/rusp_mysql
      gems_adapter_compiled?("sqlite3", gems_adapter_families(root)) # (in the core for now: a note when rusp_sqlite is missing)
      m << "require_relative #{File.join(root, "#{gen_dir}/database").dump}\n"
      m << "require_relative #{File.join(lib, "rusp/record/multi_db").dump}\n" unless $rusp_cli_named_dbs.empty?
    end
    # The job queue and the mailer (with its SMTP and TLS client, ~400 KB
    # of code together) only when the app, a service or the dashboard can
    # reach them (tests and runner scripts always get them).
    full = mode != "app" || dashboard || !services_used.empty?
    m << "require_relative #{File.join(lib, "rusp/jobs/jobs").dump}\n" if uses_db && (full || jobs_used? || tools.include?("jobs"))
    m << "require_relative #{File.join(lib, "rusp/mailer/mailer").dump}\n" if uses_db && (full || mailer_used? || tools.include?("mailbox"))
    model_src = app_glob("app/models/**/*.rb").map { |f| File.read(f) }.join
    m << "require_relative #{File.join(lib, "rusp/controller/tokens").dump}\n" if model_src.include?("HasApiTokens")
    ns = implicit_namespaces_code # module Api; module V1; end; end (as Zeitwerk makes them from folders)
    unless ns.empty?
      File.write("#{gen_dir}/namespaces.rb", ns)
      m << "require_relative #{File.join(root, "#{gen_dir}/namespaces").dump}\n"
    end
    services_requires(m, lib, uses_db)
    tm_cfg = compile_telemetry(dashboard, uses_db)
    telemetry_requires(m, lib, root, uses_db, dashboard, tm_cfg)
    admin_requires(m, lib, db) if uses_db
    offline_requires(m, lib, root, uses_db) # Rusp.offline, app/views/pwa (cli/offline.rb)
    tools_requires(m, lib, tools, tools_auth) # the job monitor, the mail inbox, Rusp::Authorization (cli/modules.rb)
    # lib/rusp/integrations/* and the provided gems the app uses (cli/integrations.rb),
    # after the framework's libraries: a provided gem's current_user wins over their default hooks
    integrations_requires(m, lib, uses_db, mode == "test")
    ruby_files("app/middleware").each { |f| m << "require_relative #{app_abs(root, f).dump}\n" } # Rusp.use (before config/app)
    # config/cable.yml, cache.yml, queue.yml as Rusp calls; config/application.rb
    # (its settings moved to the prelude: compile_environments) or config/app.rb;
    # then config/initializers/*.rb (cli/environments.rb)
    yc = yaml_settings_code
    unless yc.empty?
      File.write("#{gen_dir}/yaml_settings.rb", yc)
      m << "require_relative #{File.join(root, "#{gen_dir}/yaml_settings").dump}\n"
    end
    m << "require_relative #{File.join(root, "#{gen_dir}/application").dump}\n" if File.exist?("config/application.rb")
    m << "require_relative #{File.join(root, deprecated_path("config/app.rb", "config/application.rb").delete_suffix(".rb")).dump}\n" if File.exist?("config/app.rb")
    m << compile_initializers(root)
    m << lower_boot_lines if $rusp_cli_provided_boot # gems on Rusp's provided API (cli/gems.rb, cli/lowering.rb)
    m << lower_current_reset_lines($rusp_cli_app_current) unless $rusp_cli_provided_boot # the app's own Current
    # Rack middleware the app or its gems register (cli/rack.rb): none, no Rack code
    rack = rack_stack_code(rack_sources)
    unless rack.empty?
      File.write("#{gen_dir}/rack_stack.rb", rack)
      m << "require_relative #{File.join(lib, "rusp/server/rack").dump}\n"
      m << "require_relative #{File.join(root, "#{gen_dir}/rack_stack").dump}\n"
    end
    m << "Rusp::Dashboard.mount!\n" if dashboard && !tools.include?("dashboard")
    m << "Rusp::TelemetryReport.mount_prometheus\n" if dashboard || tm_cfg["prometheus"] == "true" || !tm_cfg["console"].empty? || !tm_cfg["otlp"].empty?
    (ruby_files("app/validators") + models + ruby_files("app/resources") + app_code_files + ruby_files("app/jobs", "application_job.rb").reject { |f| base_only_file?(f) && !(uses_db && (full || jobs_used?)) } +
     ruby_files("app/mailers", "application_mailer.rb").reject { |f| base_only_file?(f) && !(uses_db && (full || mailer_used?)) } + ruby_files("app/mailboxes") +
     (db ? [""].first(0) : ruby_files("app/helpers") +
     compat_channel_files + # application_cable/* first (cli/compat.rb)
     engine_controller_order(admin_controller_order(superclass_order(ruby_files("app/controllers", "application_controller.rb").reject { |f| tool_controller_file?(f) }), uses_db)) +
     ruby_files("app/components") + ruby_files("app/live"))).each do |f|
      ctrl = app_rel(f).start_with?("controllers/") # (app/controllers/, or another app folder's)
      if !f.start_with?("#{gen_dir}/") && !ctrl && !File.read(f).match?(/require_relative|__dir__|__FILE__/)
        # run-time names (constantize, a computed send, to_sym) as tables: cli/runtime_names.rb
        # (a controller's below, with its blocks lowered)
        src = File.read(f)
        out = lower_rails_root_path(lower_turbo_tag_builder(lower_try(lower_delegate(lower_define_method_loops(lower_request_headers(rt_rewrite(lower_class_settings(src), f))))))) # request.headers["Accept"], define_method loops, delegate, try, stream actions, Rails.root.join(..).read (cli/lowering.rb)
        if out != src
          dest = File.join(gen_dir, app_rel(f))
          mkdir_p(File.dirname(dest))
          File.write(dest, out)
          f = dest
        end
      end
      if ctrl && !f.start_with?("#{gen_dir}/") && !File.read(f).match?(/require_relative|__dir__|__FILE__/)
        # relation chains on a model class: built once per worker (gen_class_sites);
        # plain `render json: x` calls without render's keyword handling (gen_render_json)
        src = File.read(f)
        low = lower_controller_blocks(lower_class_settings(src), cb_key(f)) # callbacks, handlers, etags given as blocks (cli/lowering.rb)
        out = uses_db ? gen_class_sites(rt_rewrite(low, f), model_src.scan(/^\s*class\s+([A-Z]\w*)\s*</).flatten.map(&:to_s)) : rt_rewrite(low, f)
        out = lower_rails_root_path(lower_try(lower_delegate(lower_define_method_loops(lower_request_headers(gen_render_json(out))))))
        out = include_app_helpers(out) if app_rel(f) == "controllers/application_controller.rb"
        if out != src
          dest = File.join(gen_dir, app_rel(f))
          mkdir_p(File.dirname(dest))
          File.write(dest, out)
          f = dest
        end
      end
      m << "require_relative #{app_abs(root, f).dump}\n"
    end
    services_app(m, root, uses_db)
    # (symbolize_keys, of the collection conveniences, turns keys into the program's Symbols)
    $rusp_cli_rt_used[2] = true if gen_uses_as_ext?
    rt_files = (app_glob("app/**/*.rb") + Dir.glob("lib/**/*.rb")).sort
    rtn = rt_generate(rt_files, mode == "test" ? rt_files + Dir.glob("test/**/*.rb").sort : rt_files)
    unless rtn.empty?
      File.write("#{gen_dir}/runtime_names.rb", rtn)
      m << "require_relative #{File.join(root, "#{gen_dir}/runtime_names").dump}\n"
    end
    if uses_db
      compile_attributes(fns)
      stream_views
      m << "require_relative #{File.join(root, "#{gen_dir}/attributes").dump}\n"
    end
    m << compile_attachments(lib, root) if uses_db
    m << compile_soft_deletes(lib, root) if uses_db
    # (the admin's screens and the tools' mounts are controllers: not for the db: tasks)
    admin_app(m, lib, root) if uses_db && !db
    m << "require_relative #{File.join(root, "#{gen_dir}/modules").dump}\n" if !db && compile_modules(tools, tools_auth, uses_db)
    m << "require_relative #{File.join(lib, "rusp/view/tool_live").dump}\n" if $rusp_cli_tool_live == true
    unless db
      # app/controllers/rusp_<tool>_controller.rb: after the tool's own controller
      ruby_files("app/controllers").select { |f| tool_controller_file?(f) }.each { |f| m << "require_relative #{app_abs(root, f).dump}\n" }
      compile_channels
      m << "require_relative #{File.join(root, "#{gen_dir}/channels").dump}\n"
    end
    m << "require_relative #{File.join(root, "#{gen_dir}/views").dump}\n"
    macros = ""
    unless db
      nviews += compile_live(dashboard)
      m << "require_relative #{File.join(root, "#{gen_dir}/live").dump}\n"
      # a gem's routing macro, named at build time (cli/lowering.rb): before
      # dispatch, whose route helpers include the macro's routes
      macros = route_macros_code($rusp_cli_gem_found, root)
      File.delete("#{gen_dir}/route_macros.rb") if macros.empty? && File.exist?("#{gen_dir}/route_macros.rb")
      File.write("#{gen_dir}/route_macros.rb", macros) unless macros.empty?
      compile_dispatch
      m << "require_relative #{File.join(root, "#{gen_dir}/dispatch").dump}\n"
      m << compile_openapi(root) # Rusp.openapi: tmp/rusp/openapi.rb (cli/features.rb)
    end
    if uses_db
      compile_mailers
      m << "require_relative #{File.join(root, "#{gen_dir}/mailers").dump}\n"
    end
    m << "require_relative #{File.join(root, "#{gen_dir}/locales").dump}\n"
    m << "require_relative #{File.join(root, "#{gen_dir}/assets").dump}\n"
    m << "require_relative #{File.join(root, "#{gen_dir}/importmap").dump}\n" unless db
    m << "require_relative #{File.join(root, "#{gen_dir}/vite").dump}\n" if vite_used? && !db
    migrations.each { |f| m << "require_relative #{File.expand_path(f, root).dump}\n" }
    if uses_db
      $rusp_cli_named_dbs.each do |nd|
        gen_rewrite_named_migrations(nd[0], nd[1]).each { |f| m << "require_relative #{File.join(root, f).dump}\n" }
      end
    end
    m << "require_relative #{File.join(root, "#{gen_dir}/schema").dump}\n" if uses_db && File.exist?("#{gen_dir}/schema.rb")
    unless db
      m << "require_relative #{File.join(root, "#{gen_dir}/route_macros").dump}\n" unless macros.empty?
      m << "require_relative #{compile_routes(root, tools).dump}\n" # config/routes.rb, mount lines compiled (cli/modules.rb)
      app_routes_files.each { |f| m << "require_relative #{File.join(root, f.delete_suffix(".rb")).dump}\n" } # (other app folders' routes after the app's)
      m << welcome_code(lib) if dev && mode == "app" # the welcome page at / (development builds only)
    end
    m << "require_relative #{File.join(root, "#{gen_dir}/credentials").dump}\n" if compile_credentials
    if uses_db
      compile_db_tasks
      m << "require_relative #{File.join(root, "#{gen_dir}/db_tasks").dump}\n"
    end
    return build_tests(m, uses_db) if mode == "test" # (Fluxpinel runs them: dev_program)
    return build_runner(m, uses_db) if mode == "runner"
    m << "Rusp::Feature.dispatch(ARGV)\n" if uses_db && services_used.include?("features")
    m << "Rusp::OpenAPI.dispatch(ARGV)\n" if services_used.include?("openapi")
    m << "Rusp::StaticExport.dispatch(ARGV)\n" if services_used.include?("static_export") # bin/<app> export DIR
    m << "Rusp::DB.dispatch_named_tasks(ARGV)\n" if uses_db && !$rusp_cli_named_dbs.empty?
    m << "Rusp::Admin.dispatch_command(ARGV)\n" if $rusp_cli_admin_create # bin/<app> admin:create EMAIL (cli/modules.rb)
    m << "Rusp::DbTasks.dispatch(ARGV)\n" if uses_db
    m << "Rusp.cache_share\n" if cache_used?
    m << windows_require
    m << "Rusp.run\n"
    File.write(db ? "#{gen_dir}/db_main.rb" : "#{gen_dir}/main.rb", m)
    return db ? "#{gen_dir}/db_main.rb" : "#{gen_dir}/main.rb" unless compile # rusp server: the interpreter runs it
    # Development builds go to tmp/rusp/, so bin/<app> is always a release build.
    out = dev ? exe("#{gen_dir}/#{app_name}-dev") : release_binary_path # bin/<app> (cli/environments.rb)
    # RUSP_TASKS_BINARY=1 (size-critical deployments): a release build of a
    # database app becomes two binaries, bin/<app>-tasks (everything, with
    # the migrations and the db: commands) and bin/<app>, the server without
    # them (~330-410 KB less), which runs pending migrations at boot through
    # the tasks binary and execs it for any db: command. The default is the
    # one binary: deploying is copying one file. An app whose config sets
    # `Rusp::DB.readonly = true` never migrates when it serves, so it is two
    # binaries unless RUSP_TASKS_BINARY=0: the server never needs the other.
    # (The dashboard lists the migrations and their status: an app that
    # mounts it keeps them in the one binary.)
    tb = ENV["RUSP_TASKS_BINARY"].to_s
    # (`rusp check` reads the whole program, as one, and writes no binary)
    split = !$rusp_cli_check && !dev && uses_db && !dashboard && $rusp_cli_named_dbs.empty? &&
            (tb == "1" || (tb.empty? && app_source_match?(READONLY_DB_LINE)))
    tasks = exe("bin/#{app_name}-tasks")
    File.delete(tasks) if !dev && !split && !$rusp_cli_check && File.exist?(tasks)
    if split
      status("compile", "db: commands and migrations -> #{tasks}")
      t1 = Time.now
      # (the tasks binary is run, not served: compiled in parallel parts)
      $rusp_cli_jobs = "0"
      ok = spinel_compile("#{gen_dir}/main.rb", tasks, dev)
      $rusp_cli_jobs = ""
      die("compilation failed") unless ok
      status("built", "#{tasks} (#{human_size(File.size(tasks))}) in #{elapsed(t1.to_f)}")
      File.write("#{gen_dir}/main_server.rb", gen_server_main(m, root, migrations))
    end
    nmodels = models.count { |f| !f.end_with?("/application_record.rb") }
    status("prepare", "#{count_noun(nviews, "template")}, #{count_noun(nassets, "asset")}, #{count_noun(nmodels, "model")}, " \
                      "#{count_noun(migrations.size, "migration")} #{dim("(#{elapsed(t_all)})")}")
    status("compile", "#{out} #{dim(dev ? "(development, incremental)" : "(release, whole program)")}")
    t0 = Time.now
    $rusp_cli_defines = split ? ["RUSP_DB_TASKS=false"] : [""].first(0)
    ok = spinel_compile(split ? "#{gen_dir}/main_server.rb" : "#{gen_dir}/main.rb", out, dev)
    $rusp_cli_defines = [""].first(0)
    if $rusp_cli_check
      say "rusp check: front end ok" if ok
      exit(ok ? 0 : 1)
    end
    die("compilation failed") unless ok
    status("built", "#{out} (#{human_size(File.size(out))}) in #{elapsed(t0.to_f)}")
    build_summary(out, t_all) unless dev # cli/ui.rb
    out
  end

  # The welcome page (lib/rusp/support/welcome.rb), loaded after the app's
  # routes: a development build routes GET / to it while config/routes.rb
  # has no root route. With it, development's error pages for a browser
  # (lib/rusp/support/dev_errors.rb). Release builds load neither.
  #: (String) -> String
  def self.welcome_code(lib)
    spinel = lock_spinel(Dir.pwd)
    spinel = pinned_spinel if spinel.empty?
    "require_relative #{File.join(lib, "rusp/support/dev_errors").dump}\n" \
      "require_relative #{File.join(lib, "rusp/support/welcome").dump}\n" \
      "Rusp::Welcome.mount!(#{camelize(app_name).dump}, #{spinel.dump}, #{welcome_database.dump})\n"
  end

  # The database the welcome page names: config/database.yml's development
  # adapter, else the adapter gem the Gemfile names; "" without either.
  #: () -> String
  def self.welcome_database
    fam = ""
    if File.exist?("config/database.yml")
      data = yml_read("config/database.yml")
      cfg = data.is_a?(Hash) ? data["development"] : nil
      fam = db_adapter_family(cfg["adapter"].to_s) if cfg.is_a?(Hash) && !cfg["adapter"].to_s.empty?
      fam = gems_adapter_families(Dir.pwd).first.to_s if fam.empty?
    end
    if fam.empty?
      names = gems_gemfile_names(Dir.pwd)
      ADAPTER_GEMS.each { |a| fam = a[0].to_s if fam.empty? && names.include?(a[1].to_s) }
    end
    fam = gems_adapter_families(Dir.pwd).first.to_s if fam.empty?
    case fam
    when "postgresql" then "PostgreSQL"
    when "mysql2" then "MySQL"
    when "sqlite3" then "SQLite"
    else ""
    end
  end

  # ---- generators ----------------------------------------------------------------

  # name:type[:index|:uniq] -> [name, type, modifiers] (cli/commands.rb)
  def self.parse_fields(args)
    parse_field_args(args)
  end

  # A timestamp, but always above every existing version, so two
  # generators in the same second never collide.
  def self.migration_version
    v = Time.now.utc.strftime("%Y%m%d%H%M%S").to_i
    migration_files.each do |f|
      n = File.basename(f).split("_").first.to_i
      v = n + 1 if n >= v
    end
    v.to_s
  end

  def self.gen_model(name, fields)
    cls = camelize(name)
    file = underscore(name)
    table = pluralize(file)
    migration_check!("create_#{table}") # (before anything is written)
    # belongs_to, has_secure_password, has_one_attached... (cli/commands.rb)
    belongs = fields.map { |f| field_model_line(f) }.join
    validates = fields.reject { |f| field_reference?(f) || f[1] == "boolean" || field_virtual?(f) }.first
    vline = validates ? "  validates :#{validates[0]}, presence: true\n" : ""
    write_missing("app/models/application_record.rb", "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
    write("app/models/#{file}.rb", "class #{cls} < #{gen_parent}\n#{belongs}#{vline}end\n")
    cols = fields.map { |f| field_column_line(f) }.join
    idx = fields.map { |f| field_index_line(f) }.join
    version = migration_version
    write_migration(version, "create_#{table}", "  create_table :#{table} do |t|\n#{cols}    t.timestamps\n#{idx}  end\n")
    gen_model_test(cls, file, table, $rusp_gen_parent.empty? ? fields.reject { |f| field_virtual?(f) } : fields.first(0))
  end

  # A sample value per field type, for generated fixtures and tests.
  def self.sample_value(f, i)
    case f[1]
    when "integer" then (i + 1).to_s
    when "float" then "#{i + 1}.5"
    when "boolean" then i.even? ? "true" : "false"
    when "datetime" then "2026-01-0#{i + 1} 12:00:00"
    else "#{humanize(f[0])} #{i + 1}"
    end
  end

  def self.gen_model_test(cls, file, table, fields)
    plain = fields.reject { |f| f[1] == "references" || f[1] == "belongs_to" }
    unless plain.empty?
      rows = [0, 1].map { |i| "#{["one", "two"][i]}:\n" + plain.map { |f| "  #{f[0]}: #{sample_value(f, i)}\n" }.join }.join("\n")
      write("test/fixtures/#{table}.yml", rows) if fields.none? { |f| f[1] == "references" || f[1] == "belongs_to" }
    end
    v = fields.reject { |f| f[1] == "references" || f[1] == "boolean" }.first
    body = +"class #{cls}Test < Rusp::TestCase\n"
    if v && fields.none? { |f| f[1] == "references" || f[1] == "belongs_to" }
      body << "  def test_fixtures\n    assert_equal 2, #{cls}.count\n    assert_equal #{sample_value(v, 0).dump}, #{table}(:one).#{v[0]}.to_s\n  end\n\n"
      body << "  def test_#{v[0]}_is_required\n    record = #{cls}.new\n    refute record.valid?\n    assert_includes record.errors.full_messages, \"#{humanize(v[0])} can't be blank\"\n  end\n"
    else
      body << "  def test_truth\n    assert true\n  end\n"
    end
    body << "end\n"
    write("test/models/#{file}_test.rb", body)
  end

  def self.add_route(line)
    return if $rusp_gen_skip_routes # rusp generate --skip-routes, scaffold_controller
    src = File.read("config/routes.rb")
    return if src.include?(line.strip)
    idx = src.rindex("end")
    File.write("config/routes.rb", src[0, idx].to_s + line + src[idx..].to_s)
    status("route", "#{line.strip}") unless $rusp_route_quiet
  end

  # True while `rusp new` adds its tools' routes: they are not listed
  # (`rusp routes` shows them).
  $rusp_route_quiet = false

  def self.gen_controller(name, actions)
    plural = underscore(name)
    cls = camelize(plural) + "Controller"
    write("app/controllers/#{plural}_controller.rb", RuspStubs.controller(cls, actions))
    actions.each do |a|
      write("app/views/#{plural}/#{a}.html.erb", RuspStubs.view("app/views/#{plural}/#{a}.html.erb"))
      add_route(RuspStubs.route(plural, a))
    end
    tests = actions.map { |a| "  def test_#{a}\n    get \"/#{plural}/#{a}\"\n    assert_response :success\n  end\n" }.join("\n")
    write("test/controllers/#{plural}_controller_test.rb", "class #{cls}Test < Rusp::IntegrationTest\n#{tests}end\n")
  end

  def self.gen_scaffold(name, fields)
    gen_model(name, fields) unless $rusp_gen_no_model # scaffold_controller: the model exists
    fields = fields.reject { |f| field_virtual?(f) } # password:digest, token, attachments: no form field
    sing = underscore(name)
    plural = pluralize(sing)
    cls = camelize(sing)
    attrs = fields.map { |f| f[1] == "references" ? f[0] + "_id" : f[0] }
    permit = attrs.map { |a| ":#{a}" }.join(", ")
    write("app/controllers/#{plural}_controller.rb", <<~RUBY)
      class #{camelize(plural)}Controller < ApplicationController
        before_action :set_#{sing}, only: [:show, :edit, :update, :destroy]

        def index
          @#{plural} = #{cls}.order(created_at: :desc).to_a
        end

        def show
        end

        def new
          @#{sing} = #{cls}.new
        end

        def edit
        end

        def create
          @#{sing} = #{cls}.new(#{sing}_params)
          if @#{sing}.save
            redirect_to @#{sing}, notice: "#{cls} was successfully created."
          else
            render :new, status: :unprocessable_entity
          end
        end

        def update
          if @#{sing}.update(#{sing}_params)
            redirect_to @#{sing}, notice: "#{cls} was successfully updated.", status: :see_other
          else
            render :edit, status: :unprocessable_entity
          end
        end

        def destroy
          @#{sing}.destroy
          redirect_to #{plural}_path, notice: "#{cls} was successfully destroyed.", status: :see_other
        end

        private

        def set_#{sing}
          @#{sing} = #{cls}.find(params[:id])
        end

        def #{sing}_params
          params.require(:#{sing}).permit(#{permit})
        end
      end
    RUBY
    fields_html = fields.map do |f|
      a = f[1] == "references" ? f[0] + "_id" : f[0]
      input = case f[1]
              when "text" then "f.text_area :#{a}"
              when "boolean" then "f.check_box :#{a}"
              when "integer", "float", "references" then "f.number_field :#{a}"
              else "f.text_field :#{a}"
              end
      "  <div class=\"field\">\n    <%= f.label :#{a} %>\n    <%= #{input} %>\n  </div>\n"
    end.join
    write("app/views/#{plural}/_form.html.erb",
          "<%= form_with model: form do |f| %>\n  <%= f.errors %>\n#{fields_html}  <div class=\"actions\"><%= f.submit %></div>\n<% end %>\n")
    title = humanize(sing).downcase
    list = humanize(plural).downcase
    cells = attrs.map { |a| "            <td><%= #{sing}.#{a} %></td>\n" }.join
    heads = attrs.map { |a| "          <th scope=\"col\">#{humanize(a)}</th>\n" }.join
    write("app/views/#{plural}/index.html.erb", <<~ERB)
      <div class="header">
        <h1>#{humanize(plural)}</h1>
        <%= link_to "New #{title}", new_#{sing}_path, class: "button" %>
      </div>

      <% if @#{plural}.empty? %>
        <p class="empty">No #{list} yet.</p>
      <% else %>
        <div class="table">
          <table>
            <thead>
              <tr>
      #{heads}          <th scope="col"></th>
              </tr>
            </thead>
            <tbody>
              <% @#{plural}.each do |#{sing}| %>
                <tr>
      #{cells}            <td class="row-actions"><%= link_to "Show", #{sing} %> <%= link_to "Edit", edit_#{sing}_path(#{sing}) %></td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>
    ERB
    details = attrs.map { |a| "  <div>\n    <dt>#{humanize(a)}</dt>\n    <dd><%= @#{sing}.#{a} %></dd>\n  </div>\n" }.join
    write("app/views/#{plural}/show.html.erb", <<~ERB)
      <h1>#{humanize(sing)}</h1>

      <dl class="record">
      #{details}</dl>

      <div class="actions">
        <%= link_to "Edit this #{title}", edit_#{sing}_path(@#{sing}), class: "button" %>
        <%= button_to "Destroy this #{title}", @#{sing}, method: :delete, confirm: "Are you sure?" %>
        <%= link_to "Back to #{list}", #{plural}_path %>
      </div>
    ERB
    write("app/views/#{plural}/new.html.erb",
          "<h1>New #{title}</h1>\n\n<%= render \"#{plural}/form\", form: @#{sing} %>\n\n<p><%= link_to \"Back to #{list}\", #{plural}_path %></p>\n")
    write("app/views/#{plural}/edit.html.erb",
          "<h1>Editing #{title}</h1>\n\n<%= render \"#{plural}/form\", form: @#{sing} %>\n\n" \
          "<div class=\"actions\">\n  <%= link_to \"Show this #{title}\", @#{sing} %>\n  <%= link_to \"Back to #{list}\", #{plural}_path %>\n</div>\n")
    add_route("  resources :#{plural}\n")
    gen_scaffold_test(cls, sing, plural, fields)
  end

  def self.gen_scaffold_test(cls, sing, plural, fields)
    refs = fields.any? { |f| f[1] == "references" || f[1] == "belongs_to" }
    v = fields.reject { |f| f[1] == "references" || f[1] == "boolean" }.first
    form = fields.reject { |f| f[1] == "references" }.map { |f| "#{f[0]}: #{(f[1] == "boolean" ? "1" : sample_value(f, 2)).dump}" }.join(", ")
    t = +"class #{camelize(plural)}ControllerTest < Rusp::IntegrationTest\n"
    t << "  def test_index\n    get \"/#{plural}\"\n    assert_response :success\n    assert_select_text \"#{camelize(plural)}\"\n  end\n\n"
    t << "  def test_new\n    get \"/#{plural}/new\"\n    assert_response :success\n  end\n"
    unless refs || v.nil?
      t << "\n  def test_create\n    assert_difference(-> { #{cls}.count }) do\n"
      t << "      post \"/#{plural}\", params: { #{sing}: { #{form} } }\n    end\n"
      t << "    assert_redirected_to \"/#{plural}/\#{#{cls}.last.id}\"\n    follow_redirect!\n"
      t << "    assert_select_text \"#{cls} was successfully created.\"\n  end\n\n"
      t << "  def test_invalid_create_rerenders_the_form\n    post \"/#{plural}\", params: { #{sing}: { #{v[0]}: \"\" } }\n"
      t << "    assert_response :unprocessable_entity\n  end\n\n"
      t << "  def test_update_and_destroy\n    record = #{plural}(:one)\n"
      t << "    patch \"/#{plural}/\#{record.id}\", params: { #{sing}: { #{form} } }\n    assert_response :see_other\n"
      t << "    assert_difference(-> { #{cls}.count }, -1) { delete \"/#{plural}/\#{record.id}\" }\n"
      t << "    assert_redirected_to \"/#{plural}\"\n  end\n"
    end
    t << "end\n"
    write("test/controllers/#{plural}_controller_test.rb", t)
    write("test/system/#{plural}_test.rb", <<~RUBY)
      class #{camelize(plural)}Test < Rusp::SystemTest
        def test_visiting_the_index
          visit "/#{plural}"
          assert_selector "h1", text: "#{camelize(plural)}"
        end
      end
    RUBY
  end

  def self.gen_channel(name, actions)
    base = underscore(name).delete_suffix("_channel")
    cls = camelize(base) + "Channel"
    acts = actions.map { |a| "\n  def #{a}(data)\n    Rusp.broadcast(stream_name, data)\n  end\n" }.join
    write_missing("app/channels/application_cable/connection.rb", <<~RUBY)
      module ApplicationCable
        class Connection < ActionCable::Connection::Base
          # identified_by :current_user
          #
          # def connect
          #   self.current_user = User.find_by(id: cookies.signed[:user_id]) || reject_unauthorized_connection
          # end
        end
      end
    RUBY
    write_missing("app/channels/application_cable/channel.rb", <<~RUBY)
      module ApplicationCable
        class Channel < ActionCable::Channel::Base
        end
      end
    RUBY
    write("app/channels/#{base}_channel.rb", <<~RUBY)
      class #{cls} < ApplicationCable::Channel
        def subscribed
          stream_from stream_name
        end
      #{acts}
        private

        def stream_name
          "#{base}:\#{params[:id]}"
        end
      end
    RUBY
    add_route("  cable \"/cable\"\n")
    write("test/channels/#{base}_channel_test.rb", <<~RUBY)
      class #{cls}Test < Rusp::TestCase
        def test_is_a_channel
          assert #{cls}.new.is_a?(ApplicationCable::Channel)
        end
      end
    RUBY
  end

  # Writes a file the generators share (application_job.rb, ...) once.
  def self.write_missing(path, content)
    write(path, content) unless File.exist?(path)
  end

  # JSON API resource: model + migration + Api:: controller + routes.
  def self.gen_api(name, fields)
    gen_model(name, fields)
    sing = underscore(name)
    plural = pluralize(sing)
    cls = camelize(sing)
    attrs = fields.map { |f| f[1] == "references" ? f[0] + "_id" : f[0] }
    permit = attrs.map { |a| ":#{a}" }.join(", ")
    write("app/controllers/api/#{plural}_controller.rb", <<~RUBY)
      module Api
      end

      class Api::#{camelize(plural)}Controller < ApplicationController
        before_action :set_#{sing}, only: [:show, :update, :destroy]

        def index
          render json: #{cls}.order(created_at: :desc).limit((params[:limit] || 100).to_i).as_json
        end

        def show
          render json: @#{sing}.as_json
        end

        def create
          #{sing} = #{cls}.new(#{sing}_params)
          if #{sing}.save
            render json: #{sing}.as_json, status: :created
          else
            render json: { errors: #{sing}.errors.to_h }, status: :unprocessable_entity
          end
        end

        def update
          if @#{sing}.update(#{sing}_params)
            render json: @#{sing}.as_json
          else
            render json: { errors: @#{sing}.errors.to_h }, status: :unprocessable_entity
          end
        end

        def destroy
          @#{sing}.destroy
          head :no_content
        end

        private

        def set_#{sing}
          @#{sing} = #{cls}.find(params[:id])
        end

        def #{sing}_params
          params.require(:#{sing}).permit(#{permit})
        end
      end
    RUBY
    src = File.read("config/routes.rb")
    if src.include?("namespace :api do\n")
      File.write("config/routes.rb", src.sub("namespace :api do\n", "namespace :api do\n    resources :#{plural}\n"))
      status("route", "api/#{plural}")
    else
      add_route("  namespace :api do\n    resources :#{plural}\n  end\n")
    end
  end

  # ---- application services: scheduler, events, notifications, policies, presence, cache ----

  # The service libraries (lib/rusp/<name>.rb) an app uses, from its sources.
  # Where each optional service lives under lib/rusp.
  #: (String) -> String
  def self.service_path(s)
    case s
    when "scheduler" then "jobs/scheduler"
    when "policy" then "controller/policy"
    when "presence" then "cable/presence"
    when "qr_code" then "view/qr_code"
    when "health", "health_db", "features" then "support/" + s
    when "openapi" then "support/openapi"
    when "webhooks" then "support/webhooks"
    when "batch" then "jobs/batch"
    when "chain" then "jobs/chain"
    when "resource" then "controller/resource"
    when "streaming" then "controller/streaming"
    when "mailbox" then "mailer/mailbox"
    when "cable_db" then "cable/database_adapter"
    when "cable_adapters" then "cable/adapters"
    when "storage_mirror" then "storage/mirror"
    when "http_client" then "net/http_client"
    when "tls_server" then "server/tls_server"
    when "markdown" then "view/markdown"
    when "highlight" then "view/highlight"
    when "web_push" then "net/web_push"
    else "support/" + s # events, notifications, cache_store
    end
  end

  def self.services_used
    memo = $rusp_cli_build_memo
    return (memo["services"] ||= services_used_scan).dup unless memo.nil?
    services_used_scan
  end

  #: () -> Array[String]
  def self.services_used_scan
    files = (app_glob("app/**/*.rb") + Dir.glob("config/**/*.rb")).sort
    # (comment lines left out: a commented-out example loads nothing)
    src = files.map { |f| src_read(f).lines.reject { |l| l.lstrip.start_with?("#") }.join }.join("\n")
    src += "\n" + config_detection_text # config/*.yml (cli/environments.rb)
    used = []
    used << "scheduler" if File.exist?("config/schedule.rb") || src.include?("Rusp.schedule")
    used << "events" if !app_glob("app/listeners/**/*.rb").empty? ||
                        src.match?(/Rusp\.(events|instrument|subscribe)\b|Rusp::(Listener|LogSubscriber)\b/)
    used << "notifications" if !app_glob("app/notifications/**/*.rb").empty? || src.match?(/Rusp::(Notification|Notifiable)\b/)
    used << "policy" if !app_glob("app/policies/**/*.rb").empty? || src.match?(/Rusp\.gate\b|Rusp::Policy\b/)
    used << "presence" if src.include?("Presence") || src.include?("track_presence")
    used << "cache_store" if src.include?("cache_store")
    views = app_glob("app/**/*.erb").sort.map { |f| src_read(f) }.join("\n")
    used << "totp" if src.include?("Rusp::TOTP")
    used << "qr_code" if src.include?("QRCode") || src.include?("qr_code_svg") || views.include?("qr_code_svg")
    if src.include?("health_probe") || src.match?(/health_check[^\n]*database:\s*true/)
      used << "health"
      used << "health_db"
    end
    if src.include?("Rusp::OAuth") || views.include?("Rusp::OAuth") || src.include?("oauth_profile")
      used << "http_client"
      used << "oauth"
    end
    used << "openapi" if src.include?("Rusp.openapi")
    # (Rusp::Webhook.verify_stripe / verify_github / verify_hmac alone: the webhooks integration)
    if src.gsub(/Rusp::Webhook\.verify_(stripe|github|hmac)\b/, "").match?(/\bto_webhook\b|\bto_slack\b|Rusp::Webhook\b/)
      used << "http_client"
      used << "webhooks"
    end
    if src.include?("Rusp::WebPush")
      used << "http_client"
      used << "web_push"
    end
    # Rusp.cable_adapter: the adapter registry; :database is the core one
    used << "cable_adapters" if src.match?(/Rusp\.cable_adapter\b/)
    used << "cable_db" if src.match?(/Rusp\.cable_adapter[\s(]+:(database|solid_cable)\b/)
    # (a `mount Rusp::Mailbox` line is the development inbox, cli/modules.rb, not inbound mail)
    used << "mailbox" if src.gsub(/^[ \t]*mount[ \t]+Rusp::Mailbox\b[^\n]*/, "").match?(/Rusp\.(mailbox_routing|mailbox_ingress)\b|Rusp::Mailbox\b/)
    used << "storage_mirror" if src.match?(/Rusp\.storage_service\b[^\n]*:mirror\b/) # (loads storage first)
    used << "streaming" if src.match?(/\bRusp::Streaming\b|\bActionController::Live\b|\bRusp::SSE\b|\bsend_stream\b/)
    used << "batch" if src.include?("Rusp::Batch") || src.include?("Rusp::Chain")
    used << "chain" if src.include?("Rusp::Chain")
    used << "resource" if src.include?("Rusp::Resource") || !app_glob("app/resources/**/*.rb").empty?
    used << "features" if src.match?(/Rusp\.feature\b|Rusp::Feature\b|feature_active/) || views.include?("feature_active")
    used << "embedded" if src.include?("Rusp.embed_files")
    used << "static_export" if src.include?("Rusp.export_paths") || $rusp_cli_export == true # (rusp export)
    used << "highlight" if src.include?("Rusp::Highlight") || views.include?("Rusp::Highlight") || views.match?(/\bhighlight\([^)\n]*,\s*:\w/) || src.match?(/\bhighlight\([^)\n]*,\s*:\w/)
    used << "markdown" if src.include?("Rusp::Markdown") || views.include?("Rusp::Markdown") || views.match?(/\bmarkdown[\s(]/)
    # TLS in the server: asked for at build time (RUSP_TLS=1) or by a config file
    used << "tls_server" if ENV["RUSP_TLS"] == "1" || src.match?(/\btls_certificate\b/)
    # JSON request logs formatted in C: asked for at build time or by a config file
    used << "log_json" if ENV["RUSP_LOG_FORMAT"] == "json" || src.match?(/\blog_format\s*=\s*:?["']?json\b/)
    used
  end

  # Services that work without a database (loaded by any app that uses them).
  NO_DB_SERVICES = %w[totp qr_code health http_client web_push oauth openapi streaming cable_adapters markdown highlight embedded static_export tls_server log_json]

  # Build hook, before config/app.rb and the models: the service libraries
  # and app/controllers/concerns (modules ApplicationController includes).
  def self.services_requires(m, lib, uses_db)
    used = services_used
    # A compiled app with a database is a service that may well run with JSON
    # logs (RUSP_LOG_FORMAT=json at run time): their lines are formatted in
    # C whether or not the build was told (the Ruby lines, a Hash and
    # JSON.generate per request, cost ~100k instructions more per request).
    used << "log_json" if uses_db && !$rusp_cli_interpreted && !used.include?("log_json")
    used.each do |s|
      next unless uses_db || NO_DB_SERVICES.include?(s)
      # (two-factor sign-in and OAuth are gem rusp_auth's)
      f = %w[totp oauth].include?(s) ? auth_gem_file(s, s == "totp" ? "Rusp::TOTP" : "Rusp::OAuth") : File.join(lib, "rusp/" + service_path(s))
      m << "require_relative #{f.dump}\n"
    end
    return unless uses_db
    superclass_order(ruby_files("app/controllers/concerns")).each { |f| m << "require_relative #{app_abs(Dir.pwd, f).dump}\n" }
  end

  # Build hook, after the controllers: listeners, notifications, policies,
  # the generated dispatch tables (tmp/rusp/services.rb), config/schedule.rb.
  def self.services_app(m, root, uses_db)
    return unless uses_db
    (ruby_files("app/listeners") + ruby_files("app/notifications") + ruby_files("app/policies", "application_policy.rb")).each do |f|
      m << "require_relative #{app_abs(root, f).dump}\n"
    end
    compile_policies(m)
    m << "require_relative #{File.join(root, "#{gen_dir}/services").dump}\n"
    m << "require_relative #{File.join(root, "config/schedule").dump}\n" if File.exist?("config/schedule.rb")
  end

  # Every `class A < B` of the given files: [name, superclass, file].
  # Classes in lib/rusp are inside `module Rusp`.
  # (services) class -> superclass pairs from source files, for lineages.
  def self.scan_class_lineage(files, prefix)
    out = []
    files.each do |f|
      src_read(f).each_line do |line|
        mm = line.match(/^\s*class\s+([A-Z][\w:]*)\s*<\s*([A-Z][\w:]*)/)
        next unless mm
        sup = compat_canonical(mm[2].to_s) # ActiveJob::Base -> Rusp::Job, ... (cli/compat.rb)
        sup = prefix + sup if !prefix.empty? && !sup.include?("::")
        out << [prefix + mm[1].to_s, sup, f]
      end
    end
    out
  end

  def self.class_depth(supers, name)
    d = 0
    c = name
    while supers.key?(c) && d < 64
      c = supers[c].to_s
      d += 1
    end
    d
  end

  def self.descends_from?(supers, name, base)
    c = name
    n = 0
    while n < 64
      return true if c == base || (base == "Rusp::Record" && c == "ActiveRecord::Base")
      s = supers[c]
      return false if s.nil?
      c = s
      n += 1
    end
    false
  end

  # Writes tmp/rusp/services.rb: plain Ruby, no reflection at run time.
  #  * Rusp.rusp_job_for(name): job class name -> new instance (the runner)
  #  * each job's rusp_callback: its `before_perform :sym` methods
  #  * Rusp.rusp_listener_handle(name, event): listener dispatch
  #  * each policy's rusp_query and policy_actions (its public `...?`
  #    methods), and Rusp.rusp_policy_for (model class -> policy)
  def self.compile_policies(manifest)
    used = services_used
    app_files = app_glob("app/**/*.rb").sort
    lib_files = manifest.scan(/^require_relative "([^"]*)"/).map { |a| a[0].to_s }
                        .select { |p| p.start_with?(File.join(RUSP_HOME, "lib")) }.map { |p| p + ".rb" }
                        .select { |p| File.exist?(p) }
    classes = scan_class_lineage(lib_files, "Rusp::") + scan_class_lineage(app_files, "")
    supers = {}
    classes.each { |c| supers[c[0]] = c[1] }
    code = +"# Generated by `rusp build` from app/. Do not edit.\n"
    jobs = classes.select { |c| c[0] != "Rusp::Job" && descends_from?(supers, c[0], "Rusp::Job") }.map { |c| c[0] }.uniq
    code << "module Rusp\n  def self.rusp_job_for(name)\n    case name\n"
    jobs.each { |j| code << "    when #{j.dump} then #{j}.new\n" }
    code << "    when \"\" then nil\n" if jobs.empty? # (no job class: the queue is not compiled in, or holds none)
    code << "    end\n  end\nend\n\n"
    if used.include?("mailbox") # Rusp.mailbox_routing: mailbox class name -> new instance
      boxes = classes.select { |c| c[0] != "Rusp::Mailbox" && descends_from?(supers, c[0], "Rusp::Mailbox") }.map { |c| c[0] }.uniq
      code << "module Rusp\n  def self.rusp_mailbox_for(name)\n    case name\n"
      boxes.each { |b| code << "    when #{b.dump} then #{b}.new\n" }
      code << "    else nil\n    end\n  end\nend\n\n"
    end
    # Each job and notification class's lineage (itself, then its
    # ancestors), so inherited settings (queue_as, retry_on, queued, ...)
    # are looked up without walking classes at run time.
    lineage_bases = ["Rusp::Job"]
    lineage_bases << "Rusp::Notification" if used.include?("notifications")
    classes.map { |c| c[0] }.uniq.each do |cls|
      base = lineage_bases.find { |b| cls != b && descends_from?(supers, cls, b) }
      next if base.nil?
      chain = [cls]
      c = cls
      while c != base && chain.size < 64
        c = supers[c].to_s
        chain << c
      end
      lit = "[" + chain.map(&:dump).join(", ") + "]"
      code << "class #{cls}\n  RUSP_LINEAGE = #{lit}\n  def self.rusp_lineage\n    RUSP_LINEAGE\n  end\n\n" \
              "  def rusp_lineage\n    RUSP_LINEAGE\n  end\nend\n\n"
    end
    # Symbol callbacks and policy queries, per class, from the class bodies.
    cbs = {}
    queries = {}
    perform_kws = { "" => [""] } # job class -> the keyword parameters of its perform
    perform_kws.delete("")
    order = []
    app_files.each do |f|
      cls = ""
      priv = false
      File.read(f).each_line do |line|
        if (mm = line.match(/^\s*class\s+([A-Z][\w:]*)\s*<\s*([A-Z][\w:]*)/))
          cls = mm[1].to_s
          priv = false
          order << cls unless order.include?(cls)
        elsif line.match?(/^\s*(private|protected)\s*$/)
          priv = true
        elsif !cls.empty? && (mm = line.match(/^\s*(?:before|after)_perform\s+(:[^{\n]*)/))
          list = (cbs[cls] ||= [])
          mm[1].to_s.scan(/:(\w+[?!]?)/).each { |a| list << a[0].to_s unless list.include?(a[0].to_s) }
        elsif !cls.empty? && !priv && (mm = line.match(/^\s*def\s+([a-z_]\w*\?)/))
          list = (queries[cls] ||= [])
          list << mm[1].to_s unless list.include?(mm[1].to_s)
        elsif !cls.empty? && (mm = line.match(/^\s*def\s+perform\s*\((.*)\)/))
          kws = mm[1].to_s.scan(/(?:\A|,)\s*([a-z_]\w*):/).map { |x| x[0].to_s }
          perform_kws[cls] = kws unless kws.empty?
        end
      end
    end
    order.each do |cls|
      list = cbs[cls]
      next if list.nil? || !jobs.include?(cls)
      code << "class #{cls}\n  def rusp_callback(rusp_name)\n    case rusp_name\n"
      list.each { |a| code << "    when #{a.dump} then #{a}\n" }
      code << "    else super\n    end\n  end\nend\n\n"
    end
    # perform(post, note, notify: true): a job's keyword arguments, by
    # their literal names (no Symbol made at run time: Jobs.aj_deserialize)
    order.each do |cls|
      kws = perform_kws[cls]
      next if kws.nil? || !jobs.include?(cls)
      code << "class #{cls}\n  def rusp_perform_aj(a, k)\n    kw = {}\n"
      kws.each { |n| code << "    kw[:#{n}] = k[#{n.dump}] if k.key?(#{n.dump})\n" }
      code << "    perform(*a, **kw)\n  end\nend\n\n"
    end
    if used.include?("events")
      listeners = classes.select { |c| descends_from?(supers, c[0], "Rusp::Listener") && !c[0].start_with?("Rusp::") }.map { |c| c[0] }.uniq
      code << "module Rusp\n  def self.rusp_listener_handle(name, event)\n"
      if listeners.empty? # (Rusp.subscribe blocks only: no case without a when)
        code << "    raise Error, \"unknown listener \#{name}\"\n  end\nend\n\n"
      else
        code << "    case name\n"
        listeners.each { |l| code << "    when #{l.dump} then #{l}.new.handle(event)\n" }
        code << "    else raise Error, \"unknown listener \#{name}\"\n    end\n  end\nend\n\n"
      end
    end
    if used.include?("policy")
      policies = classes.select { |c| descends_from?(supers, c[0], "Rusp::Policy") && !c[0].start_with?("Rusp::") }.map { |c| c[0] }.uniq
      models = classes.select { |c| descends_from?(supers, c[0], "Rusp::Record") && !c[0].start_with?("Rusp::") }.map { |c| c[0] }
      policies.each do |pol|
        qs = queries[pol] || []
        next if qs.empty?
        code << "#{pol}.policy_actions #{qs.map(&:dump).join(", ")}\n"
        code << "class #{pol}\n  def rusp_query(q)\n    case q\n"
        qs.each { |q| code << "    when #{q.dump} then #{q}\n" }
        code << "    else super\n    end\n  end\nend\n\n"
      end
      # Deeper model classes first, so a subclass finds its own policy.
      pairs = []
      policies.each do |pol|
        next unless pol.end_with?("Policy") && pol != "ApplicationPolicy"
        model = pol[0, pol.length - 6].to_s
        pairs << [model, pol, models.include?(model) ? class_depth(supers, model) : -1]
      end
      pairs = pairs.sort_by { |a| -a[2].to_i }
      code << "module Rusp\n  def self.rusp_policy_for(user, record)\n"
      pairs.each do |a|
        if a[2].to_i >= 0
          code << "    return #{a[1]}.new(user, record) if record.is_a?(#{a[0]}) || record == #{a[0]}\n"
        end
      end
      pairs.each do |a|
        code << "    return #{a[1]}.new(user, record) if record == :#{underscore(a[0].split("::").last.to_s)}\n"
      end
      code << "    nil\n  end\nend\n"
    end
    File.write("#{gen_dir}/services.rb", code)
  end

  # `rusp generate authentication` lives in gem rusp_auth (gems/rusp_auth/cli.rb).

  # ---- new app -------------------------------------------------------------------------

  # config/importmap.rb of a new app: Turbo (Drive, Frames, Streams, hover
  # prefetch) and Stimulus, both vendored with Rusp, pinned under their
  # npm package names.
  #: (bool) -> String
  def self.new_app_importmap(hotwire)
    s = +"# JavaScript modules for the browser, no bundler (javascript_importmap_tags).\npin \"application\"\n"
    unless hotwire
      return s + "# No Turbo or Stimulus (rusp new --skip-hotwire); docs/views-and-frontend.md says how to add them.\n"
    end
    s << "pin \"@hotwired/turbo-rails\", to: \"turbo.min.js\"          # Turbo 8, vendored with Rusp\n"
    s << "pin \"@hotwired/stimulus\", to: \"stimulus.min.js\"          # vendored with Rusp\n"
    s << "pin \"@hotwired/stimulus-loading\", to: \"stimulus-loading.js\"\n"
    s << "pin_all_from \"app/javascript/controllers\", under: \"controllers\"\n"
    s
  end

  # app/javascript/application.js of a new app. Importing Turbo turns on
  # Turbo Drive: links and forms load the next page with fetch and swap
  # the <body>, and a link is fetched as the pointer rests on it.
  #: (bool) -> String
  def self.new_app_application_js(hotwire)
    s = +"// Loaded by every page (config/importmap.rb, javascript_importmap_tags).\n"
    return s + "// No Turbo or Stimulus (rusp new --skip-hotwire).\n" unless hotwire
    s + "import \"@hotwired/turbo-rails\"\nimport \"controllers\"\n"
  end

  def self.new_app(name)
    die("#{name} already exists") if Dir.exist?(name)
    mkdir_p(name)
    Dir.chdir(name)
    write_skeleton(name, false) # cli/environments.rb: the folders, config files and scripts
    write_new_lock
    # No root route yet: development shows Rusp's welcome page at / until
    # the app routes it (lib/rusp/support/welcome.rb); the tools are mounted.
    write("config/routes.rb", new_app_routes($rusp_new_skip_tools)) # (cli/modules.rb)
    write("config/application.rb", application_rb(name, ""))
    hotwire = !$rusp_new_skip_hotwire # rusp new --skip-hotwire: no Turbo, no Stimulus
    write("config/importmap.rb", new_app_importmap(hotwire))
    write("app/javascript/application.js", new_app_application_js(hotwire))
    if hotwire
      write("app/javascript/controllers/index.js", "// Registers every controllers/*_controller module of the import map\n// (data-controller=\"hello\" -> hello_controller.js).\nimport { application } from \"controllers/application\"\nimport { eagerLoadControllersFrom } from \"@hotwired/stimulus-loading\"\neagerLoadControllersFrom(\"controllers\", application)\n")
      write("app/javascript/controllers/application.js", "import { Application } from \"@hotwired/stimulus\"\n\nconst application = Application.start()\n\napplication.debug = false\nwindow.Stimulus = application\n\nexport { application }\n")
    end
    write("app/controllers/application_controller.rb",
          "class ApplicationController < ActionController::Base\n  protect_from_forgery\nend\n")
    write("app/views/layouts/application.html.erb", <<~ERB)
      <!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title><%= @title || "#{camelize(name)}" %></title>
        <link rel="icon" href="/icon.svg" type="image/svg+xml">
        <%= csrf_meta_tags %>
        <%= stylesheet_link_tag "application", "data-turbo-track": "reload" %>
        <%= javascript_importmap_tags %>
      </head>
      <body>
        <main>
          <% if flash.notice %><p class="notice"><%= flash.notice %></p><% end %>
          <% if flash.alert %><p class="alert"><%= flash.alert %></p><% end %>
          <%= yield %>
        </main>
      </body>
      </html>
    ERB
    write("app/assets/stylesheets/application.css", APP_CSS)
    new_app_tools(name, $rusp_new_skip_tools) # authentication, config/initializers/admin.rb, app/admin (cli/modules.rb)
    new_summary(name, "", new_app_steps(name))
  end

  # What to run after `rusp new NAME`: into the app, then the server. A
  # missing toolchain stops `rusp server` with one line naming `rusp check
  # --fix`, the only command that downloads or builds it.
  #: (String) -> Array[String]
  def self.new_app_steps(name)
    ["cd #{name}", "rusp server"]
  end

  # app/assets/stylesheets/application.css of a new app: the layout, flash
  # messages, tables, forms and buttons the generators' views use, in light
  # and dark (prefers-color-scheme).
  APP_CSS = <<~CSS
    /* The app's styles, linked by app/views/layouts/application.html.erb. */
    :root {
      color-scheme: light dark;
      --bg: #fafaf9;
      --surface: #ffffff;
      --text: #1c1917;
      --muted: #57534e;
      --border: #e7e5e4;
      --accent: #be123c;
      --on-accent: #ffffff;
      --focus: rgba(225, 29, 72, 0.25);
      --notice-bg: #ecfdf3;
      --notice: #166534;
      --alert-bg: #fef2f2;
      --alert: #b91c1c;
      --radius: 10px;
    }

    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #0f0d0c;
        --surface: #1a1716;
        --text: #f5f5f4;
        --muted: #a8a29e;
        --border: #302a28;
        --accent: #fb7185;
        --on-accent: #1f0710;
        --focus: rgba(251, 113, 133, 0.3);
        --notice-bg: #0d2a1a;
        --notice: #86efac;
        --alert-bg: #3a1010;
        --alert: #fca5a5;
      }
    }

    *, *::before, *::after { box-sizing: border-box; }

    body {
      margin: 0;
      background: var(--bg);
      color: var(--text);
      font: 16px/1.6 system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
      -webkit-font-smoothing: antialiased;
    }

    main { max-width: 880px; margin: 0 auto; padding: 48px 24px 64px; }

    h1 { margin: 0 0 24px; font-size: 1.875rem; line-height: 1.2; letter-spacing: -0.02em; }
    h2 { margin: 32px 0 12px; font-size: 1.25rem; letter-spacing: -0.01em; }

    a { color: var(--accent); text-underline-offset: 3px; }

    code { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 0.9em; }

    a:focus-visible, button:focus-visible, input:focus-visible, select:focus-visible, textarea:focus-visible {
      outline: 2px solid var(--accent);
      outline-offset: 2px;
    }

    /* Flash messages and form errors */
    .notice, .alert, .errors { margin: 0 0 24px; padding: 12px 16px; border-radius: var(--radius); }
    .notice { background: var(--notice-bg); color: var(--notice); }
    .alert, .errors { background: var(--alert-bg); color: var(--alert); }
    .errors ul { margin: 0; padding-left: 20px; }
    .field-error { margin-top: 6px; color: var(--alert); font-size: 14px; }

    /* A page's title with its main action */
    .header { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px 24px; margin-bottom: 24px; }
    .header h1 { margin: 0; }

    /* Tables */
    .table { overflow-x: auto; border: 1px solid var(--border); border-radius: 12px; background: var(--surface); }
    table { width: 100%; border-collapse: collapse; }
    th, td { padding: 12px 16px; border-bottom: 1px solid var(--border); text-align: left; vertical-align: top; }
    th { color: var(--muted); font-size: 12px; font-weight: 600; letter-spacing: 0.05em; text-transform: uppercase; }
    td { overflow-wrap: anywhere; }
    tbody tr:last-child td { border-bottom: 0; }
    tbody tr:hover { background: color-mix(in srgb, var(--accent) 4%, transparent); }
    td.row-actions { width: 1%; white-space: nowrap; overflow-wrap: normal; text-align: right; }
    td.row-actions a + a { margin-left: 8px; }
    .empty { padding: 40px 16px; border: 1px dashed var(--border); border-radius: 12px; color: var(--muted); text-align: center; }

    /* One record */
    .record { margin: 0 0 24px; padding: 4px 24px; border: 1px solid var(--border); border-radius: 12px; background: var(--surface); }
    .record div { display: grid; grid-template-columns: minmax(120px, 1fr) 3fr; gap: 16px; padding: 14px 0; border-bottom: 1px solid var(--border); }
    .record div:last-child { border-bottom: 0; }
    .record dt { color: var(--muted); font-weight: 600; }
    .record dd { margin: 0; overflow-wrap: anywhere; white-space: pre-line; }

    /* Forms */
    .field { margin-bottom: 20px; }
    .field label { display: block; margin-bottom: 6px; font-size: 14px; font-weight: 600; }
    input[type=text], input[type=email], input[type=password], input[type=number], input[type=search], input[type=url],
    input[type=tel], input[type=date], input[type=datetime-local], input[type=time], select, textarea {
      width: 100%;
      padding: 10px 12px;
      border: 1px solid var(--border);
      border-radius: 8px;
      background: var(--surface);
      color: var(--text);
      font: inherit;
    }
    textarea { min-height: 140px; resize: vertical; }
    input:focus, select:focus, textarea:focus { border-color: var(--accent); box-shadow: 0 0 0 3px var(--focus); outline: none; }
    input[aria-invalid=true], textarea[aria-invalid=true], select[aria-invalid=true] { border-color: var(--alert); }
    input[type=checkbox], input[type=radio] { width: 18px; height: 18px; accent-color: var(--accent); vertical-align: middle; }

    /* Buttons and the row of actions under a form or a record */
    .actions { display: flex; flex-wrap: wrap; align-items: center; gap: 12px 16px; margin-top: 24px; }
    button, .button, input[type=submit] {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      padding: 9px 16px;
      border: 1px solid var(--accent);
      border-radius: 8px;
      background: var(--accent);
      color: var(--on-accent);
      font-family: inherit;
      font-size: 15px;
      font-weight: 600;
      line-height: 1.25;
      text-decoration: none;
      cursor: pointer;
    }
    button:hover, .button:hover, input[type=submit]:hover { filter: brightness(1.08); }
    .button_to { display: inline; margin: 0; }
    .button_to button { border-color: var(--border); background: var(--surface); color: var(--text); }
    .button_to button:hover { border-color: var(--accent); filter: none; }

    @media (max-width: 600px) {
      main { padding: 32px 16px 48px; }
      h1 { font-size: 1.5rem; }
      .record div { grid-template-columns: 1fr; gap: 2px; }
    }
  CSS

  TEST_HELPER = "# Loaded before every test file by `rusp test`. Shared helpers go in\n" \
                "# Rusp::TestCase (model tests) or Rusp::IntegrationTest (requests).\n" \
                "class Rusp::TestCase\nend\n"

  # Dockerfile (a Linux build stage with Spinel at the verified revision,
  # then a slim runtime image holding only the binary) and .dockerignore.
  def self.write_deploy_files(name)
    rev = pinned_spinel
    write("Dockerfile", <<~DOCKER)
      # Build: docker build -t #{name} --build-context rusp=/path/to/rusp .
      # Run:   docker run -p 3000:3000 -v #{name}-data:/data -e SECRET_KEY_BASE=... #{name}
      FROM debian:bookworm AS build
      RUN apt-get update && apt-get install -y --no-install-recommends \\
            build-essential git ca-certificates ruby libssl-dev zlib1g-dev pkg-config \\
       && rm -rf /var/lib/apt/lists/*
      # The Spinel of rusp.lock (SPINEL_REV=... overrides it)
      ARG SPINEL_REV=
      COPY rusp.lock /tmp/rusp.lock
      RUN rev="${SPINEL_REV:-$(sed -n 's/^spinel //p' /tmp/rusp.lock)}" \\
       && repo="$(sed -n 's/^spinel_repo //p' /tmp/rusp.lock)" \\
       && git clone "${repo:-https://github.com/AdamMusa/spinel}" /spinel && cd /spinel && git checkout "${rev:-#{rev.empty? ? "master" : rev}}" \\
       && gem install --no-document prism && make deps && make -j"$(nproc)"
      COPY --from=rusp . /rusp
      RUN rm -rf /rusp/bin /rusp/build && SPINEL=/spinel/spinel /rusp/cli/build.sh
      WORKDIR /app
      COPY . .
      RUN rm -rf #{gen_dir} bin/#{name} && /rusp/bin/rusp build && cp #{BIN_SCRIPTS.include?(name) ? gen_dir : "bin"}/#{name} /#{name}

      FROM debian:bookworm-slim
      RUN apt-get update && apt-get install -y --no-install-recommends libssl3 ca-certificates curl \\
       && rm -rf /var/lib/apt/lists/* && useradd --system --home /data app && mkdir -p /data && chown app /data
      # (bin/#{name}; with the tasks binary, bin/#{name}-tasks too)
      COPY --from=build /out/ /usr/local/bin/
      USER app
      WORKDIR /data
      ENV RUSP_ENV=production HOST=0.0.0.0 PORT=3000 DATABASE_PATH=/data/production.sqlite3
      EXPOSE 3000
      HEALTHCHECK --interval=10s --timeout=3s CMD curl -fsS http://127.0.0.1:3000/up || exit 1
      CMD ["#{name}"]
    DOCKER
    write(".dockerignore", "bin/\ntmp/\ndb/*.sqlite3*\n.env\nconfig/master.key\nconfig/credentials/*.key\n.git/\n")
  end

  # A backend for a decoupled frontend (React, Vue, Svelte, mobile...):
  # JSON API, token auth, CORS, WebSockets, and the built SPA served from
  # public/ with client-side-routing fallback.
  def self.new_api_app(name)
    die("#{name} already exists") if Dir.exist?(name)
    mkdir_p(name)
    Dir.chdir(name)
    write_skeleton(name, true) # cli/environments.rb
    write_new_lock
    write("config/application.rb", application_rb(name, "\n") + <<~RUBY)
      Rusp.api_only!
      # The dev server of your frontend (Vite, Next, ...). "*" allows any origin.
      Rusp.cors origins: ["http://localhost:5173", "http://localhost:3000"], credentials: true
    RUBY
    write("config/routes.rb", <<~RUBY)
      Rusp.routes do
        namespace :api do
          post "/login", to: "sessions#create"
          delete "/logout", to: "sessions#destroy"
          get "/me", to: "sessions#show"
        end
        cable "/cable"
        spa_fallback "index.html"
      end
    RUBY
    write("app/models/user.rb", <<~RUBY)
      class User < ApplicationRecord
        include Rusp::SecurePassword
        include Rusp::HasApiTokens
        validates :email, presence: true, uniqueness: true, format: { with: /@/ }
      end
    RUBY
    write_migration(migration_version, "create_users", <<~RUBY)
      create_table :users do |t|
        t.string :email, null: false
        t.string :name
        t.string :password_digest
        t.timestamps
      end
      add_index :users, :email, unique: true
    RUBY
    write("app/controllers/application_controller.rb", "class ApplicationController < Rusp::Controller\n  skip_forgery_protection # API clients authenticate with tokens\nend\n")
    write("app/controllers/api/sessions_controller.rb", <<~RUBY)
      module Api
      end

      class Api::SessionsController < ApplicationController
        before_action :authenticate_token!, only: [:show, :destroy]
        rate_limit to: 10, within: 60, only: [:create]

        # POST /api/login {"email": "...", "password": "..."} -> {"token": "..."}
        def create
          user = User.find_by(email: params[:email].to_s)
          if user ? user.authenticate(params[:password].to_s) : Rusp::BCrypt.dummy_verify(params[:password].to_s)
            render json: user.create_token("login").as_json, status: :created
          else
            render json: { error: "Invalid email or password" }, status: :unauthorized
          end
        end

        def show
          render json: token_owner.as_json
        end

        def destroy
          current_token.destroy
          head :no_content
        end
      end
    RUBY
    write("public/index.html", <<~HTML)
      <!doctype html>
      <html lang="en">
      <head><meta charset="utf-8"><title>#{camelize(name)}</title></head>
      <body>
        <h1>#{camelize(name)}</h1>
        <p>Put your frontend in <code>frontend/</code> (a package.json with a Vite config): <code>rusp build</code> builds it once and embeds it, <code>rusp server</code> runs its dev server.
        Unknown paths fall back to this file, so client-side routing works.</p>
      </body>
      </html>
    HTML
    write("test/integration/sessions_test.rb", <<~RUBY)
      # Run with `rusp test`.
      class SessionsTest < Rusp::IntegrationTest
        def test_login_and_me
          User.create!(email: "ada@example.com", password: "password123")
          post "/api/login", json: { email: "ada@example.com", password: "password123" }
          assert_response :created
          token = json_response["token"]
          get "/api/me", headers: { "Authorization" => "Bearer \#{token}" }
          assert_response :success
          assert_equal "ada@example.com", json_response["email"]
        end

        def test_bad_password
          post "/api/login", json: { email: "nobody@example.com", password: "x" }
          assert_response :unauthorized
        end
      end
    RUBY
    new_summary(name, "API ", new_app_steps(name))
  end

  # ---- spinel ---------------------------------------------------------------------

  # The Spinel revision Rusp is verified against (SPINEL_VERSION at the
  # repository root) versus the compiler in use. A mismatch is a warning:
  # other revisions usually work, but are untested.
  # (kept per Spinel binary, toolchain_identity: running `spinel -v` on
  # every command took a quarter of a second)
  def self.spinel_revision
    bin = spinel_bin
    memo = File.join(RUSP_CACHE_DIR, "spinel-revisions", Rusp::Digest::SHA256.hexdigest(toolchain_identity(bin))[0, 16].to_s)
    return File.read(memo).strip if File.file?(memo)
    out = capture([bin, "-v"])
    m = out.match(/\(([0-9a-f]{7,40})\)/)
    rev = m ? m[1].to_s : ""
    begin
      mkdir_p(File.dirname(memo))
      File.write(memo, rev + "\n") unless rev.empty?
    rescue SystemCallError
      nil
    end
    rev
  end

  # SPINEL_VERSION: the revision on its first line, the repository it is
  # taken from on the second (cli/spinel_lock.rb).
  def self.pinned_spinel
    f = File.join(RUSP_HOME, "SPINEL_VERSION")
    File.exist?(f) ? File.read(f).lines.first.to_s.strip : ""
  end

  def self.pinned_spinel_repo
    f = File.join(RUSP_HOME, "SPINEL_VERSION")
    line = File.exist?(f) ? File.read(f).lines[1].to_s.strip : ""
    line.empty? ? SPINEL_REPO : line
  end

  def self.spinel_matches?(have, want)
    return true if want.empty? || have.empty?
    want.start_with?(have) || have.start_with?(want)
  end

  def self.check_spinel_version
    return if ENV["RUSP_SKIP_SPINEL_CHECK"] == "1"
    have = spinel_revision
    want = pinned_spinel
    return if spinel_matches?(have, want)
    warn_msg "Spinel #{have} is not the verified revision #{want[0, 12]} (SPINEL_VERSION); " \
                 "set RUSP_SKIP_SPINEL_CHECK=1 to silence"
  end

  # Output of a command (argv form, no shell), "" if it cannot run.
  def self.capture(argv)
    IO.popen(argv, err: [:child, :out]) { |io| io.read }.to_s
  rescue SystemCallError
    ""
  end

  # tmp/rusp/main.rb without the migrations and the db: commands (bin/<app>,
  # beside bin/<app>-tasks): the versions of the migrations are kept, to
  # tell at boot whether the tasks binary has something to apply.
  def self.gen_server_main(m, root, migrations)
    drop = migrations.map { |f| "require_relative #{File.join(root, f).dump}" }
    drop << "require_relative #{File.join(root, "#{gen_dir}/schema").dump}"
    drop << "require_relative #{File.join(root, "#{gen_dir}/db_tasks").dump}"
    drop << "Rusp::DbTasks.dispatch(ARGV)"
    versions = [0].first(0)
    migrations.each do |f|
      File.read(f).scan(/Rusp::MIGRATIONS << \w+\.new\((\d+)/).flatten.each { |v| versions << v.to_s.to_i }
    end
    s = +""
    m.each_line do |l|
      line = l.chomp
      next if drop.include?(line)
      if line == "Rusp.run"
        versions.each { |v| s << "Rusp::TASK_VERSIONS << #{v}\n" }
        s << "Rusp.exec_db_tasks(ARGV)\n"
      end
      s << l
    end
    s
  end

  $rusp_cli_defines = [""].first(0)
  $rusp_cli_check_deep = false

  # The feature root of the standard libraries Rusp implements itself
  # (base64, securerandom, digest, digest/sha1, digest/sha2, digest/md5):
  # ahead of Spinel's packages on every build's feature path (-I when
  # compiled, $LOAD_PATH under Fluxpinel), so a `require "digest/sha2"` in
  # the app or a gem gets the Digest the framework uses instead of a second
  # implementation loaded over it.
  # Can the Spinel that builds count polls for a program hook
  # (--poll-hook: its runtime declares sp_poll_hook)?
  #: () -> bool
  def self.spinel_poll_hook?
    h = File.join(File.dirname(spinel_bin), "lib/sp_sched.h")
    File.exist?(h) && File.read(h).include?("sp_poll_hook")
  end

  #: () -> String
  def self.stdlib_root
    File.join(RUSP_HOME, "lib/rusp/stdlib")
  end

  # `rusp build --dev` uses Spinel's --incremental: unchanged C units come
  # from a cache, so a rebuild after a small edit skips most of the C
  # compile. Release builds (`rusp build`) are whole-program, at Spinel's -O2;
  # Spinel compiles a generated unit of 4 MB or more (hello's is) as one
  # part per core, which measured within noise of a single unit
  # (docs/performance-defaults.md).
  def self.spinel_compile(src, out, incremental)
    if $rusp_cli_check && !$rusp_cli_check_deep # `rusp check` without --deep: the build's own steps only
      say "rusp check: build steps ok"
      exit(0)
    end
    # A new binary must be a new file: on macOS, overwriting an executable
    # in place can get its next launch SIGKILLed (the kernel still holds
    # the old file's code signature). `rusp check` (spinel -c into
    # tmp/rusp/rusp_check.c) leaves the built binary as it is.
    File.delete(out) if File.exist?(out) && !$rusp_cli_check
    argv = [spinel_bin, src, "-o", out, "-I", stdlib_root]
    gems_include_args.each { |a| argv << a } # -I <gem>/lib per resolved gem (cli/gems.rb)
    argv << "-I" << File.expand_path("lib") if app_lib_root? # `require "x"` finds the app's lib/x.rb
    if incremental && ENV["RUSP_INCREMENTAL"] != "0"
      argv << "--incremental"
      # its unit cache, one per Spinel binary (unless SPINEL_CACHE_DIR is set)
      if ENV["SPINEL_CACHE_DIR"].to_s.empty?
        ENV["SPINEL_CACHE_DIR"] = File.join(RUSP_CACHE_DIR, "spinel-units", Rusp::Digest::SHA256.hexdigest(toolchain_identity(spinel_bin))[0, 16].to_s)
      end
    end
    # A release build (rusp build) compiles the C in one part per core, in
    # parallel: a fresh full app's C (about 38 MB) took over a minute as one
    # unit on an idle machine. A split binary is a little larger (hello by
    # 50 KB, page and CRUD by 233 KB) at about the same instruction counts.
    # RUSP_BUILD_JOBS=1 keeps one unit (the smallest binary); N compiles in N
    # parts (0: Spinel decides, splitting only C of 4 MB or more).
    unless incremental
      jobs = ENV["RUSP_BUILD_JOBS"].to_s
      jobs = $rusp_cli_jobs if jobs.empty?
      jobs = build_cores.to_s if jobs.empty?
      argv << "--jobs=#{jobs}"
    end
    $rusp_cli_defines.each { |d| argv << "-D" << d }
    # A database app links Rusp's own SQLite (lib/rusp/record/adapters/sqlite.rb), built
    # once from vendor/sqlite. --link quotes the path (spaces are fine).
    if File.read(src).include?("rusp/record/base\"")
      fts = fts_used?(src)
      lib = $rusp_cli_check ? "" : sqlite_archive(fts) # `rusp check` links nothing
      return false if lib.empty? && !$rusp_cli_check
      argv << "--link" << lib unless $rusp_cli_check
      # No model is searchable: the search-index setup (one copy per
      # model class, ~95 KB in the page app) is folded away too.
      argv << "-D" << "RUSP_SEARCH=false" unless fts
    end
    # An app that registers no WebSocket endpoint (`cable "/path"` in its
    # routes, or a framework part that does, like the dashboard) is built
    # without the event loop's WebSocket paths: RUSP_WEBSOCKETS=false
    # folds them away (~270 KB of a hello app's 2.6 MB).
    argv << "-D" << "RUSP_WEBSOCKETS=false" unless websockets_used?(src)
    # An app whose own code waits in a request (sleep in a controller,
    # Rusp.sleep_ms, tasks, channels, Live/SSE streams) runs its requests
    # on coroutines by default, so those waits park instead of holding the
    # worker (lib/rusp/server/park.rb); RUSP_PARK=0/1 at run time still
    # decides. Other apps keep the plain path: a coroutine per request
    # costs a hello request about a fifth more instructions.
    why = park_point_used(src)
    unless why.empty?
      argv << "-D" << "RUSP_PARK_DEFAULT=true"
      status("parking", "on (app uses #{why}; RUSP_PARK=0 turns it off)") unless $rusp_cli_check
    end
    # Embedded files served as public/ always was (no gzip copies, per-file
    # Cache-Control or public_file_server headers): the extra paths fold away.
    argv << "-D" << "RUSP_ASSET_EXTRAS=false" unless asset_extras_used?
    # `spa "/x"` routes, public/<status>.html error pages
    # (cli/environments.rb): compiled in only for apps that have them.
    argv << "-D" << "RUSP_SPA=true" if spa_used?(src)
    argv << "-D" << "RUSP_ERROR_PAGES=true" if !Dir.glob("public/{400,404,422,500}.html").empty? || ENV["RUSP_ERROR_PAGES"] == "1"

    # An app that declares nothing of the supervision tree (its own
    # children, groups, boot steps, dynamic children, unique tasks) keeps
    # the fixed groups and their defaults without the code for those
    # (lib/rusp/server/supervision_tree.rb, ~150 KB of a hello app).
    tree = supervision_tree_used?(src)
    argv << "-D" << "RUSP_SUPERVISION_TREE=false" unless tree
    # The master as a C process that never runs the program
    # (lib/rusp/server/lean_master.rb): release builds of an app with the
    # fixed tree and telemetry off (its master keeps a slot of the shared
    # telemetry region and emits the tree's events); development and test
    # builds keep it in Ruby.
    tel = telemetry_config[0]["enabled"] == "true" || dashboard_compiled?("app", false)
    argv << "-D" << "RUSP_LEAN_MASTER=false" if incremental || tree || tel || windows_host? # (Windows: no fork)
    layers = request_layers_used(src)
    argv << "-D" << "RUSP_TEMPLATES=false" unless layers.include?("templates")
    argv << "-D" << "RUSP_SESSIONS=false" unless layers.include?("sessions")
    argv << "-D" << "RUSP_UPLOADS=false" unless layers.include?("uploads")
    # Parts no file of the program names are left out of a release build
    # (part_used?): parked requests (for an app with no database and no park
    # point), live views, turbo streams, redirect routes, and the multi-line
    # request log (unless configured: requests are then logged one line
    # each). Development and test builds keep them all.
    # (each one defined either way: lib/rusp.rb requires live views and
    # redirect routes only `if` theirs, and a class that subclasses one
    # compiles only with the condition known)
    parts = { "COROUTINES" => true, "LIVE" => true, "TURBO" => true, "REDIRECTS" => true, "REQUEST_LOG" => true }
    unless incremental
      db = File.read(src).include?("rusp/record/base\"")
      parts["COROUTINES"] = db || !why.empty? || part_used?(src, "COROUTINES", PARK_POINT_CALL)
      parts["LIVE"] = part_used?(src, "LIVE", LIVE_PART_WORDS, %w[app/live app/components])
      parts["TURBO"] = part_used?(src, "TURBO", TURBO_WORDS) || !Dir.glob("app/views/**/*.turbo_stream*").empty?
      parts["REDIRECTS"] = part_used?(src, "REDIRECTS", REDIRECT_ROUTE)
      parts["REQUEST_LOG"] = ENV["RUSP_LOG"] == "1" || request_log_configured? || part_used?(src, "REQUEST_LOG", REQUEST_LOG_WORDS)
    end
    parts.each { |name, used| argv << "-D" << "RUSP_#{name}=#{used}" }
    # Preemption (lib/rusp/server/coroutine.rb): a program whose requests
    # run on coroutines is built with Spinel's counted polls where that
    # Spinel has them (--poll-hook), so a request that computes for long
    # is parked after RUSP_PREEMPT_MS and its worker serves the others
    # meanwhile. RUSP_PREEMPT=0 builds without them.
    argv << "--poll-hook" if parts["COROUTINES"] && ENV["RUSP_PREEMPT"] != "0" && spinel_poll_hook?
    # macOS: export only main. Every global function was otherwise in the
    # export trie and, being exported, a root dead-stripping keeps (hello:
    # 1,516 symbols, ~100 KB of the binary). Nothing in Rusp or Spinel's
    # runtime looks its own symbols up by name; backtraces are unchanged.
    # (Release builds only: an incremental build compiles its units with
    # -c, where clang warns that the linker flag is unused.)
    cc = darwin? && !incremental && ENV["RUSP_EXPORT_ALL"] != "1" ? " -Wl,-exported_symbol,_main" : ""
    # macOS: each import bound to the system library that exports it
    # (libsystem_c, libsystem_kernel, ...) instead of to libSystem, whose
    # exports are those of ~40 libraries it re-exports: dyld finds a symbol
    # bound to libSystem by searching them in turn, ~50 k instructions per
    # import, before the program's first line (hello's 234 imports: 23.4 M
    # instructions at its first constructor against 15.3 M, a C program
    # that imports nothing 13.2 M). The libraries with no import are dropped
    # again (-dead_strip_dylibs); libSystem stays for anything else. A binary
    # is bound to the libraries of the macOS it was built for, so a later
    # macOS that moved one of its functions to another of them would refuse
    # to start it ("Symbol not found"): rebuild it, or RUSP_DIRECT_BIND=0.
    unless incremental || $rusp_cli_check || ENV["RUSP_DIRECT_BIND"] == "0"
      parts = libsystem_parts
      parts.each { |t| argv << "--link" << t }
      cc += " -Wl,-dead_strip_dylibs" unless parts.empty?
    end
    # Solo (lib/rusp/server/lean_master.rb): a lean-master build of an app
    # with no WebSockets is served by the process it starts in until it
    # needs the master (RUSP_SOLO=0 at run time: never); a database app's
    # setup and WAL checkpoints run in it.
    solo = !incremental && !tree && !tel && !windows_host? && argv.include?("RUSP_WEBSOCKETS=false")
    cc += " -DRUSP_SOLO_BUILD=1" if solo
    argv << "--cc=cc#{cc}" unless cc.empty?
    # Windows: lib/rusp/win32 first on the C include path, the POSIX headers
    # Rusp's C uses that Windows lacks (docs/windows.md).
    argv << windows_cc if windows_host?
    # Linux before glibc 2.34 (AlmaLinux 8 has 2.28) keeps pthread_create,
    # pthread_once and the rest in libpthread, which Spinel links only with
    # its threaded runtime; Rusp's own C calls them in an app without
    # threads too (the gzip CRC table, bcrypt's hashing threads). On a
    # later glibc the library is an empty stub.
    argv << "--link" << "-lpthread" if linux? && !$rusp_cli_check
    # (what detection turned off, for rusp build --report)
    $rusp_cli_folded = [""].first(0)
    argv.each { |a| $rusp_cli_folded << a.delete_suffix("=false") if a.start_with?("RUSP_") && a.end_with?("=false") }
    return check_spinel(argv) if $rusp_cli_check # `rusp build --check`: C only (cli/check.rb)
    gems_spinel_system(argv) # system(*argv); maps a refusal in a gem's file to the gem (cli/gems.rb)
  end

  # Is this line of Spinel's output shown? Its warnings about the app's own
  # files are (app/, config/, db/, lib/, test/, and their rewritten copies
  # in tmp/rusp/); those about Rusp's lib/, the code `rusp build` generates,
  # the gems and Spinel's packages -- nothing the app's developer wrote or
  # can change -- only with --verbose. Every other line is shown.
  #: (String) -> bool
  def self.spinel_line_shown?(line)
    return true if $rusp_cli_verbose
    m = line.match(/\A(?:spinel: )?(\/[^:\n]+):\d+(?::\d+)?: warning: /)
    return true if m.nil?
    root = Dir.pwd + "/"
    path = m[1].to_s
    return false unless path.start_with?(root)
    rel = path.delete_prefix(root)
    return true unless rel.start_with?("#{gen_dir}/")
    ["#{gen_dir}/models/", "#{gen_dir}/controllers/", "#{gen_dir}/test/", "#{gen_dir}/migrate/", "#{gen_dir}/runner_script.rb"].any? { |d| rel.start_with?(d) }
  end

  # The text stubs (.tbd) of the libraries libSystem re-exports, from the
  # SDK the compiler uses, in libSystem's order; [] off macOS or when the
  # SDK has none of them (the build binds to libSystem as before).
  #: () -> Array[String]
  def self.libsystem_parts
    return [] unless darwin?
    sdk = capture(["xcrun", "--show-sdk-path"]).strip
    tbd = File.join(sdk, "usr/lib/libSystem.B.tbd")
    return [] if sdk.empty? || !File.exist?(tbd)
    sec = File.read(tbd)[/^reexported-libraries:\n(.*?)^\S/m, 1].to_s
    names = sec.scan(%r{/usr/lib/system/([\w.+-]+)\.dylib}).flatten.uniq
    names.map { |n| File.join(sdk, "usr/lib/system", "#{n}.tbd") }.select { |f| File.exist?(f) }
  end

  # The cores a release build compiles its C on: every core the machine
  # has (1 when Ruby cannot tell).
  def self.build_cores
    require "etc"
    n = Etc.nprocessors.to_i
    n > 0 ? n : 1
  rescue StandardError, LoadError
    1
  end

  # (the Ruby running the command says where it is: no uname, which a
  # Windows Ruby outside MSYS2 has not)
  def self.darwin?
    RUBY_PLATFORM.include?("darwin")
  end

  # A native Windows build (Spinel's MinGW-w64 port), not WSL2.
  def self.windows_host?
    RUBY_PLATFORM.include?("mingw")
  end

  # A program's file name: with .exe on Windows, where the compiler writes
  # `-o out` as out.exe.
  #: (String) -> String
  def self.exe(path)
    windows_host? ? "#{path}.exe" : path
  end

  # Windows: Rusp's Windows headers for the C Fluxpinel compiles (an
  # ffi_source's #include <sys/epoll.h>), as `rusp build` gives them to
  # Spinel's compile (windows_cc); nothing elsewhere.
  #: () -> String
  def self.windows_headers
    return "" unless windows_host?
    dir = File.join(RUSP_HOME, "lib/rusp/win32")
    "module RuspWindowsHeaders\n  ffi_cflags #{("-I" + dir + " -include " + File.join(dir, "rusp_win32.h")).dump}\nend\n"
  end

  # Windows: the server's supervisor (lib/rusp/server/windows.rb), loaded
  # before Rusp.run; nothing elsewhere.
  #: () -> String
  def self.windows_require
    windows_host? ? "require_relative #{File.join(RUSP_HOME, "lib/rusp/server/windows").dump}\n" : ""
  end

  # Spinel's C compiler on Windows, with Rusp's Windows headers ahead of
  # Spinel's own (lib/rusp/win32 wraps some of those).
  def self.windows_cc
    "--cc=gcc -I#{File.join(RUSP_HOME, "lib/rusp/win32")}"
  end

  def self.linux?
    RUBY_PLATFORM.include?("linux")
  end

  # Does any file the program loads register a WebSocket endpoint? Asks
  # Spinel for the files (--dump-load-graph) and looks for the routes DSL's
  # `cable "/path"` (or `x.cable("/path")`). When in doubt: yes.
  def self.websockets_used?(src)
    return true if ENV["RUSP_WEBSOCKETS"] == "1"
    files = program_files(src)
    return true if files.empty?
    files.each do |f|
      return true unless File.file?(f)
      File.read(f).split("\n").each do |line|
        code = line.lstrip
        next if code.start_with?("#") || code.start_with?("def ")
        return true if code.match?(/\Acable(\s|\(|\z)/) || line.match?(/[{;]\s*cable[\s(]/) || line.match?(/\.cable\s*\(?\s*["']/)
      end
    end
    false
  end

  # The park points an app's own code names: what makes RUSP_PARK its
  # default. Read from the program's files but the framework's own (which
  # define them), comment lines left out. Answers what was found first
  # ("" for none).
  PARK_POINT_CALL = /\bRusp\.(sleep_ms|spawn)\b|\bRusp::(Task|TaskChannel|SSE|Streaming)\b|\bActionController::Live\b|\bsend_stream\b|\bresponse\.stream\b/
  CONTROLLER_SLEEP = /(\A|[\s;(])sleep[\s(]/

  def self.park_point_used(src)
    lib = File.join(RUSP_HOME, "lib") + "/"
    integrations = File.join(lib, "rusp/integrations") + "/"
    program_files(src).each do |f|
      next if f.start_with?(lib) && !f.start_with?(integrations)
      next unless File.file?(f)
      controller = f.include?("/app/controllers/") || f.end_with?("_controller.rb")
      File.read(f).split("\n").each do |line|
        code = line.lstrip
        next if code.start_with?("#")
        m = line.match(PARK_POINT_CALL)
        return m[0] if m
        return "sleep in a controller" if controller && line.match?(CONTROLLER_SLEEP)
      end
    end
    ""
  end

  # Does any file the program loads (the app's, an integration's) declare
  # part of the supervision tree? The framework's own files (but for its
  # integrations) are left out, and comment lines. When in doubt: yes. RUSP_SUPERVISION_TREE=1 forces it in.
  SUPERVISION_TREE_CALL = /\bRusp\.(supervise|supervision_group|boot_step|unique_task|supervisor)\b|\bRusp::(SupervisedChild|ChildRef|SupervisorClient)\b/

  # The request layers an app uses, of templates, sessions (cookies,
  # session, flash, CSRF tokens) and uploads (multipart bodies): code its
  # requests never run is folded away. Read from every file the program
  # loads but the framework's own core (the files any app loads), and the
  # compiled templates; a framework part that renders pages or keeps a
  # session (admin, dashboard, auth, mailers, storage, ...) keeps them all.
  # When in doubt: all. RUSP_TEMPLATES=1, RUSP_SESSIONS=1, RUSP_UPLOADS=1 force one in.
  LAYER_CORE = %w[support/environment crypto/base64 crypto/digest crypto/secure_random support/json support/rails_compat
                  server/native server/memory server/params controller/uploads crypto/aes_gcm server/request server/response
                  routing/router controller/controller controller/web view/form_builder cable/cable controller/api
                  controller/middleware controller/app server/server support/logging support/maintenance
                  routing/redirect_controller view/i18n view/helpers view/turbo view/live view/live_diff telemetry/telemetry view/escape view/jbuilder
                  security/http_guard server/stream security/csp routing/constraints controller/signed_urls security/origin
                  security/rate_limit server/elastic server/supervision server/park server/supervision_tree telemetry/events
                  telemetry/native server/cable_hub support/events controller/page_cache]
  LAYER_QUIET = %r{/lib/rusp/(record|crypto|support|server|security|routing|jobs|cable|telemetry/(?!dashboard))}
  SESSION_WORDS = /\b(cookies|session|reset_session|flash|notice|alert|protect_from_forgery|authenticity_token|form_authenticity_token|verify_authenticity_token|csrf_meta_tags|csrf_token|form_with|form_for|form_tag|button_to)\b/
  UPLOAD_WORDS = /\b(UploadedFile|multipart|file_field|attach|attached|attachments?|upload|uploads|Storage)\b/
  TEMPLATE_DISPATCH = /def rusp_(view|partial|layout)\?\(name\)\n    case/

  def self.request_layers_used(src)
    all = %w[templates sessions uploads]
    files = program_files(src)
    return all if files.empty?
    lib = File.join(RUSP_HOME, "lib/rusp") + "/"
    used = []
    %w[templates sessions uploads].each { |l| used << l if ENV["RUSP_#{l.upcase}"] == "1" }
    files.each do |f|
      next if f.include?("/spinel") && (f.include?("/builtins/") || f.include?("/packages/"))
      next if f == File.join(RUSP_HOME, "lib/rusp.rb") # (requires every core part by name)
      if f.start_with?(lib)
        rel = f[lib.length..].sub(/\.rb\z/, "")
        next if LAYER_CORE.include?(rel)
        next if f.match?(LAYER_QUIET)
        return all # a framework part with pages or a session of its own
      end
      return all unless File.file?(f)
      text = File.read(f)
      used << "templates" if text.match?(TEMPLATE_DISPATCH)
      code = text.split("\n").reject { |l| l.lstrip.start_with?("#") }.join("\n")
      used << "sessions" if code.match?(SESSION_WORDS)
      used << "uploads" if code.match?(UPLOAD_WORDS)
    end
    # (templates: the app's views in app/views, compiled into the dispatch)
    used << "templates" unless Dir.glob("app/views/**/*.*").empty?
    used.uniq
  end

  # Does the program use a part rusp build can leave out? Yes when
  # RUSP_<name>=1 at build time, when one of `dirs` has Ruby files, when a
  # file the program loads names one of `words` (comment lines left out;
  # the framework's core, which defines them, is not read; any other part
  # of the framework is, so a part that uses one keeps it), and when in
  # doubt.
  PART_CORE = LAYER_CORE + %w[support/request_log cable/sockets server/coroutine server/lean_master view/live_diff]
  LIVE_PART_WORDS = /\bLive(Component|View|Upload)?\b|\bRusp::JS\b|\bJS\.[a-z]|\blive_(redirect|patch|navigate|session|title)\b|(\A|[\s;{])live\s*\(?\s*["']/
  TURBO_WORDS = /turbo_stream|\bTurbo\b|\bBroadcasts\b|\bbroadcast_\w+_to\b|turbo_frame/
  REDIRECT_ROUTE = /\bredirect\s*\(?\s*["'%]/
  REQUEST_LOG_WORDS = /\blog_requests\b|\bRusp\.subscribe\b|\bNotifications\b|\bRequestLog\b/

  def self.part_used?(src, name, words, dirs = [])
    return true if ENV["RUSP_#{name}"] == "1"
    return true if dirs.any? { |d| !ruby_files(d).empty? }
    @part_files ||= {}
    files = (@part_files[src] ||= program_files(src))
    return true if files.empty?
    lib = File.join(RUSP_HOME, "lib/rusp") + "/"
    files.each do |f|
      next if f.include?("/spinel") && (f.include?("/builtins/") || f.include?("/packages/"))
      next if f == File.join(RUSP_HOME, "lib/rusp.rb")
      next if f.start_with?(lib) && PART_CORE.include?(f[lib.length..].sub(/\.rb\z/, ""))
      return true unless File.file?(f)
      File.read(f).each_line do |line|
        next if line.lstrip.start_with?("#")
        return true if line.match?(words)
      end
    end
    false
  end

  # config.log_requests = true in what a production server reads (its
  # environment's settings, the application's, an initializer): the
  # multi-line request log is compiled in.
  def self.request_log_configured?
    (%w[config/environments/production.rb config/application.rb config/app.rb] + Dir.glob("config/initializers/**/*.rb")).select { |f| File.file?(f) }.any? { |f| File.read(f).each_line.any? { |l| !l.lstrip.start_with?("#") && l.match?(/\blog_requests\s*=\s*true/) } }
  end

  def self.supervision_tree_used?(src)
    return true if ENV["RUSP_SUPERVISION_TREE"] == "1"
    files = program_files(src)
    return true if files.empty?
    lib = File.join(RUSP_HOME, "lib") + "/"
    integrations = File.join(lib, "rusp/integrations") + "/"
    files.each do |f|
      next if f.start_with?(lib) && !f.start_with?(integrations) # (the framework names the tree in its own messages)
      return true unless File.file?(f)
      File.read(f).split("\n").each do |line|
        next if line.lstrip.start_with?("#")
        return true if line.match?(SUPERVISION_TREE_CALL)
      end
    end
    false
  end

  # A config line making the database read-only (build: the tasks binary).
  READONLY_DB_LINE = /^[ \t]*Rusp::DB\.readonly[ \t]*=[ \t]*true[ \t]*(#.*)?$/

  # Does the app's own Ruby (app/, config/, lib/, db/) match `re`?
  def self.app_source_match?(re)
    without_admin_files(Dir.glob("{app,config,lib,db}/**/*.rb")).each do |f|
      next if base_only_file?(f)
      src = src_read(f)
      src = src.gsub(/^[ \t]*mount[ \t]+[A-Z][\w:]*[ \t]*(=>|,)[^\n]*/, "") if f == "config/routes.rb" # (a tool's mount line: cli/modules.rb)
      return true if src.match?(re)
    end
    false
  end

  # app/jobs/application_job.rb or app/mailers/application_mailer.rb as
  # `rusp new` writes them (the class line, `default from:`, `layout`, and
  # nothing else): not a use of the job queue or the mailer, and left out
  # of a build that has neither, so an app that never enqueues or mails
  # links neither.
  #: (String) -> bool
  def self.base_only_file?(f)
    return false unless File.basename(f).match?(/\Aapplication_(job|mailer)\.rb\z/) && File.file?(f)
    File.read(f).lines.map(&:strip).reject { |l| l.empty? || l.start_with?("#") }.all? do |l|
      l.match?(/\A(class Application(Job|Mailer) < [\w:]+|end|default from: ["'][^"']*["']|layout ["']mailer["'])\z/)
    end
  end

  # The mailer: app/mailers or app/mailboxes, or a mention of one.
  # RUSP_MAILER=1 forces it in.
  def self.mailer_used?
    return true if ENV["RUSP_MAILER"] == "1"
    return true unless ruby_files("app/mailers").reject { |f| base_only_file?(f) }.empty? && ruby_files("app/mailboxes").empty?
    app_source_match?(/Mailer\b|Mailbox|deliver_(later|now)|Rusp::Mail/)
  end

  # The job queue: jobs, a schedule, the mailer (deliver_later), or a
  # mention of one. RUSP_JOBS=1 forces it in.
  def self.jobs_used?
    return true if ENV["RUSP_JOBS"] == "1"
    return true if mailer_used? || !ruby_files("app/jobs").reject { |f| base_only_file?(f) }.empty? || File.exist?("config/schedule.rb")
    app_source_match?(/perform_(later|now)|ApplicationJob|Rusp::Job|Jobs\.|_later\b|enqueue/)
  end

  # The Array methods a relation hands to its records (lib/rusp/record/relation_records.rb).
  RELATION_RECORD_METHODS = %w[slice join intersect? sample shuffle reverse compact rotate index rindex split
                               in_groups_of in_groups to_sentence to_fs to_formatted_s to_xml member? index_by].freeze
  # Calls that answer a relation (a receiver ending in one is one).
  RELATION_QUERY_CALLS = %w[all where not order reorder limit offset includes preload eager_load joins left_joins
                            left_outer_joins select reselect distinct group regroup having none unscoped unscope
                            rewhere merge or and excluding without page per readonly lock strict_loading annotate
                            in_order_of from extending references create_with only invert_where recent].freeze

  # Does the app call one of the relation's Array methods (posts[0],
  # posts.join, posts + others, ...) on something that is a relation: a
  # query chain (Post.where(...).order(:id)[0]), a scope or a has_many
  # (post.comments.join), or a variable or @ivar assigned one (@posts =
  # Post.all, then @posts[0] in a view)? RUSP_RELATION_RECORDS=1 says yes,
  # =0 no. `rusp console` has them either way.
  def self.relation_records_used?
    v = ENV["RUSP_RELATION_RECORDS"].to_s
    return v == "1" unless v.empty?
    srcs = Dir.glob("{app,config,lib,db}/**/*.{rb,erb}").reject { |f| base_only_file?(f) }.map { |f| src_read(f).scrub }
    words = RELATION_QUERY_CALLS.dup
    Dir.glob("app/models/**/*.rb").each do |f|
      File.read(f, encoding: "UTF-8").scrub.scan(/^\s*(?:has_many|has_and_belongs_to_many|scope)\s+:(\w+)/) { |x| words << x[0].to_s }
    end
    chain = /(?:[A-Z][\w:]*|@{0,2}[a-z_]\w*)(?:\.\w+[!?]?(?:\((?:[^()]|\([^()]*\))*\))?)*/
    relation = lambda do |recv, vars|
      last = recv[/\.(\w+[!?]?)(?:\((?:[^()]|\([^()]*\))*\))?\z/, 1].to_s
      words.include?(last) || vars.include?(recv)
    end
    vars = []
    srcs.each do |src|
      src.scan(/(@{0,2}[a-z_]\w*)\s*\|{0,2}=(?!=|~)\s*(#{chain})\s*(?:#.*)?$/) do |x|
        vars << x[0].to_s if relation.call(x[1].to_s, vars)
      end
    end
    names = RELATION_RECORD_METHODS.map { |n| Regexp.escape(n) }.join("|")
    use = /(#{chain})(?:\[|\.(?:#{names})(?![\w?!])|\s+[-+&|]\s+)/
    srcs.any? { |src| src.scan(use).any? { |x| relation.call(x[0].to_s, vars) } }
  end

  # The files a program loads (spinel --dump-load-graph); [] if unknown.
  # Asked once per source as it stands: a build's detections (WebSockets,
  # FTS5, parking, the parts) each ask for the same file, and every ask ran
  # Spinel's front end again.
  def self.program_files(src)
    @program_files ||= {}
    st = File.exist?(src) ? File.stat(src) : nil
    key = [src, st ? st.mtime.to_f : 0.0, st ? st.size : -1]
    hit = @program_files[src]
    return hit[1] if hit && hit[0] == key
    out = capture([spinel_bin, src, "--dump-load-graph"] + gems_include_roots)
    files = out.scan(/^file \d+ (.+)$/).flatten
    @program_files[src] = [key, files]
    files
  end

  # Does the app use SQLite's FTS5: a `searchable` model, or an fts5 table
  # named anywhere in its own sources or db/? When in doubt: yes.
  def self.fts_used?(src)
    return true if ENV["RUSP_FTS5"] == "1"
    files = program_files(src)
    return true if files.empty?
    lib = File.join(RUSP_HOME, "lib") + "/"
    mine = files.reject { |f| f.start_with?(lib) } + Dir.glob("db/**/*").select { |f| File.file?(f) }
    mine.each do |f|
      return true unless File.file?(f)
      t = File.binread(f)
      return true if t.include?("searchable") || t.include?("fts5") || t.include?("FTS5")
    end
    false
  end

  # Where Rusp's compiled SQLite lives: build/sqlite of a clone, or
  # ~/.cache/rusp/<version>/sqlite for the gem (never inside the gem).
  def self.sqlite_dir
    File.join(RUSP_CACHE_DIR, "sqlite")
  end

  # vendor/sqlite/build.sh into sqlite_dir: "" for the static archive,
  # "shared" for the shared library, "nofts"; "stub" and "stub shared" for
  # Rusp's stand-in (vendor/sqlite/stub.c). The real SQLite is downloaded
  # first when the gem has a prebuilt one for this machine (cli/toolchain.rb).
  def self.build_sqlite(arg)
    ENV["RUSP_SQLITE_DIR"] = sqlite_dir
    script = File.join(RUSP_HOME, "vendor/sqlite/build.sh")
    unless arg.start_with?("stub")
      return false unless need_sqlite("the app's database is SQLite")
    end
    # The script checks its output by a checksum of the 9 MB amalgamation
    # (~90 ms, on every db: task and server start): what it found the last
    # time is kept, keyed by the files' sizes and times.
    quick = sqlite_quick_stamp(arg, script)
    mark = File.join(sqlite_dir, "checked." + (arg.empty? ? "static" : arg.tr(" ", "_")))
    return true if !quick.empty? && File.exist?(mark) && File.read(mark) == quick
    # The gem compiles nothing outside `rusp check --fix` (cli/toolchain.rb):
    # a library still missing stops the command (a clone compiles it here).
    if quick.empty? && !$rusp_toolchain_fixing && toolchain
      toolchain_missing!(arg.start_with?("stub") ? "SQLite's stand-in (vendor/sqlite/stub.c, for an app on PostgreSQL or MySQL)" : "SQLite")
    end
    ok = arg.empty? ? system("sh", script) : system("sh", script, *arg.split(" "))
    if ok
      quick = sqlite_quick_stamp(arg, script)
      File.write(mark, quick) unless quick.empty?
    end
    ok ? true : false
  end

  # The sizes and times of what vendor/sqlite/build.sh `arg` reads and
  # writes, and the compiler it would use; "" while an output is missing.
  #: (String, String) -> String
  def self.sqlite_quick_stamp(arg, script)
    dir = sqlite_dir
    stub = arg.start_with?("stub")
    src = File.join(RUSP_HOME, stub ? "vendor/sqlite/stub.c" : "vendor/sqlite/sqlite3.c")
    out = stub ? File.join(dir, "stub") : (arg.include?("nofts") ? File.join(dir, "nofts") : dir)
    outs = if arg.include?("shared")
             %w[librusp_sqlite3.dylib librusp_sqlite3.so librusp_sqlite3.dll].map { |n| File.join(out, n) }.select { |f| File.exist?(f) } + [File.join(out, "stamp.shared")]
           else
             [File.join(out, "librusp_sqlite3.a"), File.join(out, "librusp_sqlite3.a.stamp")]
           end
    s = +"#{ENV["CC"]}\n"
    ([script, src] + outs).each do |f|
      next if f == src && !File.exist?(f) # (the gem's prebuilt SQLite: no amalgamation)
      return "" unless File.exist?(f)
      s << f << " " << File.size(f).to_s << " " << File.mtime(f).to_f.to_s << "\n"
    end
    s
  end

  # librusp_sqlite3.a in sqlite_dir, compiled from the vendored
  # amalgamation the first time (vendor/sqlite/build.sh; ~15 s); without
  # FTS5 (sqlite_dir/nofts, ~195 KB less code) when the app does not use it.
  # An app whose databases are all PostgreSQL or MySQL links Rusp's
  # stand-in instead (sqlite_dir/stub): no SQLite compiled or downloaded.
  def self.sqlite_archive(fts = true)
    unless app_uses_sqlite?
      return File.join(sqlite_dir, "stub/librusp_sqlite3.a") if build_sqlite("stub")
      error_msg "could not compile vendor/sqlite/stub.c (see the error above)"
      return ""
    end
    unless build_sqlite(fts ? "" : "nofts")
      error_msg "could not compile vendor/sqlite (see the error above)"
      return ""
    end
    File.join(sqlite_dir, fts ? "librusp_sqlite3.a" : "nofts/librusp_sqlite3.a")
  end

  # How to get Spinel at the revision Rusp is verified with.
  def self.spinel_install_steps
    rev = pinned_spinel[0, 12]
    "  Install Spinel (needs git, make and a C compiler):\n" \
      "    git clone #{pinned_spinel_repo} ~/spinel\n" \
      "    cd ~/spinel && git checkout #{rev.empty? ? "master" : rev} && make deps && make\n" \
      "  then point Rusp to it: export SPINEL=~/spinel/spinel"
  end

  # ---- rusp test ------------------------------------------------------------------

  def self.test_files
    files = Dir.glob("test/**/*_test.rb").sort
    # the tests beside each other app folder (packs/blog/test)
    ints = integration_app_roots # (an integration's tests are its own, not the app's)
    app_roots.each do |r|
      next if r == "app" || ints.include?(r)
      Dir.glob(File.join(File.dirname(r), "test/**/*_test.rb")).sort.each { |f| files << f unless f.include?("/test/fixtures/") }
    end
    files.reject { |f| f.start_with?("test/fixtures/") }
  end

  # Writes tmp/rusp/test_main.rb, which Fluxpinel runs: the app (as `rusp
  # build` would load it, but without Rusp.run), Rusp's test support, the
  # copied test sources and the generated list of tests.
  def self.build_tests(app_manifest, uses_db)
    lib = File.join(RUSP_HOME, "lib")
    root = Dir.pwd
    files = test_files
    mkdir_p("#{gen_dir}/test")
    m = +"# Generated by `rusp test`. Do not edit.\n"
    m << "ENV[\"RUSP_ENV\"] = \"test\"\nENV[\"RUSP_MAIL_DELIVERY\"] = \"test\"\n"
    # (password digests at bcrypt's minimum cost in tests: fast, and no test checks the cost)
    m << "ENV[\"RUSP_BCRYPT_COST\"] = \"4\" if ENV[\"RUSP_BCRYPT_COST\"].to_s.empty?\n"
    m << app_manifest.sub("# Generated by `rusp build`. Do not edit.\n", "")
    m << "require_relative #{File.join(lib, "rusp/testing/test_case").dump}\n"
    m << "require_relative #{File.join(lib, "rusp/testing/db").dump}\n" if uses_db
    tests = []
    helper = "test/test_helper.rb"
    sources = files.dup
    sources.unshift("test/application_system_test_case.rb") if File.exist?("test/application_system_test_case.rb")
    sources.unshift(helper) if File.exist?(helper)
    # the helpers' own files (test/test_helpers/*.rb, test/support/*.rb),
    # copied beside the helper for its require_relative lines
    Dir.glob("test/**/*.rb").sort.each do |f|
      next if f.end_with?("_test.rb") || f.start_with?("test/fixtures/") || sources.include?(f) || !File.file?(f)
      mkdir_p(File.dirname("#{gen_dir}/" + f))
      File.write("#{gen_dir}/" + f, rewrite_test_source(File.read(f), f, []))
    end
    sources.each do |f|
      copy = "#{gen_dir}/" + f
      mkdir_p(File.dirname(copy))
      src = rewrite_test_source(File.read(f), f, tests)
      File.write(copy, src)
      m << "require_relative #{File.join(root, copy).dump}\n"
    end
    fixtures = compile_fixtures(uses_db)
    m << "require_relative #{File.join(root, "#{gen_dir}/test_fixtures").dump}\n" if uses_db
    File.write("#{gen_dir}/test_routes.rb", test_route_helpers(sources))
    m << "require_relative #{File.join(root, "#{gen_dir}/test_routes").dump}\n"
    m << compile_factories if uses_db # test/factories.rb (cli/features.rb)
    s = +"# Generated by `rusp test` from the def test_ lines of test/. Do not edit.\n"
    s << "module RuspTestSuite\n"
    s << "  def self.before_each\n"
    s << "    Rusp::TestDB.reset\n    RuspFixtures.load\n" if uses_db
    s << "    nil\n  end\n\n"
    tests.each_with_index do |t, i|
      cls, meth, file, line = t
      s << "  def self.t#{i}(r) # #{cls}##{meth}\n"
      s << "    return unless r.selected?(#{cls.dump}, #{meth.dump}, #{file.dump}, #{line})\n"
      s << "    before_each\n"
      s << "    t = #{cls}.new\n"
      s << "    r.run(t, #{cls.dump}, #{meth.dump}, #{(file + ":" + line.to_s).dump}) { t.#{meth} }\n"
      s << "  end\n\n"
    end
    # in the order of the run's seed (--seed N), as Minitest runs them
    s << "  def self.run_one(r, i)\n    case i\n"
    tests.each_index { |i| s << "    when #{i} then t#{i}(r)\n" }
    s << "    end\n    nil\n  end\n\n"
    s << "  def self.run_all(r)\n    r.run_order(#{tests.size}).each { |i| run_one(r, i) }\n    nil\n  end\nend\n\n"
    s << "Rusp::APP.boot!\n"
    s << "Rusp::TestDB.prepare\n" if uses_db
    s << "rusp_runner = Rusp::TestRunner.new(ARGV)\n"
    s << "puts \"Running #{tests.size} tests from #{files.size} files#{fixtures > 0 ? ", #{fixtures} fixture sets" : ""}\"\n"
    s << "RuspTestSuite.run_all(rusp_runner)\n"
    s << "exit(rusp_runner.finish)\n"
    File.write("#{gen_dir}/test_suite.rb", s)
    m << "require_relative #{File.join(root, "#{gen_dir}/test_suite").dump}\n"
    File.write("#{gen_dir}/test_main.rb", m)
    "#{gen_dir}/test_main.rb"
  end

  # The *_path / *_url helpers the test sources call (posts_url,
  # edit_post_path(@post)), as methods of the tests: the route's path, and
  # for _url on the host integration tests use (www.example.com).
  #: (Array[String]) -> String
  def self.test_route_helpers(sources)
    defined = { "" => true } # (helpers the tests or Rusp's test support define themselves)
    (Dir.glob(File.join(RUSP_HOME, "lib/rusp/testing/*.rb")) + sources).each do |f|
      File.read(f).scan(/\bdef\s+(?:self\.)?(\w+)/).each { |x| defined[x[0].to_s] = true }
    end
    names = [""].first(0)
    sources.each do |f|
      File.read(f).scan(/(?<![\w.@$:])([a-z][a-z0-9_]*_(?:path|url))\b(?![?!=]|:[^:]|\s*=[^=~>])/).each do |x|
        n = x[0].to_s
        names << n unless names.include?(n) || defined.key?(n)
      end
    end
    code = +"# Generated by `rusp test` from the route helpers test/ calls. Do not edit.\nclass Rusp::TestCase\n"
    names.sort.each do |n|
      route = n.sub(/_(path|url)\z/, "")
      host = n.end_with?("_url") ? "http://www.example.com" : ""
      code << "  def #{n}(*args)\n    #{host.dump} + Rusp.named_route_path(#{route.dump}, args)\n  end\n\n"
    end
    code << "end\n"
    code
  end

  ASSERT_CALL = /\A\s*(\w+\s*=\s*)?(assert\w*|refute\w*|flunk|follow_redirect!|get|post|put|patch|delete|head|perform_enqueued_jobs)[\s(!]/

  # The arguments of a call, split at its top-level commas.
  #: (String) -> Array[String]
  def self.split_call_args(s)
    out = [""].first(0)
    cur = +""
    depth = 0
    quote = ""
    s.each_char do |c|
      if !quote.empty?
        quote = "" if c == quote
      elsif c == "\"" || c == "'"
        quote = c
      elsif "([{".include?(c)
        depth += 1
      elsif ")]}".include?(c)
        depth -= 1
      elsif c == "," && depth == 0
        out << cur.strip
        cur = +""
        next
      end
      cur << c
    end
    out << cur.strip unless cur.strip.empty?
    out
  end

  # Minitest and app-level assertions that name code by String or Symbol, as the
  # call itself (Spinel has no eval and calls methods by name only at
  # compile time):
  #   assert_difference("Note.count", -1) do       -> assert_difference(-> { Note.count }, -1) do
  #   assert_difference ["A.count", "B.count"] do  -> assert_differences(-> { [A.count, B.count] }) do
  #   assert_changes "post.title", to: "x" do      -> assert_changes(-> { post.title }, to: "x") do
  #   assert_operator a, :>, b                      -> assert_operated((a) > (b), a, ">", b)
  #   assert_predicate x, :empty?                   -> assert_predicate(x, (x).empty?)
  #   assert_respond_to x, :save                    -> assert_responds(x, (x).respond_to?(:save), "save")
  #: (String) -> String
  def self.rewrite_minitest_line(line)
    if (m = line.match(/\A(.*?\b)(assert_no_difference|assert_difference|assert_changes|assert_no_changes)(\s*\(\s*|\s+)(["'])((?:(?!\4).)*)\4(.*)\z/))
      paren = m[3].to_s.include?("(")
      rest = m[6].to_s
      if paren
        line = "#{m[1]}#{m[2]}(-> { #{m[5]} }#{rest}"
      else
        args, blk = rest.match(/\A(.*?)(\s+do\s*(\|[^|]*\|)?\s*|\s*\{.*)?\z/).to_a.values_at(1, 2)
        line = "#{m[1]}#{m[2]}(-> { #{m[5]} }#{args})#{blk}"
      end
    elsif (m = line.match(/\A(.*?\b)(assert_no_difference|assert_difference)(\s*\(\s*|\s+)\[([^\]]*)\](.*)\z/))
      exprs = split_call_args(m[4].to_s)
      if !exprs.empty? && exprs.all? { |e| e.match?(/\A(["']).*\1\z/) }
        list = exprs.map { |e| e[1..-2].to_s }.join(", ")
        name = m[2].to_s == "assert_difference" ? "assert_differences" : "assert_no_difference"
        rest = m[5].to_s
        if m[3].to_s.include?("(")
          line = "#{m[1]}#{name}(-> { [#{list}] }#{rest}"
        else
          args, blk = rest.match(/\A(.*?)(\s+do\s*(\|[^|]*\|)?\s*|\s*\{.*)?\z/).to_a.values_at(1, 2)
          line = "#{m[1]}#{name}(-> { [#{list}] }#{args})#{blk}"
        end
      end
    end
    if (m = line.match(/\A(\s*(?:\$rusp_at = "[^"]*"; )?)(assert|refute)_(operator|predicate|respond_to)(\s*\(\s*|\s+)(.*?)(\)?)\s*\z/))
      args = split_call_args(m[4].to_s.include?("(") && m[6].to_s == ")" ? m[5].to_s : (m[5].to_s + m[6].to_s))
      kind = m[3].to_s
      ar = m[2].to_s
      if kind == "operator" && args.size >= 3 && args[1].to_s.match?(/\A:\S+\z/)
        op = args[1].to_s.delete_prefix(":")
        msg = args.size > 3 ? ", " + args[3..].to_a.join(", ") : ""
        line = "#{m[1]}#{ar}_operated((#{args[0]}) #{op} (#{args[2]}), #{args[0]}, #{op.dump}, #{args[2]}#{msg})"
      elsif kind == "predicate" && args.size >= 2 && args[1].to_s.match?(/\A:\w+[?!]?\z/)
        msg = args.size > 2 ? ", " + args[2..].to_a.join(", ") : ""
        line = "#{m[1]}#{ar}_predicate(#{args[0]}, (#{args[0]}).#{args[1].to_s.delete_prefix(":")}#{msg})"
      elsif kind == "respond_to" && args.size >= 2 && args[1].to_s.match?(/\A:\w+[?!=]?\z/)
        msg = args.size > 2 ? ", " + args[2..].to_a.join(", ") : ""
        nm = args[1].to_s.delete_prefix(":")
        line = "#{m[1]}#{ar}_responds(#{args[0]}, (#{args[0]}).respond_to?(:#{nm}), #{nm.dump}#{msg})"
      end
    end
    line
  end

  # The copy of a test file that gets compiled. Line numbers are kept:
  # - `require "test_helper"` lines are blanked (the manifest loads it);
  # - `test "does a thing" do` becomes `def test_does_a_thing`;
  # - assertion lines are prefixed with `$rusp_at = "file:line";`, so a
  #   failure reports where it happened (a compiled backtrace names only
  #   the raising frame);
  # - each `def test_*` of a class is recorded in `tests`.
  def self.rewrite_test_source(src, file, tests)
    out = +""
    cls = ""
    prev = ""
    heredoc = ""
    seen = {}
    lineno = 0
    # setup/teardown blocks (and, in a file that has them, setup/teardown
    # methods) become methods rusp_setup_N / rusp_teardown_N; the class's
    # closing `end` line gets the setup and teardown that call them in
    # order (on the same line: line numbers are kept)
    hooks_file = src.match?(/^\s*(setup|teardown)\b\s*(do\b|\{|:)/)
    hook_n = 0
    stack = [["", "", "", ""]].first(0) # [class, its indentation, setups, teardowns] (names, ";"-joined)
    src.each_line do |raw|
      lineno += 1
      line = raw.chomp
      unless heredoc.empty?
        heredoc = "" if line.strip == heredoc
        out << line << "\n"
        next
      end
      if (h = line.match(/<<[~-]?(['"]?)([A-Z_]\w*)\1/))
        heredoc = h[2].to_s
      end
      if line.match?(/\A\s*require(_relative)?\s+["'](\.\/|\.\.\/)?(test_helper|application_system_test_case|rusp\/test|minitest\/autorun|minitest\/pride|rails\/test_help|config\/environment)["']\s*\z/) ||
         line.match?(/\A\s*parallelize(_setup|_teardown)?\b/)
        out << "\n" # (the manifest loads the helpers; one process runs the tests)
        prev = ""
        next
      end
      # ActiveSupport.on_load(:action_dispatch_integration_test) do ... end
      # (a test helper's hook, as an authentication generator writes
      # it): its body goes into the test class it names
      if (ol = line.match(/\A(\s*)ActiveSupport\.on_load\s*\(?\s*:(action_dispatch_integration_test|active_support_test_case|action_dispatch_system_test_case)\s*\)?\s+do\s*\z/))
        base = { "action_dispatch_integration_test" => "Rusp::IntegrationTest", "active_support_test_case" => "Rusp::TestCase",
                 "action_dispatch_system_test_case" => "Rusp::SystemTest" }[ol[2].to_s]
        line = "#{ol[1]}class #{base}"
      end
      # cookies[:session_id]: the test's jar is keyed by name
      line = line.gsub(/\bcookies\[:(\w+)\]/) { "cookies[#{$1.to_s.dump}]" } if line.include?("cookies[:")
      if (t = line.match(/\A(\s*)test\s*\(?\s*["'](.+)["']\s*\)?\s+do\s*(\|\s*\|)?\s*\z/))
        name = "test_" + t[2].to_s.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")
        line = t[1].to_s + "def " + name
      end
      if (c = line.match(/\A(\s*)class\s+([A-Z][\w:]*)\s*(<\s*[\w:]+)?/))
        cls = c[2].to_s
        stack << [cls, c[1].to_s, "", ""] unless line.match?(/\bend\s*\z/)
      end
      if hooks_file && !stack.empty?
        top = stack[-1]
        if (h = line.match(/\A(\s*)(setup|teardown)\s+do\s*(\|\s*\|)?\s*\z/)) ||
           (h = line.match(/\A(\s*)def\s+(setup|teardown)\s*(\(\s*\))?\s*\z/))
          hook_n += 1
          meth = "rusp_#{h[2]}_#{hook_n}"
          top[h[2] == "setup" ? 2 : 3] = (top[h[2] == "setup" ? 2 : 3].to_s + ";" + meth).delete_prefix(";")
          line = h[1].to_s + "def " + meth
        elsif (h = line.match(/\A(\s*)(setup|teardown)\s*\{(.*)\}\s*\z/))
          hook_n += 1
          meth = "rusp_#{h[2]}_#{hook_n}"
          top[h[2] == "setup" ? 2 : 3] = (top[h[2] == "setup" ? 2 : 3].to_s + ";" + meth).delete_prefix(";")
          line = h[1].to_s + "def #{meth}; #{h[3].to_s.strip}; end"
        elsif (h = line.match(/\A(\s*)(setup|teardown)\s+((:\w+[?!]?\s*,?\s*)+)\z/))
          names = h[3].to_s.scan(/:(\w+[?!]?)/).flatten.join(";")
          top[h[2] == "setup" ? 2 : 3] = (top[h[2] == "setup" ? 2 : 3].to_s + ";" + names).delete_prefix(";")
          line = ""
        elsif line.strip == "end" && line[/\A\s*/].to_s == top[1].to_s
          stack.pop
          su = top[2].to_s.split(";")
          td = top[3].to_s.split(";")
          gen = +""
          gen << "def setup; super; #{su.join("; ")}; end; " unless su.empty?
          gen << "def teardown; #{td.join("; ")}; super; end; " unless td.empty?
          line = top[1].to_s + "  public; " + gen + "end" unless gen.empty? # (public: after a `private` section)
        end
      elsif !stack.empty? && line.strip == "end" && line[/\A\s*/].to_s == stack[-1][1].to_s
        stack.pop
      end
      line = rewrite_minitest_line(line)
      if (d = line.match(/\A\s*def\s+(test_\w+[?!]?)\s*(\(\s*\))?\s*\z/))
        key = cls + "#" + d[1].to_s
        if cls.empty?
          warn_msg "#{file}:#{lineno}: #{d[1]} is outside a class; skipped"
        elsif seen.key?(key)
          warn_msg "#{file}:#{lineno}: #{key} is defined twice; the last one runs"
        else
          seen[key] = true
          tests << [cls, d[1].to_s, file, lineno]
        end
      end
      line = rewrite_factory_calls(line) # create(:user) -> create_user (cli/features.rb)
      cont = prev.rstrip.match?(/(,|\\|\(|\[|\{|\||&&|\|\||\+|-|\*|=|\bdo|\bthen|\band|\bor)\z/) && !prev.rstrip.end_with?("end")
      if !cont && line.match?(ASSERT_CALL)
        indent = line[/\A\s*/].to_s
        line = indent + "$rusp_at = #{(file + ":" + lineno.to_s).dump}; " + line.lstrip
      end
      out << line << "\n"
      prev = line unless line.strip.empty? || line.strip.start_with?("#")
    end
    out
  end

  # test/fixtures/<table>.yml -> tmp/rusp/test_fixtures.rb: inserts for every
  # row (run before each test) and a reader per table (`notes(:first)`).
  # Rows get ids 1, 2, ... in file order; `post: first` sets post_id to the
  # id of label `first` in posts.yml. The YAML is the common subset:
  #   label:
  #     column: value
  # with ERB run over the file: a `<% code %>` line and
  # `<%= expr %>` in a value (`password_digest: <%= BCrypt::Password.create("password") %>`)
  # are Ruby of the test program, run once, the first time the fixtures load.
  def self.compile_fixtures(uses_db)
    return 0 unless uses_db
    sets = {}
    erb = {}
    Dir.glob("test/fixtures/*.yml").sort.each do |f|
      stmts = []
      sets[File.basename(f, ".yml")] = parse_fixture_yaml(File.read(f), f, stmts)
      erb[File.basename(f, ".yml")] = stmts
    end
    code = +"# Generated by `rusp test` from test/fixtures. Do not edit.\n$rusp_fixture_erb = [\"\"].first(0)\n\nmodule RuspFixtures\n"
    # each file's ERB, in its order: statements, and the values pushed onto $rusp_fixture_erb
    n = 0
    offset = {}
    erb.each do |table, stmts|
      offset[table] = n
      next if stmts.empty?
      code << "  def self.erb_#{table}\n"
      stmts.each do |st|
        if st[0] == :code
          code << "    #{st[1]}\n"
        else
          code << "    $rusp_fixture_erb << (#{st[1]}).to_s\n"
          n += 1
        end
      end
      code << "    nil\n  end\n\n"
    end
    code << "  def self.load\n"
    unless n.zero?
      code << "    if $rusp_fixture_erb.empty?\n"
      erb.each { |table, stmts| code << "      erb_#{table}\n" unless stmts.empty? }
      code << "    end\n"
    end
    code << "    Rusp::TestDB.referential_integrity(false)\n" unless sets.empty?
    readers = +""
    sets.each do |table, rows|
      rows.each_with_index do |row, i|
        label, pairs = row
        cols = []
        vals = []
        pairs.each do |kv|
          k, v = kv
          ref = v.is_a?(String) ? sets[pluralize(k)] : nil
          idx = ref ? ref.index { |r| r[0] == v } : nil
          if idx && !k.end_with?("_id")
            cols << k + "_id"
            vals << (idx + 1).to_s.dump
          elsif idx.nil? && v.is_a?(String) && !k.end_with?("_id") && fixture_belongs_to?(table, k) && v.match?(/\A\w+\z/)
            # belongs_to by a label of a set there is no file for: the id
            # the label's fixed id (ActiveRecord::FixtureSet.identify)
            cols << k + "_id"
            vals << (fixture_crc32(v) % (2**30 - 1)).to_s.dump
          else
            cols << k
            vals << (v.is_a?(String) ? v.dump : fixture_erb_value(v, offset[table].to_i))
          end
        end
        code << "    Rusp::TestDB.insert(#{table.dump}, #{label.dump}, #{i + 1}, #{cols.inspect}, [#{vals.join(", ")}])\n"
      end
      model = camelize(singularize(table))
      if File.exist?("app/models/#{singularize(table)}.rb")
        readers << "  def #{table}(label)\n    #{model}.find(Rusp::TestDB.fixture_id(#{table.dump}, label.to_s))\n  end\n\n"
      end
    end
    code << "    Rusp::TestDB.referential_integrity(true)\n" unless sets.empty?
    code << "    Rusp::TestDB.sync_ids(#{sets.keys.inspect})\n" unless sets.empty?
    code << "    nil\n  end\nend\n\nclass Rusp::TestCase\n" << readers << "end\n"
    File.write("#{gen_dir}/test_fixtures.rb", code)
    sets.size
  end

  # A value with ERB in it: its parts, the text as it is and each
  # `<%= expr %>` as the $rusp_fixture_erb entry it was pushed to.
  #: (Array[untyped], Integer) -> String
  def self.fixture_erb_value(v, offset)
    parts = v[1].map { |p| p.is_a?(Integer) ? "$rusp_fixture_erb[#{p + offset}]" : p.dump }
    parts.empty? ? "\"\"" : parts.join(" + ")
  end

  # CRC-32 (IEEE), the hash fixture ids are made from.
  #: (String) -> Integer
  def self.fixture_crc32(s)
    c = 0xFFFFFFFF
    s.each_byte do |b|
      c ^= b
      8.times { c = (c & 1) == 1 ? (c >> 1) ^ 0xEDB88320 : c >> 1 }
    end
    c ^ 0xFFFFFFFF
  end

  # Does the model of a fixture table say `belongs_to :name`?
  #: (String, String) -> bool
  def self.fixture_belongs_to?(table, name)
    f = "app/models/#{singularize(table)}.rb"
    File.file?(f) && File.read(f).match?(/^\s*belongs_to\s+:#{Regexp.escape(name)}\b/)
  end

  def self.parse_fixture_yaml(src, file, stmts = [])
    rows = []
    src.each_line.with_index do |raw, i|
      line = raw.chomp
      next if line.strip.empty? || line.strip.start_with?("#") || line.strip == "---"
      if (m = line.match(/\A\s*<%(?![=#])-?(.*?)-?%>\s*\z/))
        stmts << [:code, m[1].to_s.strip] # <% password_digest = BCrypt::Password.create("password") %>
      elsif line.match?(/\A\s*<%#.*%>\s*\z/)
        next
      elsif (m = line.match(/\A([A-Za-z_][\w-]*):\s*\z/))
        rows << [m[1].to_s, []]
      elsif (m = line.match(/\A\s+([A-Za-z_]\w*):\s*(.*)\z/))
        die("#{file}:#{i + 1}: a column before any fixture label") if rows.empty?
        v = fixture_value(m[2].to_s.strip)
        if v.include?("<%=")
          # text and <%= expr %> parts; each expr is pushed once, in file order
          parts = []
          v.split(/(<%=-?.*?-?%>)/).each do |seg|
            next if seg.empty?
            if (e = seg.match(/\A<%=-?(.*?)-?%>\z/))
              stmts << [:value, e[1].to_s.strip]
              parts << (stmts.count { |st| st[0] == :value } - 1)
            else
              parts << seg
            end
          end
          v = [:erb, parts]
        end
        rows.last[1] << [m[1].to_s, v]
      elsif line.include?("<%")
        die("#{file}:#{i + 1}: ERB here is not supported (a `<% code %>` line, or `<%= expr %>` in a value)")
      else
        die("#{file}:#{i + 1}: unsupported fixture syntax (use `label:` then indented `column: value` lines)")
      end
    end
    rows
  end

  def self.fixture_value(v)
    if v.length >= 2 && ((v.start_with?("\"") && v.end_with?("\"")) || (v.start_with?("'") && v.end_with?("'")))
      inner = v[1, v.length - 2].to_s
      return v.start_with?("\"") ? inner.gsub("\\n", "\n").gsub("\\\"", "\"") : inner
    end
    case v
    when "true", "yes" then "1"
    when "false", "no" then "0"
    when "~", "null" then ""
    else v.sub(/\s+#.*\z/, "")
    end
  end

  def self.run_tests(args)
    if test_files.empty?
      say "No tests (test/**/*_test.rb). `rusp generate scaffold` writes some; see docs/tooling.md."
      return
    end
    prog = dev_program("test")
    dev_exec(prog, args)
  end

  # ---- db tasks, runner ---------------------------------------------------------------

  # tmp/rusp/db_tasks.rb: db/seeds.rb wrapped in a method (for db:seed /
  # db:reset). Rollbacks need nothing generated: rusp/record's migrations
  # know how to revert themselves.
  def self.compile_db_tasks
    lib = File.join(RUSP_HOME, "lib")
    code = +"# Generated by `rusp build` from db/seeds.rb. Do not edit.\n"
    code << "require_relative #{File.join(lib, "rusp/record/db_tasks").dump}\n"
    code << "\nmodule RuspSeeds\n  def self.run\n"
    if File.exist?("db/seeds.rb")
      code << File.read("db/seeds.rb").gsub(/^/, "    ") << "\n    true\n"
    else
      code << "    false\n"
    end
    code << "  end\nend\n"
    File.write("#{gen_dir}/db_tasks.rb", code)
  end

  def self.sql_name(n)
    "\"" + n.gsub("\"", "\"\"") + "\""
  end

  # `rusp runner 'Note.count'` / `rusp runner script.rb args...`: the app
  # (models, jobs, mailers, config) plus the script, run once on Fluxpinel.
  def self.build_runner(app_manifest, uses_db)
    root = Dir.pwd
    m = +"# Generated by `rusp runner`. Do not edit.\n"
    m << app_manifest.sub("# Generated by `rusp build`. Do not edit.\n", "")
    m << "Rusp.credentials_boot_check\n" # config.require_master_key
    m << "Rusp::APP.boot!\n"
    m << "require_relative #{File.join(root, "#{gen_dir}/runner_script").dump}\n"
    File.write("#{gen_dir}/runner_main.rb", m)
    "#{gen_dir}/runner_main.rb"
  end

  def self.run_runner(args)
    arg = args[0].to_s
    die("usage: rusp runner 'Ruby code' | rusp runner script.rb [args]") if arg.empty?
    src = arg.end_with?(".rb") && File.exist?(arg) ? File.read(arg) : arg
    mkdir_p(gen_dir)
    File.write("#{gen_dir}/runner_script.rb", "# Generated by `rusp runner`.\n" + src + "\n")
    prog = dev_program("runner")
    dev_exec(prog, args[1..].to_a)
  end

  # ---- more generators -----------------------------------------------------------------

  # rusp generate migration AddPinnedToNotes pinned:boolean
  #                          RemoveBodyFromNotes body:text
  #                          CreateTags name:string
  def self.gen_migration(name, fields)
    file = underscore(name)
    migration_check!(file)
    version = migration_version
    body = +""
    if (m = name.match(/\AAdd\w*To([A-Z]\w*)\z/))
      table = underscore(m[1].to_s)
      fields.each { |f| body << field_add_lines(table, f) }
    elsif (m = name.match(/\ARemove\w*From([A-Z]\w*)\z/))
      table = underscore(m[1].to_s)
      fields.each do |f| # (with its type: reversible)
        body << (field_reference?(f) ? "  remove_reference :#{table}, :#{f[0]}\n" : "  remove_column :#{table}, :#{f[0]}, :#{f[1]}\n")
      end
    elsif (m = name.match(/\ACreate([A-Z]\w*)\z/))
      table = underscore(m[1].to_s)
      cols = fields.map { |f| field_column_line(f) }.join
      body << "  create_table :#{table} do |t|\n#{cols}    t.timestamps\n#{fields.map { |f| field_index_line(f) }.join}  end\n"
    else
      body << "  # create_table, add_column, add_index, remove_column, execute ...\n"
    end
    write_migration(version, file, body)
  end

  # A migration of the same name in db/migrate (create_posts twice): the
  # generator stops before it writes anything, unless --force (the old
  # migration is removed, the new one written) or --skip (the old one
  # stays, the generator writes the rest). True when the migration is to
  # be written.
  #: (String) -> bool
  def self.migration_check!(file)
    return false if gen_skipped?("db/migrate/#{file}.rb")
    $rusp_gen_mig_checked ||= {}
    return $rusp_gen_mig_checked[file] if $rusp_gen_mig_checked.key?(file) # (gen_model asks first, write_migration again)
    $rusp_gen_mig_checked[file] = migration_check_first(file)
  end

  #: (String) -> bool
  def self.migration_check_first(file)
    old = Dir.glob("db/migrate/*_#{file}.rb").min.to_s
    return true if old.empty?
    if $rusp_gen_force
      remove(old)
      return true
    end
    if $rusp_gen_keep
      status("skip", "#{old} (another migration is named #{file})")
      return false
    end
    die("Another migration is already named #{file}: #{old}. Use --force to replace this migration or --skip to ignore conflicted file.")
  end

  # rusp generate: the files that exist with other content were kept
  # (write's "conflict"); that fails the command unless --skip said so.
  def self.gen_conflicts_report
    return if $rusp_gen_conflicts.empty?
    n = $rusp_gen_conflicts.size
    error_msg("#{n} file#{n == 1 ? "" : "s"} already exist#{n == 1 ? "s" : ""} with other content and #{n == 1 ? "was" : "were"} left as #{n == 1 ? "it is" : "they are"}: " \
              "#{$rusp_gen_conflicts.join(", ")}\n--force replaces #{n == 1 ? "it" : "them"}; --skip keeps #{n == 1 ? "it" : "them"} without failing")
    exit(1)
  end

  # db/migrate/<version>_<file>.rb in the class form:
  #   class AddPublishedToPosts < ActiveRecord::Migration[8.1]
  #     def change
  #       add_column :posts, :published, :boolean
  #     end
  #   end
  # `body` is the change's lines, indented two spaces. (Rusp's block form,
  # `Rusp.migration V, "name" do ... end`, still runs: gen_rewrite_migrations.)
  #: (String, String, String) -> void
  def self.write_migration(version, file, body)
    return unless migration_check!(file)
    inner = body.lines.map { |l| l.strip.empty? ? "\n" : "  " + l }.join
    write("db/migrate/#{version}_#{file}.rb", "class #{camelize(file)} < ActiveRecord::Migration[8.1]\n  def change\n#{inner}  end\nend\n")
  end

  def self.gen_mailer(name, actions)
    base = underscore(name).delete_suffix("_mailer")
    cls = camelize(base) + "Mailer"
    acts = actions.empty? ? ["notify"] : actions
    write_missing("app/mailers/application_mailer.rb", "class ApplicationMailer < ActionMailer::Base\n  default from: \"from@example.com\"\n  layout \"mailer\"\nend\n")
    write_missing("app/views/layouts/mailer.html.erb", "<!DOCTYPE html>\n<html>\n  <head>\n    <meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\">\n  </head>\n  <body>\n    <%= yield %>\n  </body>\n</html>\n")
    write_missing("app/views/layouts/mailer.text.erb", "<%= yield %>\n")
    methods = acts.map do |a|
      "  def #{a}(to)\n    @greeting = \"Hi\"\n    mail to: to, subject: #{(camelize(base) + " " + a.tr("_", " ")).dump}\n  end\n"
    end.join("\n")
    write("app/mailers/#{base}_mailer.rb", "class #{cls} < ApplicationMailer\n#{methods}end\n")
    acts.each do |a|
      write("app/views/#{base}_mailer/#{a}.html.erb", "<h1>#{cls}##{a}</h1>\n\n<p>\n  <%= @greeting %>, find me in app/views/#{base}_mailer/#{a}.html.erb\n</p>\n")
      write("app/views/#{base}_mailer/#{a}.text.erb", "#{cls}##{a}\n\n<%= @greeting %>, find me in app/views/#{base}_mailer/#{a}.text.erb\n")
    end
    tests = acts.map do |a|
      "  def test_#{a}\n    msg = #{cls}.#{a}(\"someone@example.com\")\n    assert_equal \"someone@example.com\", msg.to\n" \
        "    assert_includes msg.text_body, \"find me in app/views/#{base}_mailer/#{a}.text.erb\"\n" \
        "    assert_emails(1) { msg.deliver_now }\n  end\n"
    end.join("\n")
    write("test/mailers/#{base}_mailer_test.rb", "class #{cls}Test < Rusp::TestCase\n#{tests}end\n")
  end

  def self.gen_job(name)
    base = underscore(name).delete_suffix("_job")
    cls = camelize(base) + "Job"
    write_missing("app/jobs/application_job.rb", "class ApplicationJob < ActiveJob::Base\nend\n")
    write("app/jobs/#{base}_job.rb", <<~RUBY)
      # Runs in the job-runner process: #{cls}.perform_later("id" => 1)
      class #{cls} < ApplicationJob
        retry_on attempts: 5

        def perform(args)
          # args is a Hash with String keys (it went through JSON)
        end
      end
    RUBY
    write("test/jobs/#{base}_job_test.rb", <<~RUBY)
      class #{cls}Test < Rusp::TestCase
        def test_enqueue_and_perform
          #{cls}.perform_later("id" => 1)
          assert_enqueued #{cls}, count: 1
          assert_equal 1, perform_enqueued_jobs
        end
      end
    RUBY
  end

  # ---- destroy ------------------------------------------------------------------------

  def self.remove(path)
    if File.file?(path)
      File.delete(path)
      status("remove", "#{path}")
      prune_dirs(File.dirname(path))
    end
  end

  # Removes directories the generator made that are now empty.
  def self.prune_dirs(dir)
    d = dir
    # Only below the standard directories (app/views/posts, app/controllers/api).
    while d.count("/") >= 2 && Dir.exist?(d) && Dir.children(d).empty?
      Dir.rmdir(d)
      status("remove", "#{d}/")
      d = File.dirname(d)
    end
  end

  def self.remove_route(line)
    return unless File.exist?("config/routes.rb")
    src = File.read("config/routes.rb")
    return unless src.include?(line)
    File.write("config/routes.rb", src.sub(line, ""))
    status("route", "removed #{line.strip}")
  end

  def self.remove_migrations(suffix)
    Dir.glob("db/migrate/*_#{suffix}.rb").each { |f| remove(f) }
  end

  # rusp destroy scaffold|model|controller|api|channel|mailer|job|migration NAME
  def self.destroy(kind, name, rest)
    case kind
    when "model"
      file = underscore(name)
      remove("app/models/#{file}.rb")
      remove_migrations("create_#{pluralize(file)}")
      remove("test/models/#{file}_test.rb")
      remove("test/fixtures/#{pluralize(file)}.yml")
    when "scaffold"
      destroy("model", name, rest)
      plural = pluralize(underscore(name))
      remove("app/controllers/#{plural}_controller.rb")
      %w[index show new edit _form].each { |v| remove("app/views/#{plural}/#{v}.html.erb") }
      remove("test/controllers/#{plural}_controller_test.rb")
      remove("test/system/#{plural}_test.rb")
      remove("test/integration/#{plural}_test.rb") # an app generated before tests moved to test/controllers
      remove_route("  resources :#{plural}\n")
    when "api"
      destroy("model", name, rest)
      plural = pluralize(underscore(name))
      remove("app/controllers/api/#{plural}_controller.rb")
      remove_route("    resources :#{plural}\n")
    when "controller"
      plural = underscore(name)
      remove("app/controllers/#{plural}_controller.rb")
      Dir.glob("app/views/#{plural}/*.html.erb").each { |f| remove(f) }
      remove("test/controllers/#{plural}_controller_test.rb")
      src = File.exist?("config/routes.rb") ? File.read("config/routes.rb") : ""
      src.scan(/^  get "\/#{plural}\/\w+", to: "#{plural}#\w+"\n/).each { |l| remove_route(l) }
    when "channel"
      remove("app/channels/#{underscore(name).delete_suffix("_channel")}_channel.rb")
      remove("test/channels/#{underscore(name).delete_suffix("_channel")}_channel_test.rb")
    when "mailer"
      base = underscore(name).delete_suffix("_mailer")
      remove("app/mailers/#{base}_mailer.rb")
      remove("test/mailers/#{base}_mailer_test.rb")
      Dir.glob("app/views/#{base}_mailer/*.erb").each { |f| remove(f) }
    when "job"
      base = underscore(name).delete_suffix("_job")
      remove("app/jobs/#{base}_job.rb")
      remove("test/jobs/#{base}_job_test.rb")
    when "migration"
      remove_migrations(underscore(name))
    when "task"
      remove("lib/tasks/#{underscore(name)}.rake")
      %w[lib/tasks lib].each { |d| Dir.rmdir(d) if Dir.exist?(d) && Dir.children(d).empty? } # rusp generate task made them
    else
      unless destroy_more(kind, name)
        die("unknown generator #{kind} (scaffold model controller api channel mailer job migration #{GEN_KINDS.join(" ")})")
      end
    end
  end

  # ---- doctor --------------------------------------------------------------------------

  def self.check(ok, label, detail)
    check_item(ok ? "ok" : "fail", label + (detail.empty? ? "" : ": " + detail), "", "") # cli/ui.rb
    ok
  end

  def self.warn_line(label, detail)
    check_item("warn", "#{label}: #{detail}", "", "")
  end

  # Whether a server could listen on `port` at HOST (default 127.0.0.1),
  # as the server's own listen decides (rusp_listen in
  # lib/rusp/server/native.rb): a port another program (another Rusp server
  # among them) already listens on, wildcard or loopback, is taken -- a
  # connection to it is accepted or refused at once, no answer within 200 ms
  # counts as free -- and otherwise the port must bind (SO_REUSEADDR).
  def self.port_free?(port)
    require "socket"
    host = ENV["HOST"].to_s
    host = "127.0.0.1" if host.empty?
    probe = host == "0.0.0.0" ? "127.0.0.1" : host
    begin
      s = Socket.new(:INET, :STREAM)
      begin
        s.connect_nonblock(Socket.sockaddr_in(port, probe))
        return false
      rescue IO::WaitWritable
        # done within 200 ms: accepted (SO_ERROR 0) means taken, refused means free
        return false if IO.select(nil, [s], nil, 0.2) && s.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int.zero?
      rescue SystemCallError
        nil
      ensure
        s.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii")) rescue nil
        s.close
      end
      l = Socket.new(:INET, :STREAM)
      begin
        l.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
        l.bind(Socket.sockaddr_in(port, host))
        l.listen(1)
        true
      ensure
        l.close
      end
    rescue SystemCallError, SocketError
      false
    end
  end

  # What `rusp doctor` says about telemetry, the dashboard and exporters.
  def self.doctor_telemetry
    parsed = telemetry_config
    cfg = parsed[0]
    on = cfg["enabled"] == "true" ? "on" : cfg["enabled"] == "false" ? "off" : "on in development only"
    extra = File.exist?(telemetry_config_file) ? "#{parsed[1].size} app event(s), #{parsed[2].size} metric(s)" : "no #{TELEMETRY_CONFIG}"
    check(true, "telemetry", "#{on} (RUSP_TELEMETRY=1/0 overrides); #{extra}")
    rel = dashboard_compiled?("app", false)
    access = Dir.glob("config/*.rb").any? { |f| File.read(f).match?(/^\s*Rusp\.dashboard\b/) }
    if rel
      if access
        check(true, "dashboard", "/rusp/dashboard in development and release builds; production access configured (Rusp.dashboard)")
      else
        warn_line("dashboard", "compiled into release builds, but production shows it only with RUSP_DASHBOARD_PASSWORD or a Rusp.dashboard authorize: rule")
      end
    else
      check(true, "dashboard", "/rusp/dashboard in development builds (`rusp server`); release builds leave it out (`dashboard true` in #{TELEMETRY_CONFIG} adds it)")
    end
    check(true, "prometheus", cfg["prometheus"] == "true" ? "GET /rusp/metrics#{ENV["RUSP_METRICS_TOKEN"].to_s.empty? ? " (no RUSP_METRICS_TOKEN: anyone who can reach it may read it)" : ""}" : "off (`prometheus true` or RUSP_PROMETHEUS=1)")
    unless cfg["otlp"].empty?
      uses_db = !app_glob("app/models/**/*.rb").empty? || !Dir.glob("db/migrate/*.rb").empty?
      if uses_db
        check(true, "OpenTelemetry", "OTLP/HTTP JSON to #{cfg["otlp"]} from the job runner (through rusp/http_client)")
      else
        warn_line("OpenTelemetry", "the exporter runs in the job runner, which needs a database; #{cfg["otlp"]} gets nothing")
      end
    end
  rescue SystemExit
    warn_line("telemetry", "#{telemetry_config_file} has an error (rusp build shows it)")
  end

  # ---- help ------------------------------------------------------------------------------

  HELP = {
    "new" => "rusp new NAME [--api] [-d|--database=sqlite3|postgresql|mysql] [--skip-...]\n\nCreates an app in the conventional layout with only the files a fresh app\nuses (a start page and its test, a Dockerfile, .gitignore), authentication, and the\ntools mounted in config/routes.rb: /admin, /dashboard, /jobs and, in development,\n/mail (docs/modules.md). --api makes a JSON\nbackend (token auth, CORS, WebSockets, SPA fallback) for a separate JavaScript\nfrontend. --database (-d) picks the adapter gem of the Gemfile (rusp_sqlite, the\ndefault; rusp_pg or rusp_mysql, with a config/database.yml; mariadb-* is mysql).\n" \
             "Downloads and builds nothing: run `rusp check --fix` in the app next (Spinel,\nSQLite or the adapter gem), then `rusp server`.\n" \
             "Leave files out: --skip-git (-G: .gitignore), --skip-docker, --skip-ci (.github),\n--skip-test (-T), --skip-javascript (-J: import map and Stimulus), --skip-active-record\n(-O: no models, no database), --skip-auth, --skip-admin, --skip-dashboard, --skip-jobs,\n--skip-mailbox, --skip-tools (all four tools). The other --skip-* options name files a Rusp app\nnever has. -j/--javascript: import maps (a Vite frontend goes in frontend/).",
    "admin:create" => "rusp admin:create EMAIL [--password PW]   (alias: createsuperuser)\n\nMakes a superuser for the admin (users.admin = true), or makes an existing\nuser one. Without --password (or RUSP_ADMIN_CREATE_PASSWORD) it asks for the\npassword twice. Runs the app's development build (on Fluxpinel when installed);\nthe release binary does the same: bin/<app> admin:create EMAIL.",
    "generate" => "rusp generate KIND NAME [args]   (alias: g)\n\n" \
                  "  scaffold NAME field:type...   model, migration, controller, views, route, tests\n" \
                  "                                (test/models, test/controllers, test/system, test/fixtures)\n" \
                  "  model NAME field:type...      model, migration, model test\n" \
                  "  controller NAME action...     controller, views, routes, test/controllers test\n" \
                  "  api NAME field:type...        model, migration, Api:: JSON controller, routes\n" \
                  "  channel NAME action...        WebSocket channel < ApplicationCable::Channel, test/channels test\n" \
                  "                                (app/channels/application_cable/* when missing)\n" \
                  "  migration NAME field:type...  AddXToTable / RemoveXFromTable / CreateTable / empty\n" \
                  "  mailer NAME action...         mailer < ApplicationMailer, views, test (application_mailer.rb\n" \
                  "                                and the mailer layouts when missing)\n" \
                  "  job NAME                      background job < ApplicationJob + test (application_job.rb when missing)\n" \
                  "  task NAME [action...]         lib/tasks/NAME.rake: `namespace :NAME` with a task per action\n" \
                  "  admin [MODEL]                 admin panel resources (app/admin) for every model, or one\n" \
                  "  authentication                users, sessions, sign in/up/out (remember me), email\n" \
                  "                                confirmation, password reset, two-factor (TOTP)\n" \
                  "  oauth PROVIDER...             \"Sign in with\" github google gitlab microsoft (or any)\n" \
                  "  pwa (or offline)              offline support: manifest, service worker, outbox (docs/offline.md)\n" \
                  "  resource NAME field:type...   model, migration, empty controller, resources route\n" \
                  "  policy MODEL                  authorization policy (+ ApplicationPolicy) and test\n" \
                  "  notification NAME             notification (database, mail, broadcast, webhook...)\n" \
                  "  listener NAME [event.name]    event listener\n" \
                  "  middleware NAME               app-wide middleware, registered in config/app.rb\n" \
                  "  component NAME [param...]     view component (Ruby + template)\n" \
                  "  live NAME                     live component (server-rendered, WebSocket events)\n" \
                  "  serializer NAME [attr...]     API resource (JSON serializer) in app/resources\n" \
                  "  validator NAME                EachValidator (validates :x, name: true)\n" \
                  "  integration_test NAME         test/integration;  system_test NAME: test/system\n" \
                  "  scaffold_controller NAME f:t  scaffold without the model and the route\n" \
                  "  helper NAME / mailbox NAME    app/helpers module / app/mailboxes (Rusp::Mailbox)\n" \
                  "  stimulus NAME / script NAME   app/javascript/controllers/NAME_controller.js / script/NAME.rb\n" \
                  "  application_record            app/models/application_record.rb\n\n" \
                  "Fields: name:type[:index|:uniq], name:index (a string). Types: string text integer bigint\n" \
                  "float decimal boolean date datetime time json binary references (belongs_to; {polymorphic}),\n" \
                  "digest (password:digest -> has_secure_password), token (has_secure_token), rich_text,\n" \
                  "attachment / attachments (has_one_attached / has_many_attached).\n" \
                  "Options: --skip-routes, --skip-migration (--no-migration), --skip-test (--no-test-framework),\n" \
                  "--skip-fixture, --skip-template-engine (no views), --parent=Class (model: no migration),\n" \
                  "-f/--force (overwrite). Existing files are never overwritten otherwise (-s).",
    "destroy" => "rusp destroy KIND NAME   (alias: d)\n\nRemoves what `rusp generate KIND NAME` created (files, the route line,\nthe migration). Kinds: scaffold model controller api channel mailer job migration admin,\nresource policy notification listener middleware component live serializer validator,\nintegration_test system_test, helper mailbox scaffold_controller script stimulus application_record.\nRoll the migration back first if it was applied (rusp db:rollback).",
    "build" => "rusp build [--report] [--verbose]\n\nCompiles the app to bin/<app>: one self-contained executable (whole\nprogram, optimized). Deploy by copying it (see docs/deploy.md).\nEach phase of the compile is a line with its time; what Spinel and the C\ncompiler print goes to log/build.log (--verbose: to the terminal too).\nWarnings about the app's own files are listed after the build; a\nconstruct Spinel refuses is shown at its line, with the fix.\nA JavaScript frontend (frontend/package.json with a Vite config or a build\nscript) is built once with the machine's Node or Bun and embedded: the\nserver needs no Node and no node_modules (docs/views-and-frontend.md).\nconfig/environments/*.rb are compiled in; RUSP_ENV picks one at boot\n(production when unset).\n--report: then the code size Rusp, the app and each gem add (docs/tooling.md#gems).\n--interpreted [--dev]: the release (or development) program as Ruby for\nFluxpinel instead, nothing compiled; tmp/rusp/interpreter.env says how to run\nit (Rusp's own test suites).",
    "server" => "rusp server [-p PORT] [-b HOST] [-e ENV] [-d [-P PIDFILE]]   (alias: s)\n\n-e sets RUSP_ENV. -d runs it in the background: output appended to log/<env>.log,\nthe pid in tmp/pids/server.pid (or -P FILE); kill <pid> stops it.\nRuns the app on Spinel's interpreter, Fluxpinel (nothing compiled; a saved change\nreloads it), with RUSP_ENV=development: request logs, exception pages, .env.\n-p/--port and -b/--binding set PORT and HOST. When the default port 3000 is\nin use, the next free one is used and printed; a port you chose that is in\nuse stops with how to pick another. RUSP_WORKERS etc. come from the environment.\nWith a Vite frontend, also starts Vite's dev server (RUSP_VITE_PORT, default\n5173; RUSP_VITE=0 to skip) in its own process group: HMR in the browser.\nCtrl-C stops the app and the dev server.",
    "config" => "rusp config [ENV]\n\nPrints the settings of config/environments/<ENV>.rb (default development)\nas the app sees them, each with its environment variable and where the value\ncame from (the environment wins over the file). On a server: bin/<app> config.",
    "test" => "rusp test [FILE[:LINE]|DIR...] [-n NAME|/REGEX/] [--seed N] [-v]   (alias: t)\n\nRuns the app with test/**/*_test.rb on Fluxpinel, nothing compiled\n(in process, no sockets, a fresh in-memory database, fixtures from\ntest/fixtures/*.yml). Exits non-zero when a test fails. See docs/tooling.md.\nOne folder each: test:system, test:models, test:controllers, test:integration, test:jobs,\ntest:mailers, test:channels, test:helpers, test:mailboxes (test:all, test:db: every test).",
    "routes" => "rusp routes [-g PATTERN] [-c CONTROLLER] [-E] [-u]\n\nLoads the app (on Fluxpinel, as the db: tasks do) and lists every route. -g/--grep: routes whose verb, path or\ncontroller#action contain PATTERN; -c/--controller: one controller's (posts,\nPostsController, Admin::PostsController); -E/--expanded: one block per route;\n-u/--unused: routes whose action has no method and no template (rusp unused_routes).",
    "dbconsole" => "rusp dbconsole [-e ENV] [--mode MODE] [--header]   (alias: db)\n\nOpens the database's own shell for RUSP_ENV (default development; -e ENV): sqlite3 on\nthe SQLite file, psql or mysql as config/database.yml / DATABASE_URL say.\n--mode html|list|line|column and --header are sqlite3's own -MODE and -header.",
    "export" => "rusp export DIR [--base /PATH]\n\nBuilds the app (bin/<app>, with the exporter compiled in) and writes it out as a\n" \
                "static site: every GET route without :params, the paths Rusp.export_paths { ... }\n" \
                "returns, public/ files, and every page or file they link to, as DIR/<path>/index.html\n" \
                "(or DIR/<name> for names with an extension), plus 404.html and .nojekyll. A link that\n" \
                "answers 404 or an error is listed and makes the command fail. --base prefixes\n" \
                "root-relative URLs in HTML and CSS, for a site served under a path\n" \
                "(https://user.github.io/repo/). See docs/deploy.md.",
    "db:migrate" => "rusp db:migrate\n\nApplies pending migrations (DATABASE_PATH, default db/<RUSP_ENV>.sqlite3).\nThe db: tasks run the app on Spinel's interpreter, Fluxpinel: nothing is compiled.",
    "db:rollback" => "rusp db:rollback [STEP=n]\n\nUndoes the last n migrations (default 1). create_table, add_column and\nadd_index reverse automatically; for anything else add `# down: <SQL>` lines.",
    "db:seed" => "rusp db:seed\n\nRuns db/seeds.rb (after pending migrations).",
    "db:reset" => "rusp db:reset\n\nDeletes the database, applies every migration, runs db/seeds.rb.",
    "db:status" => "rusp db:status\n\nLists migrations, up or down.",
    "task" => "rusp task NAME [args...]   (also: rusp NAME)\n\nRuns a task of lib/tasks/*.rake (`desc`, `namespace :x do`, `task :name do`,\n`task name: :environment do`, `task name: [:a, :b]`) compiled with the app, as\nrusp runner compiles a script; prerequisites run first, each once. Task\narguments (`task :x, [:arg]`) are not supported: read ENV. rusp tasks (or -T)\nlists them. See docs/migrating.md.",
    "tasks" => "rusp tasks   (also: rusp -T)\n\nLists the tasks of lib/tasks/*.rake with their descriptions (rusp task NAME runs one).",
    "runner" => "rusp runner [-e ENV] 'CODE' | SCRIPT.rb [args...] | -   (alias: r)\n\n-e sets RUSP_ENV; - reads the code from standard input. Runs the code once with the app's models, jobs,\nmailers and config loaded, on Fluxpinel,\ne.g. rusp runner 'puts Note.count'.",
    "console" => "rusp console [ENV] [--sandbox]\n\nIRB with the app loaded, against its database (the rusp_console gem, in the\n" \
                 "Gemfile's development group). It runs the app's Ruby on Spinel's interpreter,\n" \
                 "Fluxpinel: build it once with (cd $SPINEL_DIR && make fluxpinel). ENV is the environment (default\n" \
                 "development; also -e ENV). --sandbox (-s) rolls back every change on exit.\n" \
                 "Helpers: reload! (writes the sources again and restarts), app.get \"/path\"\n" \
                 "(a request through the app; app.response, app.body). See docs/tooling.md.",
    "lint" => "rusp lint [--fix] [--json] [PATH...]\n\nChecks the app's Ruby before a compile (the rusp_linter gem, in the Gemfile's\n" \
              "development group): constructs Spinel cannot compile, method names that\n" \
              "widen Spinel's dispatch, SQL or HTML built from user input, Rails leftovers.\n" \
              "Prints FILE:LINE: RULE: message and exits 1 when it finds an error.\n" \
              "--fix applies the safe mechanical fixes (rails -> rusp commands);\n" \
              "--json prints the findings as JSON. A line ending in\n" \
              "`# rusp:disable RULE` is not checked for RULE. See docs/tooling.md.",
    "lsp" => "rusp lsp [--build | --check DIR [--time]]\n\nThe Rusp language server (the rusp_lsp development gem): editors start it and\n" \
             "speak LSP over stdin/stdout. Diagnostics while you type (views, partials,\n" \
             "layouts, routes and route helpers, columns, models, callbacks, locale keys,\n" \
             "instance variables in views, unknown helpers), Spinel's analysis on save,\n" \
             "completion, go to definition, hover and document symbols. `rusp check --fix`\n" \
             "installs a release's prebuilt server (sha256-checked, once per version); a clone\n" \
             "of Rusp compiles it with Spinel. --build prints its path (a clone compiles it\n" \
             "there); --check DIR prints the diagnostics of every file of\n" \
             "the app at DIR (exit 1 on errors). See docs/tooling.md.",
    "credentials:edit" => "rusp credentials:edit [-e ENV]\n\nDecrypts config/credentials.yml.enc into $VISUAL (else $EDITOR) and encrypts it\nagain when the editor exits. Creates the file and config/master.key on first use\n(the key goes in .gitignore). -e ENV (--environment): config/credentials/ENV.yml.enc\nwith config/credentials/ENV.key, which the app reads instead in ENV.\nRUSP_MASTER_KEY or RAILS_MASTER_KEY overrides any key file. The files are\nAES-128-GCM, the format existing apps' credentials.yml.enc files have, so they\nopen as they are; files of earlier Rusp versions are rewritten in it (new key).\nIn the app: Rusp.credentials[:key], .dig(:aws, :key), .aws.key.\nrusp credentials:diff --enroll: git diff shows them decrypted.",
    "credentials:show" => "rusp credentials:show [-e ENV]\n\nPrints the decrypted credentials the app reads in ENV (RUSP_ENV, else development):\nconfig/credentials/ENV.yml.enc when it exists, else config/credentials.yml.enc.\nrusp credentials:fetch PATH prints one value, rusp credentials:keys lists the keys.",
    "down" => "rusp down [--retry N] [--secret S] [--message M] [--allow /prefix]...\n\nMaintenance mode: writes tmp/maintenance.json; the running app answers 503\n(public/503.html, or JSON) with Retry-After, except the health check, --allow\nprefixes and browsers that visited /<secret>. `bin/<app> down` does the same\non a server. `rusp up` (or `bin/<app> up`) ends it.",
    "openapi" => "rusp openapi > openapi.json\n\nPrints the app's OpenAPI 3.1 document (needs Rusp.openapi in config/app.rb;\nthe running app serves it at GET /openapi.json). See docs/api.md.",
    "up" => "rusp up\n\nEnds maintenance mode (removes tmp/maintenance.json).",
    "supervisor" => "rusp supervisor\n\nPrints the supervision tree of the server running from this directory: groups\n(strategy, restart intensity, failed or running) and children (state, pid,\nuptime, restarts, last exit), from tmp/supervisor.txt (RUSP_SUPERVISOR_FILE).\n`bin/<app> supervisor` does the same on a server. Exits 2 when a group is\nfailed. See docs/fault-tolerance.md.",
    "features" => "rusp features | features:enable NAME [SCOPE] | features:disable NAME [SCOPE]\n" \
                  "               | features:percentage NAME N | features:forget NAME [SCOPE]\n\n" \
                  "Lists or switches feature flags (Rusp.feature) in the app's database.\nSCOPE is an actor, e.g. User:5. On a server: bin/<app> features ...",
    "doctor" => "rusp doctor [--fix] [--json] [--deep]\n\nThe same as rusp check (rusp help check).",
    "spinel:install" => "rusp spinel:install [REVISION]\n\nFetches and builds a Spinel revision into ~/.cache/rusp/spinel/<rev>/ (git clone,\ncheckout, make deps && make; RUSP_SPINEL_REPO names another repository,\nRUSP_SPINEL_CACHE another directory). REVISION defaults to the app's rusp.lock,\noutside an app to the revision this Rusp is verified with. The app's builds\nthen use it automatically (SPINEL still overrides it). See docs/tooling.md,\n\"Pinning Spinel\".",
    "spinel:update" => "rusp spinel:update [REVISION]\n\nMoves rusp.lock to another Spinel (default: the revision this Rusp is verified\nwith), installing it when needed, then rebuilds the app and runs its tests\nwith it. A failed build or test puts the old lock back. Commit rusp.lock after.",
    "check" => "rusp check [--fix] [--json] [--deep]\n\nChecks the toolchain (Spinel at the pinned revision, Fluxpinel, a C compiler,\nthe vendored SQLite) and, in an app, that it builds, without writing a binary;\nlists every problem with its fix. --fix first sets up what it can, and is the\nonly command that downloads or builds: the pinned Spinel and Fluxpinel into\n~/.cache/rusp/spinel/<rev>/, Rusp's C compiled for Fluxpinel, SQLite (or the\nadapter gem), the language server; writes rusp.lock (no sudo, no system packages,\nno app code changed). Outside an app, --fix installs what every new app needs\n(run it once after gem install). --fix --all installs every piece and adapter gem.\nIn an app: rusp.lock against the Gemfile; the Gemfile's gems (resolved, pure Ruby,\ncompiled by Spinel: the scan of `rusp gems:check`); config/database.yml,\nstorage.yml, cable.yml, cache.yml, queue.yml and the credentials; the build's\nown steps (routes, controllers, migrations, environments, views). Seconds.\n--deep adds what `rusp build` runs anyway, slow on a big app: the gem probes and\nSpinel's front end over the whole program (`spinel -c`: no C compiler), each\nrefusal as file:line: construct (why). Exits 0 when clean, 1 otherwise; --json prints one\nJSON document for tools. See docs/tooling.md#rusp-check.",
    "gems:check" => "rusp gems:check [--verbose] [--fast]\n\nRusp supports a gem only if Spinel can compile it into the binary. Resolves\nthe Gemfile (vendor/gems, Rusp's own gems/, then the local RubyGems install;\nnothing is fetched), scans each gem's Ruby (C extensions, eval, ObjectSpace,\nbinding, run-time loading...), then compiles a probe app with each gem and\nreports Spinel's refusals by gem, file and line (cached; --fast skips the probe).\nExits 1 when a gem is refused or missing. `rusp build` stops on the same\nrefusals. See docs/tooling.md#gems.",
    "version" => "rusp version\n\nPrints Rusp's version and the Spinel revision it was verified with.",
    "convert" => "rusp convert PATH/TO/APP PATH/TO/NEW_APP [--force] [--no-check] [--verbose]\n(also: rusp migrate-from-rails)\n\nWrites a Rusp app in NEW_APP from an app in the conventional layout\n(app/, config/, db/, lib/, public/, test/); APP is only read. Starts from\nwhat `rusp new` writes, copies the app's code, rewrites the settings files,\nmigrations, require lines and script commands for Rusp, keeps the gems\nSpinel compiles (removing those Rusp has built in, commenting out the\nrest), then runs `rusp build` and writes CONVERSION.md: what was copied,\nrewritten and left out, and what still needs a human (file:line, with a\nsuggested fix). A missing or empty NEW_APP becomes the app; an existing\ndirectory with files in it gets the app inside it, as with cp and mv\n(NEW_APP/<the app's name>), unless --force (which writes over NEW_APP's\nown files). --no-check skips the build. It prints one line per step, with its\ntime; --verbose (-v) prints every file each step writes. See docs/migrating.md."
  }

  ALIASES = { "g" => "generate", "d" => "destroy", "s" => "server", "t" => "test", "c" => "console", "db" => "dbconsole", "r" => "runner", "migrate-from-rails" => "convert" }

  def self.help(cmd)
    c = ALIASES[cmd] || cmd
    text = HELP[c]
    if text.nil?
      more = command_help(c) # cli/commands.rb
      more.empty? ? usage : say(more)
    else
      say text
    end
  end

  # ---- rusp server: the app on Fluxpinel, reloaded on every change -------------

  # rusp server -p PORT / --port PORT, -b HOST / --binding HOST (as PORT and
  # HOST in the environment). Anything else is refused with the usage line.
  def self.server_options(args)
    i = 0
    while i < args.size
      a = args[i].to_s
      v = args[i + 1].to_s
      if a == "-p" || a == "--port"
        die("rusp server: #{a} needs a port number (rusp server -p 3001)") unless v.match?(/\A\d+\z/) && v.to_i.between?(1, 65_535)
        ENV["PORT"] = v
        $rusp_port_chosen = true
        i += 2
      elsif a.start_with?("--port=")
        v = a.delete_prefix("--port=")
        die("rusp server: --port needs a port number (rusp server -p 3001)") unless v.match?(/\A\d+\z/) && v.to_i.between?(1, 65_535)
        ENV["PORT"] = v
        $rusp_port_chosen = true
        i += 1
      elsif a == "-b" || a == "--binding"
        die("rusp server: #{a} needs an address (rusp server -b 0.0.0.0)") if v.empty? || v.start_with?("-")
        ENV["HOST"] = v
        i += 2
      elsif (n = server_more_option(args.map(&:to_s), i)) > 0 # -e, -d, -P... (cli/commands.rb)
        i += n
      else
        die("rusp server: unknown option #{a}\nusage: rusp server [-p PORT] [-b HOST] [-e ENV] [-d [-P PIDFILE]]")
      end
    end
  end
  $rusp_port_chosen = false

  # The port `rusp server` listens on. One that is in use: an explicit choice
  # (-p, PORT) stops with how to pick another; the default 3000 moves to the
  # next free port and says so.
  def self.dev_port!
    explicit = $rusp_port_chosen || !ENV["PORT"].to_s.empty?
    port = (ENV["PORT"] || "3000").to_i
    return if port_free?(port)
    if explicit
      die("port #{port} is in use; start on another one with `rusp server -p #{port + 1}`")
    end
    alt = port + 1
    alt += 1 while alt < port + 100 && !port_free?(alt)
    die("ports #{port}-#{alt} are in use; choose one with `rusp server -p PORT`") unless port_free?(alt)
    ENV["PORT"] = alt.to_s
    status("port", "#{port} is in use, using #{alt} (choose one with `rusp server -p PORT`)")
  end

  def self.dev_server
    need_app!
    check_spinel_lock # rusp.lock (cli/spinel_lock.rb)
    server_banner # => Booting Rusp ... (cli/ui.rb)
    dev_port!
    cli = self_command
    dev_frontend_start # cli/frontend.rb: Vite's dev server beside the app
    return dev_server_compiled if dev_compiled? # Windows without Fluxpinel
    dev_server_interpreted(cli, dev_runner) # Fluxpinel: only `rusp build` compiles
  end

  # Development on Spinel's interpreter (Fluxpinel): `rusp build --sources`
  # writes the app's Ruby (views, routes, models: well under a second) and
  # the interpreter runs it, Rusp's native calls included (their C is
  # compiled once and cached). A change regenerates the sources and sends
  # the app SIGHUP: it checks the new code (`--check`), re-runs itself on
  # the same socket and drains the old workers -- the next request already
  # sees the change. Code that does not boot leaves the previous version
  # serving. `rusp build` still compiles the release binary.
  def self.dev_server_interpreted(cli, interp)
    interpreter_env(interp)
    dev_loop_env # cli/devloop.rb: live reload, the error page, the checks
    main = File.join(Dir.pwd, "#{gen_dir}/main.rb")
    stamp = dev_stamp
    pid = 0
    dev_snapshot
    if dev_sources_fresh? # (written from these files by the last `rusp server`: started on as they are)
      log = dev_state_path("sources.log")
      print File.read(log) if File.exist?(log) # (what that build said, its warnings)
      dev_state_clear("build.txt")
      pid = Process.spawn(interp, main)
    elsif dev_build_sources(cli)
      pid = Process.spawn(interp, main)
    end
    status("watching", "app/ config/ db/ lib/ public/ -- interpreted, reloads on save (Ctrl-C to stop)")
    port = ENV["PORT"].to_s.empty? ? 3000 : ENV["PORT"].to_i
    ready = false
    checked = false # (the checks start once the app serves: until then they would take its CPU)
    tests = dev_test_stamp # (test/: checked when saved, nothing reloaded)
    while true
      if ready || pid.zero?
        sleep 0.05
      else
        # until the app first answers HTTP: the time it took (cli/ui.rb)
        5.times do
          sleep 0.01
          break if (ready = dev_app_serves?(port))
        end
        say_ready if ready
      end
      if !checked && (ready || pid.zero?)
        checked = true
        # (the app's boot may have written into what the sources come from --
        # db/schema.rb after the pending migrations: written again now, while
        # it serves, so the next `rusp server` starts on them as they are)
        dev_refresh_sources(cli) if ready && File.exist?(DEV_SOURCES_STAMP) && !dev_sources_fresh?
        dev_check_start
      end
      dev_stop_if_asked(pid)
      dev_frontend_supervise
      dev_check_poll
      dev_push_poll # the open pages told what changed (cli/devloop.rb)
      if pid > 0
        done = Process.wait(pid, Process::WNOHANG)
        unless done.nil?
          dev_server_stopped(interp, $?)
          pid = 0
        end
      end
      now_tests = dev_test_stamp
      if now_tests != tests
        tests = now_tests
        dev_check_start
      end
      now = dev_stamp
      next if now == stamp
      sleep 0.03 # an editor saving several files at once: one reload
      before = stamp
      stamp = dev_stamp
      next if dev_fast_reload(cli, before, stamp) # a stylesheet or a template: no restart (cli/devloop.rb)
      t0 = Time.now
      dev_check_start
      dev_snapshot # (the full reload: the app loads every file as it is now)
      unless dev_build_sources(cli)
        status("failed", "still serving the previous version; fix the error above and save (the browser shows it too)")
        next
      end
      dev_note_change("full", dev_changed_files(before, stamp)) # (stylesheet, script, template and method edits took dev_fast_reload)
      if pid > 0 && windows_host?
        # (Windows has no SIGHUP to send: the interpreter starts again with the new sources)
        stop_child(pid)
        pid = Process.spawn(interp, main)
        status("reloaded", "(sources in #{((Time.now - t0) * 1000).round} ms, restarted)")
      elsif pid > 0
        Process.kill("HUP", pid)
        status("reloaded", "(sources in #{((Time.now - t0) * 1000).round} ms)")
      else
        pid = Process.spawn(interp, main)
        status("starting", "the app again (sources in #{((Time.now - t0) * 1000).round} ms)")
      end
    end
  end

  # Windows, where Fluxpinel is not built yet: the development commands
  # run a compiled development build (`rusp build --dev`, incremental).
  #: () -> bool
  def self.dev_compiled?
    return false unless windows_host?
    need_spinel(cli_command_name) # (Fluxpinel comes with Spinel: looked for beside it)
    dev_interpreter.empty?
  end

  # `rusp server` on a compiled development build: rebuilt (incrementally)
  # on every saved change, then the new binary replaces the running one.
  # A change that does not build leaves the previous version serving.
  def self.dev_server_compiled
    stamp = dev_stamp
    bin = build("app", true)
    pid = Process.spawn(bin)
    status("watching", "app/ config/ db/ lib/ public/ -- compiled, rebuilt on save (Ctrl-C to stop)")
    while true
      sleep 0.2
      dev_stop_if_asked(pid)
      dev_frontend_supervise
      if pid > 0 && !Process.wait(pid, Process::WNOHANG).nil?
        status("server", "stopped; it starts again after the next change")
        pid = 0
      end
      now = dev_stamp
      next if now == stamp
      sleep 0.05 # an editor saving several files at once: one rebuild
      stamp = dev_stamp
      t0 = Time.now
      unless system(*self_command, "build", "--dev")
        status("failed", "still serving the previous version; fix the error above and save")
        next
      end
      stop_child(pid) if pid > 0
      pid = Process.spawn(bin)
      status("reloaded", "(rebuilt in #{elapsed(t0.to_f)})")
    end
  end

  # The app's process ended. Its own error is above (stderr); when it is
  # Fluxpinel that cannot start here (a shared library the loader does not
  # find), no change to the app helps: say what is missing and stop.
  def self.dev_server_stopped(interp, st)
    why = RuspLoad.problem(interp)
    unless why.empty?
      die("Fluxpinel (#{interp}) does not start on this machine, so the app cannot run:\n  " + why.gsub("\n", "\n  ") +
          "\n  then run `rusp check --fix` and `rusp server` again")
    end
    how = st && st.signaled? ? "killed by signal #{st.termsig}" : "exit status #{st ? st.exitstatus : "?"}"
    status("stopped", "the app exited (#{how}); its error is above. Fix it and save: it starts again on the next change")
  end

  # `rusp console [ENV] [--sandbox]`: the app's Ruby (`build --sources`)
  # on Fluxpinel, with IRB: the rusp_console gem's (gems/rusp_console/console.rb).
  def self.run_console(args)
    need_app!
    check_spinel_lock
    gem_dir = gems_dev_tool("rusp_console")
    if gem_dir.empty?
      die("rusp console is the rusp_console gem's: #{gems_dev_hint("rusp_console")}" \
          "  For one-off code without it: rusp runner 'puts Note.count'")
    end
    interp = dev_runner
    sandbox = false
    env = ""
    i = 0
    while i < args.size
      a = args[i].to_s
      if a == "--sandbox" || a == "-s"
        sandbox = true
      elsif a == "-e" || a == "--environment"
        i += 1
        env = args[i].to_s
      elsif !a.start_with?("-")
        env = a
      end
      i += 1
    end
    ENV["RUSP_ENV"] = env.empty? ? (ENV["RUSP_ENV"] || "development") : env
    interpreter_env(interp)
    main = build("app", true, false)
    m = +"# Generated by `rusp console`. Do not edit.\n"
    File.read(main).each_line do |line|
      next if line.match?(/\ARusp\.run\b/) || line.match?(/\.dispatch\(ARGV\)/)
      next if line.start_with?("# Generated by")
      m << line
    end
    # a relation's Array methods (posts[0]), whatever the app's code calls
    m << "require_relative #{File.join(RUSP_HOME, "lib/rusp/record/relation_records").dump}\n" if m.include?("rusp/record/base\"")
    if m.include?("rusp/record/base\"")
      m << "require \"bigdecimal\"\n"
      m << "require_relative #{File.join(RUSP_HOME, "lib/rusp/record/average").dump}\n"
    end
    m << "require_relative #{File.join(gem_dir, "console").dump}\n"
    m << "Rusp::Console.start(#{sandbox})\n"
    path = File.join(Dir.pwd, "#{gen_dir}/console.rb")
    File.write(path, m)
    ENV["RUSP_CONSOLE_ARGV"] = (self_command + ["console"] + args).join("\u0001")
    console_gem_env
    ENV["RUSP_CLI_REPORT"] = "1" # (the app failing to load: Rusp::CliReport)
    exec(interp, "-r", path, "--irb", "--noverbose") # (no "Switch to inspect mode." when stdin is not a terminal)
  end

  # The console's Ruby holds the app and its resolved gems ($LOAD_PATH,
  # build --sources) and nothing else: Fluxpinel looks for a library it
  # does not find in GEM_HOME and GEM_PATH, else in the gem directories of
  # the machine's Ruby, whose copies are not the app's (they can need C
  # extensions or replace a library Rusp provides), so both are set empty.
  # IRB completes with its regexp completor (its type completor is the
  # repl_type_completor gem's, which the console has only when the Gemfile
  # names it), unless IRB_COMPLETOR says otherwise. RUSP_CONSOLE_ENV keeps
  # the values these replaced, which reload! puts back before it runs
  # `rusp console` again (gems/rusp_console/console.rb).
  def self.console_gem_env
    typed = File.exist?("Gemfile") && File.read("Gemfile").match?(/^\s*gem\s+["']repl_type_completor["']/)
    set = { "GEM_HOME" => "", "GEM_PATH" => "" }
    set["IRB_COMPLETOR"] = "regexp" if ENV["IRB_COMPLETOR"].to_s.empty? && !typed
    ENV["RUSP_CONSOLE_ENV"] = set.keys.map { |k| ENV.key?(k) ? "#{k}=#{ENV[k]}" : k }.join("\u0001") # (a bare name: unset)
    set.each { |k, v| ENV[k] = v }
  end

  # `rusp lint [--fix] [--json] [PATHS]`: the rusp_linter gem's checks
  # (gems/rusp_linter/lint.rb), run by Ruby: the problems a compile would
  # find slowly, and some it would not find at all.
  def self.run_lint(args)
    gem_dir = gems_dev_tool("rusp_linter")
    die("rusp lint is the rusp_linter gem's: #{gems_dev_hint("rusp_linter")}") if gem_dir.empty?
    # (this Ruby, waited for: the command's time is said when it ends)
    system(RbConfig.ruby, File.join(gem_dir, "lint.rb"), *args)
    exit($?.exitstatus || 1)
  end

  # ---- rusp lsp: the language server (the rusp_lsp development gem) ---------------

  # The rusp_lsp gem's directory: gems/rusp_lsp in a clone of Rusp, else
  # the installed gem beside this one (rusp_lsp-<version>); "" when neither.
  #: () -> String
  # The rusp_lsp gem: the framework's gems/ (a checkout, or the release the
  # rusp gem installed), else an installed rusp_lsp gem of this version (the
  # launcher passes RubyGems' paths as RUSP_GEM_PATH).
  def self.lsp_gem_dir
    dirs = [File.join(RUSP_HOME, "gems/rusp_lsp"), File.join(File.dirname(RUSP_HOME), "rusp_lsp-" + RUSP_VERSION)]
    ENV["RUSP_GEM_PATH"].to_s.split(":").each { |g| dirs << File.join(g, "gems", "rusp_lsp-" + RUSP_VERSION) unless g.empty? }
    dirs.each do |d|
      return d if File.exist?(File.join(d, "lsp.rb"))
    end
    ""
  end

  # What the compiled server was built from: its sources, the parts of
  # Rusp it uses and the Spinel that compiled it (a change compiles it again).
  #: (String) -> String
  def self.lsp_stamp(dir)
    s = +"#{RUSP_VERSION} #{spinel_bin} #{File.exist?(spinel_bin) ? File.mtime(spinel_bin).to_i : 0}\n"
    files = Dir.glob(File.join(dir, "*.rb")).sort + Dir.glob(File.join(dir, "lsp/*.rb")).sort
    %w[support/json.rb view/escape.rb server/native.rb].each { |f| files << File.join(RUSP_HOME, "lib/rusp", f) }
    files << File.join(RUSP_HOME, "cli/stubs.rb") # (the quick fixes' templates)
    files.each { |f| s << f << " " << File.size(f).to_s << " " << File.mtime(f).to_i.to_s << "\n" if File.exist?(f) }
    s
  end

  # The language server's binary: the release's prebuilt rusp-lsp for this
  # platform, downloaded into the cache once per version by `rusp check
  # --fix` and checked against toolchain.json's sha256 (its messages on
  # stderr: stdout may be the editor's LSP channel); any other command
  # finds it missing and stops (toolchain_missing!). Only a clone of Rusp,
  # whose toolchain.json lists no assets, compiles it (lsp_compile). Dies
  # when it cannot be had.
  #: (String) -> String
  def self.need_lsp(why)
    tc = toolchain
    return lsp_compile(why) unless tc
    plat = toolchain_installer.platform
    asset = tc.lsp(plat)
    die("rusp lsp: this release has no prebuilt language server for #{plat.empty? ? RUBY_PLATFORM : plat}") if asset.nil?
    have = lsp_installed
    return have unless have.empty?
    unless $rusp_toolchain_fixing # (only `rusp check --fix` downloads, cli/toolchain.rb)
      if File.exist?("config/routes.rb") && File.exist?("Gemfile") && !gems_gemfile_names(Dir.pwd).include?("rusp_lsp")
        die("rusp lsp: the language server is not installed: add rusp_lsp to the Gemfile's development group, then run `rusp check --fix`")
      end
      toolchain_missing!("The language server (rusp-lsp #{RUSP_VERSION})")
    end
    dest = File.join(RUSP_CACHE_DIR, "lsp", "rusp-lsp-" + asset["sha256"].to_s[0, 16])
    bin = exe(File.join(dest, "rusp-lsp"))
    die("rusp lsp: the language server is not installed, and RUSP_NO_DOWNLOAD=1 refuses the download (rusp check --fix --from DIR installs it)") if toolchain_offline?
    out = $stdout
    begin
      $stdout = $stderr
      got = toolchain_installer::Setup.lsp!(tc, dest, why, RUSP_VERSION, from: $rusp_toolchain_from)
    rescue RuspInstaller::Error, SystemCallError => e
      $stdout = out
      die("rusp lsp: could not download the language server: #{e.message}\n#{toolchain_installer::Setup.fix_hint(e.message)}")
    ensure
      $stdout = out
    end
    die("rusp lsp: the language server did not install into #{dest}") if got.nil? || !File.file?(bin)
    bin
  end

  # The release's language server when it is already downloaded ("" when
  # not, or in a clone): nothing is fetched.
  #: () -> String
  def self.lsp_installed
    tc = toolchain
    return "" unless tc
    asset = tc.lsp(toolchain_installer.platform)
    return "" if asset.nil?
    bin = exe(File.join(RUSP_CACHE_DIR, "lsp", "rusp-lsp-" + asset["sha256"].to_s[0, 16], "rusp-lsp"))
    File.file?(bin) ? bin : ""
  end

  # A clone of Rusp (the framework's own development): the server compiled
  # with Spinel from gems/rusp_lsp into the cache, again when its sources,
  # the parts of Rusp it uses or the Spinel change.
  #: (String) -> String
  def self.lsp_compile(why)
    dir = lsp_gem_dir
    if dir.empty?
      die("rusp lsp is the rusp_lsp gem's: gem install rusp_lsp -v #{RUSP_VERSION} (its version is Rusp's),\n" \
          "and add it to the Gemfile's development group:\n\n  group :development do\n    gem \"rusp_lsp\"\n  end\n")
    end
    out_dir = File.join(RUSP_CACHE_DIR, "lsp")
    mkdir_p(out_dir)
    bin = File.join(out_dir, "rusp-lsp")
    stamp_file = bin + ".stamp"
    stamp = lsp_stamp(dir)
    if !File.exist?(bin) || !File.exist?(stamp_file) || File.read(stamp_file) != stamp
      STDERR.puts "rusp lsp: compiling the language server with Spinel (a clone of Rusp; #{why}) -> #{bin}"
      File.delete(bin) if File.exist?(bin) # a fresh file: macOS can SIGKILL a binary overwritten in place
      # (Spinel's output goes to stderr: stdout is the editor's LSP channel)
      log = bin + ".log"
      # (Windows: Rusp's POSIX headers first, as for an app: the server's C includes sys/epoll.h)
      pid = Process.spawn(spinel_bin, File.join(dir, "lsp.rb"), "-I", File.join(RUSP_HOME, "lib"), *(windows_host? ? [windows_cc] : []), "-o", bin, out: log, err: [:child, :out])
      Process.wait(pid)
      STDERR.puts File.read(log).lines.reject { |l| l.include?("inline RBS") }.join if File.exist?(log)
      die("rusp lsp: the language server did not compile (above)") unless File.exist?(bin)
      File.write(stamp_file, stamp)
    end
    bin
  end

  # `rusp lsp [--build | --check DIR [--time]]`: the server (need_lsp), run;
  # editors start it and speak LSP over stdin/stdout. --build prints its
  # path (a clone compiles it; the gem's is installed by `rusp check
  # --fix`; in an app whose Gemfile has no rusp_lsp, nothing).
  #: (Array[String]) -> void
  def self.run_lsp(args)
    if args.include?("--build")
      if File.exist?("Gemfile") && File.exist?("config/routes.rb") && !gems_gemfile_names(Dir.pwd).include?("rusp_lsp")
        say "rusp lsp: the Gemfile has no rusp_lsp: nothing to install"
        return
      end
      say need_lsp("rusp lsp --build")
      return
    end
    bin = need_lsp("the editor's language server")
    run = [bin, "--cli", RUSP_CLI, "--spinel", spinel_bin, "--home", RUSP_HOME, "--version", RUSP_VERSION, "--cache", File.join(RUSP_CACHE_DIR, "lsp")]
    RuspLspLaunch.record(run) if toolchain # (a release's server: the next start execs it at once, cli/lsp_launch.rb)
    exec(*run, *args)
  end

  # `rusp server`'s children: the app (its process group is the
  # terminal's, so Ctrl-C reaches it too) and the frontend's dev server
  # (a process group of its own: Vite's workers go with it). INT or TERM
  # stops both and exits.
  $rusp_cli_stop = false
  $rusp_cli_vite_pid = 0
  $rusp_cli_vite_restart_at = 0.0

  def self.dev_frontend_start
    trap("INT") { $rusp_cli_stop = true }
    trap("TERM") { $rusp_cli_stop = true }
    frontend_dev_env
    $rusp_cli_vite_pid = frontend_dev_start
    status("frontend", "Vite dev server at #{ENV["RUSP_VITE_DEV_SERVER"]} (pid #{$rusp_cli_vite_pid})") if $rusp_cli_vite_pid > 0
    $rusp_cli_tailwind_pid = tailwind_watch_start # (cli/tailwind.rb)
    status("tailwind", "watching #{tailwind_input[0]} (pid #{$rusp_cli_tailwind_pid})") if $rusp_cli_tailwind_pid > 0
  end

  # Restarts the frontend's dev server if it died (after a second).
  def self.dev_frontend_supervise
    vp = $rusp_cli_vite_pid
    if vp > 0
      done = Process.wait(vp, Process::WNOHANG)
      return if done.nil?
      status("frontend", "dev server exited; restarting it")
      $rusp_cli_vite_pid = 0
      $rusp_cli_vite_restart_at = Time.now.to_f + 1.0
      return
    end
    return if $rusp_cli_vite_restart_at == 0.0 || Time.now.to_f < $rusp_cli_vite_restart_at
    $rusp_cli_vite_restart_at = 0.0
    $rusp_cli_vite_pid = frontend_dev_start
  end

  #: (Integer) -> void
  def self.dev_stop_if_asked(app_pid)
    return unless $rusp_cli_stop
    say "\n    stopping  the app#{$rusp_cli_vite_pid > 0 ? " and the frontend's dev server" : ""}"
    stop_group($rusp_cli_vite_pid)
    stop_group($rusp_cli_tailwind_pid)
    stop_child(app_pid)
    stop_child($rusp_cli_dev_check_pid) # (cli/devloop.rb)
    exit(0)
  end

  # Fluxpinel: RUSP_INTERPRETER, else beside the spinel being used, else "".
  #: () -> String
  def self.dev_interpreter
    e = ENV["RUSP_INTERPRETER"].to_s
    return e if !e.empty? && File.exist?(e)
    dir = File.dirname(spinel_bin)
    [exe(File.join(dir, "bin/fluxpinel")), exe(File.join(dir, "fluxpinel/build/fluxpinel"))].each do |f|
      return f if File.exist?(f)
    end
    ""
  end

  # Every watched file with its modification time, as one String: any
  # edit, new file or deleted file changes it.
  #: () -> String
  def self.dev_stamp
    s = +""
    ["app/**/*", "config/**/*", "db/migrate/*", "db/*_migrate/*", "db/seeds.rb", "lib/**/*", "public/**/*", "vendor/javascript/**/*"].each do |pat|
      Dir.glob(pat).sort.each do |f|
        next if File.directory?(f)
        s << f << " " << File.mtime(f).to_f.to_s << "\n"
      end
    end
    embed_entries.each { |e| s << e[1].to_s << " " << File.mtime(e[1].to_s).to_f.to_s << "\n" } # Rusp.embed_files
    s
  end

  # The tests' files and times: a save there is checked (the checks cover
  # test/) but reloads nothing, as the app does not run them.
  #: () -> String
  def self.dev_test_stamp
    s = +""
    Dir.glob("test/**/*.rb").sort.each { |f| s << f << " " << File.mtime(f).to_f.to_s << "\n" }
    s
  end

  # Runs the app with `args` on Fluxpinel (the db: tasks, routes, config...).
  def self.run_app(args)
    dev_exec(dev_program("app"), args)
  end

  # ---- development commands: the app on Fluxpinel, nothing compiled --------------

  # Only `rusp build` compiles the app. The server, the console, the db:
  # tasks, runner, routes, config, test and the other development commands
  # run the app's Ruby on Fluxpinel, Spinel's interpreter, as written by
  # `rusp build --sources` (about a second): they start in seconds.
  $rusp_cli_verbose = false
  $rusp_cli_interpreted = false

  # Fluxpinel, which the development commands run the app on; without it
  # they stop with how to install it.
  #: () -> String
  def self.dev_runner
    # (a missing adapter gem stops the command before anything is downloaded)
    require_adapter_gems(app_db_families) if File.exist?("config/routes.rb") && !$rusp_cli_check
    need_spinel(cli_command_name) # Spinel ships Fluxpinel (cli/toolchain.rb)
    interp = dev_interpreter
    why = interp.empty? ? "" : RuspLoad.problem(interp) # run once: does it load here?
    die("Fluxpinel (#{interp}) does not start on this machine:\n  " + why.gsub("\n", "\n  ")) unless why.empty?
    return interp unless interp.empty?
    die("this command runs the app on Spinel's interpreter, Fluxpinel, which is not installed.\n" \
        "  `rusp check --fix` installs it with Spinel (or: cd #{File.dirname(spinel_bin)} && make fluxpinel; or set RUSP_INTERPRETER).\n" \
        "  Only `rusp build` compiles the app.")
    ""
  end

  # The interpreter's environment: Rusp's SQLite as a shared library (its
  # FFI opens it by name), RUSP_INTERPRETER (the server re-runs itself
  # with it on a reload), and FLUXPINEL_CACHE, where Fluxpinel keeps the
  # framework's C compiled: one directory per interpreter binary and Rusp
  # version (toolchain_identity), so another Fluxpinel -- even one built
  # from the same Spinel revision -- never loads objects compiled for a
  # different one. A FLUXPINEL_CACHE already set is left as it is.
  #: (String) -> void
  def self.interpreter_env(interp)
    sq = sqlite_dir
    if app_uses_sqlite?
      die("could not compile SQLite as a shared library (see above)") unless build_sqlite("shared")
    else
      # PostgreSQL or MySQL only: the stand-in answers the binding's calls
      die("could not compile vendor/sqlite/stub.c (see above)") unless build_sqlite("stub shared")
      sq = File.join(sq, "stub")
    end
    ENV["DYLD_LIBRARY_PATH"] = sq
    ENV["LD_LIBRARY_PATH"] = sq
    ENV["PATH"] = sq + File::PATH_SEPARATOR + ENV["PATH"].to_s if windows_host? # (Windows finds a DLL on PATH)
    ENV["RUSP_INTERPRETER"] = interp
    # The collector's settings a compiled program gets from its first C
    # constructor (lib/rusp/server/memory.rb), which a program on the
    # interpreter runs too late: a full collection every second cycle, the
    # first one at 2 MB (a worker under `rusp server` held a fifth less).
    # An operator's own setting wins.
    ENV["SPINEL_GC_FULL_INTERVAL"] = "2" if ENV["SPINEL_GC_FULL_INTERVAL"].to_s.empty?
    ENV["SPINEL_GC_THRESHOLD_KB"] = "2048" if ENV["SPINEL_GC_THRESHOLD_KB"].to_s.empty?
    if ENV["FLUXPINEL_CACHE"].to_s.empty?
      ENV["FLUXPINEL_CACHE"] = fluxpinel_cache_dir(interp) # (Fluxpinel makes it, 0700)
      unless Dir.exist?(ENV["FLUXPINEL_CACHE"].to_s)
        # The first run compiles the framework's C for this interpreter: the
        # gem leaves that to `rusp check --fix` (fluxpinel_warm), which says
        # so; a clone compiles it here.
        toolchain_missing!("Rusp's C for Fluxpinel (compiled once per Rusp and Spinel version)") if toolchain && !$rusp_toolchain_fixing
        status("fluxpinel", "compiling Rusp's C for this interpreter, once per Rusp and Spinel version (a minute or more)") unless $rusp_nested
      end
    end
  end

  # Where Fluxpinel `interp` keeps Rusp's C compiled for it, when
  # FLUXPINEL_CACHE is not set: one directory per interpreter binary and
  # Rusp version under the Rusp cache.
  #: (String) -> String
  def self.fluxpinel_cache_dir(interp)
    key = Rusp::Digest::SHA256.hexdigest(toolchain_identity(interp) + "\n" + RUSP_VERSION)[0, 16].to_s
    File.join(RUSP_CACHE_DIR, "fluxpinel", key)
  end

  # A compiler's or interpreter's identity for cache keys: its path, size
  # and modification time (a rebuild or another binary is another key).
  #: (String) -> String
  def self.toolchain_identity(bin)
    return bin + " missing" unless File.file?(bin)
    bin + " " + File.size(bin).to_s + " " + File.mtime(bin).to_i.to_s
  end

  # The command line that runs the app in development: [fluxpinel, script]
  # (mode "app": tmp/rusp/main.rb; "runner": tmp/rusp/runner_main.rb; "test":
  # tmp/rusp/test_main.rb).
  #: (String) -> Array[String]
  def self.dev_program(mode)
    return [build("app", true)] if (mode == "app" || mode == "db") && dev_compiled? # (Windows without Fluxpinel)
    interp = dev_runner
    interpreter_env(interp)
    # The db: tasks' sources are written again only when something they are
    # written from changed (db_sources_stamp): a db: task in a row runs on
    # the ones already there.
    stamp = mode == "db" ? db_sources_stamp : ""
    stamp_file = File.join(gen_dir, "db_main.stamp")
    if mode == "db" && File.exist?("#{gen_dir}/db_main.rb") && File.exist?(stamp_file) && File.read(stamp_file) == stamp
      return [interp, File.join(Dir.pwd, "#{gen_dir}/db_main.rb")]
    end
    File.delete(stamp_file) if mode == "db" && File.exist?(stamp_file)
    # The app's sources as `rusp server` writes them, and under the same
    # stamp (cli/devloop.rb): written again only when something they come
    # from changed, so routes, runner, console and config in a row start
    # on the ones already there.
    return [interp, File.join(Dir.pwd, "#{gen_dir}/main.rb")] if mode == "app" && dev_sources_fresh?
    app_stamp = mode == "app" ? dev_sources_stamp : "" # (before the build: a file saved during it gives another stamp)
    what = mode == "db" ? "models, migrations" : "views, routes, models"
    script = with_spinner("Writing the app's Ruby for Fluxpinel (#{what})") { build(mode, mode == "app" || mode == "db", false) }
    File.write(stamp_file, stamp) if mode == "db"
    File.write(DEV_SOURCES_STAMP, app_stamp) if mode == "app"
    [interp, File.join(Dir.pwd, script)]
  end

  # rusp build --interpreted [--dev]: the release program (production
  # defaults, the features the app uses switched on in Ruby instead of by
  # -D), or with --dev the development build's, as Ruby for Fluxpinel,
  # nothing compiled, and tmp/rusp/interpreter.env: the interpreter, the
  # program, then the settings it runs with, one per line. Rusp's own test
  # suites run an app's behaviour on it (docs/tooling.md#tiers-and-the-build-cache).
  #: (bool) -> void
  def self.build_interpreted(dev)
    interp = dev_runner
    interpreter_env(interp)
    script = build("app", dev, false)
    env = %w[DYLD_LIBRARY_PATH LD_LIBRARY_PATH RUSP_INTERPRETER FLUXPINEL_CACHE SPINEL_GC_FULL_INTERVAL SPINEL_GC_THRESHOLD_KB].map { |k| "#{k}=#{ENV[k]}" }
    File.write(File.join(gen_dir, "interpreter.env"), "#{interp}\n#{File.join(Dir.pwd, script)}\n#{env.join("\n")}\n")
    status("fluxpinel", "#{script}: the #{dev ? "development" : "release"} program, to run on #{interp} (#{gen_dir}/interpreter.env)")
  end

  # What the db: tasks' sources are written from, as a digest: the app's
  # files (app/, config/, db/ but its databases, lib/, public/,
  # vendor/javascript, the Gemfile, rusp.lock, .env) and Rusp's own (cli/,
  # lib/) with their sizes and times, and the RUSP_ and DATABASE_
  # settings (but those that change on every command). Any change gives
  # another digest; no setting's value is written anywhere.
  DB_STAMP_VOLATILE = %w[RUSP_STARTED_AT RUSP_CLI_REPORT RUSP_NESTED RUSP_TOOLCHAIN_FIX RUSP_TRACE RUSP_ADMIN_CREATE_PASSWORD RUSP_CONSOLE_ENV RUSP_CONSOLE_ARGV].freeze

  #: () -> String
  def self.db_sources_stamp
    s = +"#{RUSP_VERSION} #{RUSP_HOME}\n"
    ENV.keys.sort.each do |k|
      next unless k.start_with?("RUSP_") || k.start_with?("DATABASE_")
      s << k << "=" << ENV[k].to_s << "\n" unless DB_STAMP_VOLATILE.include?(k)
    end
    files = Dir.glob("{app,config,db,lib,public,vendor/javascript}/**/*") + Dir.glob("{Gemfile,Gemfile.lock,rusp.lock,.env,.env.*}")
    files.sort.each do |f|
      next if f.start_with?("db/") && f.match?(/\.(sqlite3?|db)(-wal|-shm|-journal)?\z/)
      next unless File.file?(f)
      s << f << " " << File.size(f).to_s << " " << File.mtime(f).to_f.to_s << "\n"
    end
    Dir.glob(File.join(RUSP_HOME, "{cli,lib}/**/*.{rb,js,css,svg}")).sort.each do |f|
      s << f << " " << File.mtime(f).to_f.to_s << "\n"
    end
    Rusp::Digest::SHA256.hexdigest(s).to_s
  end

  # The app's command on the interpreter, waited for (not exec'd: the
  # command's time is said when it ends, cli/ui.rb), exiting with its
  # status. Ctrl-C reaches the interpreter (the terminal's process group);
  # this process waits for it to finish.
  #: (Array[String], Array[String]) -> void
  def self.dev_exec(prog, args)
    ENV["RUSP_CLI_REPORT"] = "1" # (an app error: Rusp::CliReport)
    pid = Process.spawn([prog[0], prog[0]], *(prog[1..].to_a + args))
    trap("INT") { nil }
    trap("TERM") { Process.kill(windows_host? ? "KILL" : "TERM", pid) rescue nil } # (Windows: no TERM to send)
    _, st = Process.wait2(pid)
    exit(st.exitstatus || 128 + st.termsig.to_i)
  end

  # argv without --verbose, which the rusp command itself reads (Spinel's
  # warnings about Rusp's own code: spinel_line_shown?), noted in
  # $rusp_cli_verbose. It stays for the commands whose own option it is.
  #: (Array[String]) -> Array[String]
  def self.take_cli_flags(argv)
    cmd = argv[0].to_s
    $rusp_cli_verbose = argv.include?("--verbose")
    ENV["RUSP_TRACE"] = "1" if argv.include?("--trace") # an app error's raw backtrace (lib/rusp/support/cli_report.rb)
    argv = argv.reject { |a| a == "--trace" }
    keep_verbose = ["test", "t", "gems:check", "runner", "r", "lsp"].include?(cmd)
    argv.reject { |a| a == "--verbose" && !keep_verbose }
  end

  def self.usage
    say "Rusp #{RUSP_VERSION} -- full-stack web apps compiled to one native binary by Spinel."
    say ""
    heading "Usage:"
    say "  rusp COMMAND [options]"
    usage_section("The most common commands are:", [
      ["new NAME [--api] [--database=DB]", "create an app (--api: JSON backend; DB: sqlite3, postgresql, mysql)"],
      ["generate KIND NAME ...", "scaffold model controller api channel migration mailer job (alias: g)"],
      ["server [-p PORT] [-b HOST] [-e ENV] [-d]", "run on Fluxpinel in development, reloading on save (alias: s)"],
      ["test [FILE[:LINE]] [-n NAME]", "run the app's tests, on Fluxpinel (alias: t)"],
      ["console [ENV] [--sandbox]", "IRB with the app's models, on Fluxpinel (gem rusp_console; alias: c)"],
      ["build", "compile to bin/<app>: release, whole program, one file to deploy"],
      ["check [--fix] [--json] [--deep]", "toolchain and app: every problem with its fix (--deep: Spinel's analysis too)"]
    ])
    usage_section("App:", [
      ["destroy KIND NAME", "undo a generator (alias: d)"],
      ["generate admin [MODEL]", "admin panel at /admin for your models (app/admin)"],
      ["admin:create EMAIL [--password PW]", "the first admin (a superuser) for /admin"],
      ["convert APP NEW_APP [--force]", "an existing app (conventional layout) as a Rusp app in NEW_APP"],
      ["routes [-g PATTERN] [-c CTRL] [-E] [-u]", "list routes (unused_routes: actions that are missing)"],
      ["runner 'CODE' | SCRIPT.rb", "run code against the app (alias: r)"],
      ["tasks | task NAME", "lib/tasks/*.rake: list them, run one (also rusp NAME)"],
      ["config [ENV]", "settings of config/environments/ENV.rb, and their sources"],
      ["credentials:edit | credentials:show", "encrypted secrets (config/credentials.yml.enc; -e ENV)"],
      ["features [ :enable NAME [SCOPE] ]", "feature flags"],
      ["openapi", "the API's OpenAPI document (Rusp.openapi)"],
      ["about | notes | stats | secret", "the app's environment, TODO comments, code statistics, a secret"],
      ["middleware | initializers | boot", "Rusp.use lines, configuration load order, boot without serving"],
      ["time:zones [CC] | log:clear | tmp:clear", "zone names, truncate log/*.log, empty tmp/ caches"]
    ])
    usage_section("Database:", [
      ["db:migrate | db:rollback [STEP=n]", "apply / undo migrations"],
      ["db:seed | db:reset | db:status", "seeds, rebuild the database, migration status"],
      ["dbconsole", "the database's shell: sqlite3, psql, mysql (alias: db)"]
    ])
    usage_section("Build and deploy:", [
      ["build APP.rb [-o OUT]", "compile a single-file app (default build/APP)"],
      ["build --report", "build, then the size Rusp, the app and each gem add"],
      ["export DIR [--base /PATH]", "write the app out as a static site (GitHub Pages)"],
      ["down [--secret S] | up", "maintenance mode (503 page, bypass secret)"],
      ["supervisor", "the running server's supervision tree (bin/<app> supervisor)"]
    ])
    usage_section("Toolchain:", [
      ["gems:check [--verbose] [--fast]", "which of the Gemfile's gems Spinel compiles (and why not)"],
      ["spinel:install [REV]", "build the app's locked Spinel (rusp.lock) into ~/.cache/rusp/spinel"],
      ["spinel:update [REV]", "move rusp.lock to another Spinel, rebuild and test"],
      ["doctor", "the same as rusp check"],
      ["integrations", "the integrations installed (S3, GCS, Redis...) and those the app uses"],
      ["lint [--fix] [--json] [PATH...]", "problems found before a compile (gem rusp_linter)"],
      ["lsp", "the language server editors start (gem rusp_lsp)"],
      ["version", "the Rusp version and the Spinel it is verified with (also -v)"]
    ])
    say ""
    say "All commands can be run with -h (or --help) for more information: rusp help COMMAND."
    say "Field types: string text integer float boolean datetime references"
  end

  # "rusp server", "rusp build"...: the command running (what a download is for).
  $rusp_cli_cmd = ""

  def self.cli_command_name
    { "s" => "server", "c" => "console", "t" => "test", "r" => "runner", "g" => "generate", "d" => "destroy" }.each do |k, v|
      return "rusp #{v}" if $rusp_cli_cmd == k
    end
    $rusp_cli_cmd.empty? ? "rusp" : "rusp #{$rusp_cli_cmd}"
  end

  # How this command runs itself again (rusp server, rusp check, rusp
  # convert, the gem probe): this Ruby and the launcher, so no shebang or
  # executable bit is needed.
  #: () -> Array[String]
  def self.self_command
    ENV["RUSP_NESTED"] = "1" # (the command run says nothing of its time: this one does)
    [RbConfig.ruby, RUSP_CLI]
  end

  def self.main(argv)
    die("this rusp command runs through the rusp launcher (it sets RUSP_HOME); run `rusp`") if RUSP_HOME.empty?
    argv = RuspAppRoot.enter(argv.map(&:to_s)) # from a folder inside the app: its root (cli/app_root.rb)
    $rusp_cli_cmd = argv[0].to_s
    at_exit { say_time($!.nil? || ($!.is_a?(SystemExit) && $!.success?)) } # how long it took (cli/ui.rb)
    $rusp_cli_export = false # `rusp export`: the exporter is compiled in (services_used)
    argv = take_cli_flags(argv.map(&:to_s)) # --verbose
    cmd = argv[0].to_s
    if argv.include?("--help") || argv.include?("-h")
      help(cmd)
      return
    end
    case cmd
    when "new"
      argv = new_options(argv) # -d X, --skip-*, -j... -> what follows reads (cli/commands.rb)
      die("usage: rusp new NAME [--api] [--database=sqlite3|postgresql|mysql]") if argv[1].nil?
      $rusp_cli_new_database = argv.find { |a| a.start_with?("--database=") }.to_s.delete_prefix("--database=")
      if argv.include?("--api")
        new_api_app(argv[1].to_s)
      else
        new_app(argv[1].to_s)
      end
      new_finish
    when "convert", "migrate-from-rails"
      require_relative "convert" # (loaded by this command only)
      convert_command(argv[1..].to_a.map(&:to_s)) # cli/convert.rb
    when "generate", "g"
      at_exit { gen_conflicts_report if $!.nil? }
      kind = argv[1].to_s
      name = argv[2].to_s
      rest = gen_options(argv[3..].to_a.map(&:to_s)) # --skip-routes, --no-test-framework, --parent... (cli/commands.rb)
      return say("rusp generate #{kind}: #{gen_pointer_line(kind)}") unless gen_pointer_line(kind).empty?
      return gen_application_record if kind == "application_record" || kind == "active_record:application_record"
      # (the routes mount the gem's engine; --full writes its controllers and views into the app instead)
      return (argv.include?("--full") ? gen_authentication : gen_authentication_mount) if kind == "authentication"
      return gen_auth_views(argv[2..].to_a.map(&:to_s).reject { |a| a.start_with?("-") }) if kind == "auth:views"
      return gen_auth_controllers(argv[2..].to_a.map(&:to_s).reject { |a| a.start_with?("-") }) if kind == "auth:controllers"
      return gen_oauth(argv[2..].to_a.map(&:to_s)) if kind == "oauth"
      gen_check_name!("generate", kind, name) unless name.empty? || %w[pwa offline].include?(kind) # (cli/commands.rb)
      return gen_admin(name) if kind == "admin"
      return gen_pwa if kind == "pwa" || kind == "offline" # cli/offline.rb
      die("usage: rusp generate KIND NAME ... (rusp generate --help)") if name.empty?
      case kind
      when "scaffold" then gen_scaffold(name, parse_fields(rest))
      when "model" then gen_model(name, parse_fields(rest))
      when "controller" then gen_controller(name, rest)
      when "channel" then gen_channel(name, rest)
      when "api" then gen_api(name, parse_fields(rest))
      when "migration" then gen_migration(name, parse_fields(rest))
      when "mailer" then gen_mailer(name, rest)
      when "job" then gen_job(name)
      when "task" then compat_gen_task(name, rest) # lib/tasks/NAME.rake (cli/compat.rb)
      else
        die("unknown generator #{kind} (rusp generate --help)") unless gen_more(kind, name, rest)
      end
    when "destroy", "d"
      return destroy_extra("application_record", "") if argv[1].to_s.end_with?("application_record")
      die("usage: rusp destroy KIND NAME (rusp destroy --help)") if argv[2].nil?
      # (a name an older Rusp generated files for is still removed)
      gen_check_name!("destroy", argv[1].to_s, argv[2].to_s) if Dir.glob("{app,test,db/migrate}/**/*#{underscore(argv[2].to_s)}*").empty?
      return destroy_admin(argv[2].to_s) if argv[1].to_s == "admin"
      destroy(argv[1].to_s, argv[2].to_s, argv[3..].to_a)
    when "admin:create", "createsuperuser"
      admin_create(argv[1..].to_a.map(&:to_s)) # cli/modules.rb
    when "build"
      $rusp_build_verbose = $rusp_cli_verbose || argv.include?("-v") # Spinel's own output too (cli/ui.rb; take_cli_flags took --verbose)
      argv = argv.reject { |a| a == "--verbose" || a == "-v" }
      return gems_build_report(argv) if argv.include?("--report") # size per gem (cli/gems.rb)
      if argv[1].to_s.end_with?(".rb")
        o = argv.index("-o")
        build_single(argv[1].to_s, o ? argv[o + 1].to_s : "")
      elsif argv[1].to_s == "--dev"
        build("app", true) # a compiled development build
      elsif argv[1].to_s == "--sources"
        build("app", true, false) # what `rusp server` runs on every change: Ruby only, no compile
      elsif argv[1].to_s == "--interpreted"
        build_interpreted(argv.include?("--dev")) # the release (or development) program on Fluxpinel, nothing compiled
      elsif argv[1].to_s == "--views"
        compile_views # rusp server after a template edit: tmp/rusp/views.rb alone (cli/devloop.rb)
        compile_live(dashboard_compiled?("app", true)) if File.exist?("#{gen_dir}/live.rb") # and the live views' (tmp/rusp/live.rb)
      elsif argv[1].to_s == "--check"
        $rusp_cli_check = true # what `rusp check` runs: the build's steps, then with --deep spinel -c (cli/check.rb)
        $rusp_cli_check_deep = argv.include?("--deep")
        build
      else
        build
      end
    when "test", "t"
      run_tests(argv[1..].to_a)
    when "server", "s"
      ENV["RUSP_ENV"] = ENV["RUSP_ENV"] || "development"
      server_options(argv[1..].to_a)
      return server_daemon(argv[1..].to_a.map(&:to_s)) if $rusp_server_daemon # -d (cli/commands.rb)
      dev_server
    when "routes"
      routes_command(argv[1..].to_a.map(&:to_s)) # -g, -c, -E, -u (cli/commands.rb)
    when "config"
      ENV["RUSP_ENV"] = argv[1].to_s unless argv[1].to_s.empty?
      run_app(["config"])
    when "export"
      dir = argv[1].to_s
      die("usage: rusp export DIR [--base /PATH] (rusp export --help)") if dir.empty? || dir.start_with?("-")
      $rusp_cli_export = true
      bin = build
      args = ["export", File.expand_path(dir)] + argv[2..].to_a.map(&:to_s)
      exec([bin, bin], *args)
    when "db:migrate", "db:rollback", "db:seed", "db:reset", "db:status", "db:version", "db:prepare", "db:setup", "db:create", "db:drop",
         "db:schema:load", "db:schema:dump", "db:structure:dump", "db:migrate:status", "db:migrate:redo", "db:migrate:up", "db:migrate:down"
      dev_exec(dev_program("db"), argv) # the models and migrations, no gems (build's mode "db")
    when "dbconsole", "db"
      compat_dbconsole(dbconsole_options(argv[1..].to_a.map(&:to_s))) # the database's own shell (cli/compat.rb)
    when "runner", "r"
      run_runner(runner_options(argv[1..].to_a.map(&:to_s))) # -e ENV, - (cli/commands.rb)
    when "down", "up"
      maintenance(argv)
    when "supervisor"
      run_app(["supervisor"])
    when "openapi"
      run_app(["openapi"])
    when "features", "features:enable", "features:disable", "features:percentage", "features:forget"
      run_app(argv)
    when "console", "c"
      run_console(argv[1..].to_a)
    when "lint"
      run_lint(argv[1..].to_a.map(&:to_s))
    when "lsp"
      run_lsp(argv[1..].to_a.map(&:to_s))
    when "credentials:edit", "credentials:show", "credentials:diff", "credentials:fetch", "credentials:keys", "credentials:help"
      credentials_command(argv.map(&:to_s)) # cli/credentials.rb
    when "gems:check"
      gems_check_command(argv[1..].to_a)
    when "check"
      check_command(argv[1..].to_a) # cli/check.rb
    when "spinel:install"
      spinel_install_command(argv[1..].to_a)
    when "spinel:update"
      spinel_update_command(argv[1..].to_a)
    when "task"
      compat_run_task(argv[1..].to_a) # lib/tasks/*.rake (cli/compat.rb)
    when "tasks", "-T"
      compat_list_tasks
    when "doctor"
      check_command(argv[1..].to_a) # one command: rusp check (cli/check.rb)
    when "integrations"
      list_integrations
    when "help"
      help(argv[1].to_s)
    when "version", "-v", "--version"
      say "Rusp #{RUSP_VERSION} (verified with Spinel #{pinned_spinel[0, 12]})"
    else
      return compat_run_task(argv) if compat_task?(cmd) # `rusp shop:count` runs lib/tasks' shop:count
      return if more_command(argv.map(&:to_s)) # about, notes, stats... or the line saying what to use instead (cli/commands.rb)
      return usage if cmd.empty?
      die("unknown command `#{cmd}`\nRun `rusp --help` for the commands, `rusp help COMMAND` for one.")
    end
  end
end

# Rusp's tool gems' build-time halves (gems/rusp_<tool>/cli.rb), before cli/modules.rb, which calls what they register
require_relative "../gems/rusp_admin/cli" # the admin's build-time half and generator
require_relative "../gems/rusp_dashboard/cli"
require_relative "../gems/rusp_jobs/cli"
require_relative "../gems/rusp_mail/cli"
require_relative "../gems/rusp_auth/cli" # rusp generate authentication, the mounted engine
require_relative "features"
require_relative "generators"
require_relative "frontend"
require_relative "tailwind"
require_relative "environments"
require_relative "gems"
require_relative "lowering"
require_relative "runtime_names"
require_relative "rack"
require_relative "spinel_lock"
require_relative "check"
require_relative "load_problem"
require_relative "compat"
require_relative "integrations"
require_relative "commands"
require_relative "offline"
require_relative "credentials"
require_relative "modules"
require_relative "toolchain"
require_relative "live"
require_relative "jbuilder" # app/views/**/*.json.jbuilder (compile_views)

RuspCLI.main(ARGV)
