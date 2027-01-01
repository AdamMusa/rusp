# The background analysis: Spinel's front end over the whole program (what
# `rusp build` would compile), `rusp lint` over saved files and `rusp check`
# for the Gemfile. Each step is a child process; a new save cancels the
# running one and starts over after the debounce. Spinel runs on a copy of
# the app (tmp/rusp/lsp/<app>/), so it never touches the tmp/rusp/ a
# running `rusp server` uses.
module RuspLsp
  class Analysis
    attr_reader :diags #: Hash[String, Array[Diag]]
    attr_reader :types #: Hash[String, Array[TypeEntry]]
    attr_reader :lint_diags #: Hash[String, Array[Diag]]
    attr_reader :check_diags #: Hash[String, Array[Diag]]
    attr_accessor :log #: Array[String]

    #: (AppIndex, String, String, String) -> void
    def initialize(index, rusp_cli, spinel, rusp_home)
      @index = index
      root = index.root
      @root = root
      @cli = rusp_cli
      @spinel = spinel
      @rusp_home = rusp_home
      @shadow = File.join(root, "tmp/rusp/lsp", File.basename(root))
      # the same folders by their real paths: Spinel names files as the
      # build's require_relative lines do, from the real working directory
      # (/private/var/... for /var/... on macOS)
      @shadow_real = @shadow
      @root_real = real(root)
      @diags = { "" => [Diag.new(0, 0, 0, 0, 0, "", "")] }
      @diags.delete("")
      @types = { "" => [TypeEntry.new(0, 0, 0, 0)] }
      @types.delete("")
      @lint_diags = { "" => [Diag.new(0, 0, 0, 0, 0, "", "")] }
      @lint_diags.delete("")
      @check_diags = { "" => [Diag.new(0, 0, 0, 0, 0, "", "")] }
      @check_diags.delete("")
      @steps = Text.strs # what is left to run, in order
      @pid = 0
      @step = ""
      @deadline = -1.0
      @started = 0.0
      @lint_files = Text.strs
      @want_check = false
      @log = Text.strs
      @enabled = ENV["RUSP_LSP_SPINEL"].to_s != "0"
      @debounce = (ENV["RUSP_LSP_DEBOUNCE_MS"] || "400").to_i / 1000.0
      @has_lint = false
      @has_check = false
      @want_probe = false
      @check_all = false
      @has_rsync = File.exist?("/usr/bin/rsync") || File.exist?("/bin/rsync") || File.exist?("/usr/local/bin/rsync")
      @generation = 0
      @last_ms = 0
    end

    #: (String) -> String
    def real(path)
      File.exist?(path) ? File.realpath(path) : path
    rescue StandardError
      path
    end

    # Turned off or on by the editor's settings (rusp.spinelAnalysis).
    #: (bool) -> void
    def enabled=(v)
      @enabled = v
      cancel unless v
    end

    #: () -> bool
    def running?
      @pid > 0
    end

    #: () -> Integer
    def generation
      @generation
    end

    #: () -> Integer
    def last_ms
      @last_ms
    end

    # Which rusp commands this installation has (`rusp help lint` / `rusp
    # help check`): asked in the background, as the first steps of the
    # startup analysis, so the server answers the editor meanwhile.
    #: () -> void
    def probe_commands
      @want_probe = File.exist?(@cli)
    end

    #: () -> bool
    def lint?
      @has_lint
    end

    #: () -> bool
    def check?
      @has_check
    end

    # A save (or the first start): analyze again after the debounce.
    #: (String) -> void
    def request(saved)
      unless saved.empty?
        @lint_files << saved if saved.end_with?(".rb") && !@lint_files.include?(saved)
        @want_check = true if saved == "Gemfile" || saved == "Gemfile.lock"
      end
      cancel
      @deadline = now + @debounce
    end

    # The whole app once (at startup).
    #: () -> void
    def request_all
      @want_check = @has_check
      @check_all = true
      cancel
      @deadline = now + 0.05
    end

    #: () -> Float
    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Seconds until the next thing to do (nil: nothing pending).
    #: () -> Float
    def timeout
      return 0.1 if running?
      return -1.0 if @deadline < 0
      t = @deadline - now
      t < 0 ? 0.0 : t
    end

    #: () -> void
    def cancel
      return unless running?
      begin
        Process.kill("TERM", @pid)
        Process.wait(@pid)
      rescue StandardError
        nil
      end
      @log << "cancelled #{@step}"
      @want_probe = true if @step.start_with?("probe_") || @steps.include?("probe_check")
      @pid = 0
      @step = ""
      @steps.clear
    end

    # Starts what is due, reaps what finished. True when results changed.
    #: () -> bool
    def poll
      changed = false
      if running?
        got, status = Process.wait2(@pid, Process::WNOHANG)
        if got
          ok = status.nil? ? false : status.success?
          step = @step
          @pid = 0
          @step = ""
          changed = finish(step, ok)
          start_next
        end
      elsif @deadline >= 0 && now >= @deadline
        @deadline = -1.0
        @steps.clear
        if @want_probe
          @want_probe = false
          @steps << "probe_lint" << "probe_check"
        end
        if @enabled && File.exist?(@spinel)
          @steps << "copy" << "build" << "spinel"
        end
        @steps << "lint" if @has_lint && !@lint_files.empty?
        @steps << "check" if @has_check && @want_check
        @started = now
        start_next
      end
      changed
    end

    #: () -> void
    def start_next
      while (s = @steps.shift)
        return if start(s)
      end
    end

    #: (String) -> String
    def log_file(step)
      File.join(File.dirname(@shadow), step + ".log")
    end

    #: (String) -> bool
    def start(step)
      ["tmp", "tmp/rusp"].each { |d| Dir.mkdir(File.join(@root, d)) unless Dir.exist?(File.join(@root, d)) }
      Dir.mkdir(File.dirname(@shadow)) unless Dir.exist?(File.dirname(@shadow))
      Dir.mkdir(@shadow) unless Dir.exist?(@shadow)
      @shadow_real = real(@shadow)
      log = log_file(step)
      case step
      when "copy"
        unless @has_rsync
          @log << "rsync not found: Spinel's analysis is off"
          @steps.clear
          return false
        end
        argv = ["rsync", "-a", "--delete", "--exclude=/build", "--exclude=/bin", "--exclude=/tmp", "--exclude=/log",
                "--exclude=/storage", "--exclude=node_modules", "--exclude=/.git", "--exclude=*.sqlite3*",
                @root + "/", @shadow + "/"]
        @pid = Process.spawn(*argv, out: log, err: [:child, :out])
      when "build"
        @pid = Process.spawn({ "RUSP_ENV" => "development" }, @cli, "build", "--sources", chdir: @shadow, out: log, err: [:child, :out])
      when "spinel"
        main = File.join(@shadow, "tmp/rusp/main.rb")
        return false unless File.exist?(main)
        File.delete(File.join(@shadow, "tmp/rusp/main.types.json")) if File.exist?(File.join(@shadow, "tmp/rusp/main.types.json"))
        argv = [@spinel, "tmp/rusp/main.rb", "--emit-types", "-o", "tmp/rusp/main.types.json"]
        argv << "-I" << "lib" if Dir.exist?(File.join(@shadow, "lib"))
        @pid = Process.spawn(*argv, chdir: @shadow, out: log, err: [:child, :out])
      when "lint"
        files = @lint_files.dup
        @lint_files.clear
        @pid = Process.spawn(@cli, "lint", "--json", *files, chdir: @root, out: log, err: File.join(File.dirname(@shadow), "lint.err"))
      when "check"
        @want_check = false
        @pid = Process.spawn(@cli, "check", "--json", chdir: @root, out: log, err: File.join(File.dirname(@shadow), "check.err"))
      when "probe_lint", "probe_check"
        @pid = Process.spawn(@cli, "help", step.delete_prefix("probe_"), chdir: @root, out: log, err: [:child, :out])
      else
        return false
      end
      @step = step
      @log << "started #{step}"
      true
    rescue StandardError => e
      @log << "could not start #{step}: #{e.message}"
      false
    end

    #: (String, bool) -> bool
    def finish(step, ok)
      out = File.exist?(log_file(step)) ? File.read(log_file(step)) : ""
      out = out.scrub("?") unless out.valid_encoding?
      @log << "finished #{step} (#{ok ? "ok" : "failed"})"
      case step
      when "copy"
        @steps.clear unless ok
        false
      when "build"
        # the build's own refusals ("app/views/x.erb:3: unclosed <%"): file:line: message
        @diags.clear
        unless ok
          @steps.reject! { |s| s == "spinel" }
          build_failures(out)
          @generation += 1
          return true
        end
        false
      when "spinel"
        @diags.clear
        @types.clear
        apply_types(@index)
        apply_warnings(@index, out)
        @last_ms = ((now - @started) * 1000).to_i
        @generation += 1
        true
      when "lint"
        read_lint(out)
        true
      when "check"
        read_check(out)
        true
      when "probe_lint"
        @has_lint = out.include?("rusp lint [")
        false
      when "probe_check"
        @has_check = out.include?("rusp check [")
        if @has_check && @check_all
          @want_check = true
          @steps << "check" unless @steps.include?("check")
        end
        @check_all = false
        false
      else
        false
      end
    end

    # ---- mapping paths of the copy back to the app ---------------------------------

    # The app file of a path Spinel or the build names ("" when it is
    # Rusp's own or generated code no app file stands for); line: 1-based.
    #: (String) -> String
    def app_file(path)
      p = path
      [@shadow, @shadow_real, @root, @root_real].each do |pre|
        if p.start_with?(pre + "/")
          p = p.delete_prefix(pre + "/")
          break
        end
      end
      return "" if p.start_with?("/")
      if p.start_with?("tmp/rusp/") && !p.start_with?("tmp/rusp/main.rb") && p != "tmp/rusp/views.rb"
        orig = "app/" + p.delete_prefix("tmp/rusp/")
        return File.exist?(File.join(@root, orig)) ? orig : ""
      end
      return p if p == "tmp/rusp/views.rb"
      File.exist?(File.join(@root, p)) ? p : ""
    end

    # tmp/rusp/views.rb line -> [template file, method name], from the
    # compiled methods (def __v_posts_index...) and the app's templates.
    #: (Integer) -> Array[String]
    def view_at(line)
      out = Text.strs
      vf = File.join(@shadow, "tmp/rusp/views.rb")
      return out unless File.exist?(vf)
      lines = Text.lines(File.read(vf))
      i = line - 1
      i = lines.length - 1 if i >= lines.length
      while i >= 0
        l = lines[i].to_s
        if l.start_with?("  def ")
          # the method the line is in: a compiled template, or the build's own dispatch
          m = l.match(/\A  def (__[vpl]\w*?)_(\w+)\(/)
          out << m[1].to_s << m[2].to_s unless m.nil?
          return out
        end
        i -= 1
      end
      out
    end

    # The template a compiled view method came from.
    #: (AppIndex, String, String) -> String
    def template_for(index, prefix, suffix)
      list = prefix.start_with?("__l") ? index.layouts : (prefix.start_with?("__p") ? index.partials : index.views)
      list.each do |k, v|
        return v.file if k.gsub(/[^a-zA-Z0-9]/, "_") == suffix
      end
      ""
    end

    #: (AppIndex, String, Integer, Integer, Integer, Integer, Integer, String, String) -> void
    def add_mapped(index, file, line, col, end_line, end_col, severity, message, code)
      rel = app_file(file)
      return if rel.empty?
      l = line - 1
      c = col
      el = end_line - 1
      ec = end_col
      if rel == "tmp/rusp/views.rb"
        return if code == "spinel/widened" # the compiled method's own slots, not the template's code
        v = view_at(line)
        return if v.empty?
        rel = template_for(index, v[0], v[1])
        return if rel.empty?
        # the line in the template: where the name the message quotes appears
        pos = locate(index.text(rel), message)
        l = pos[0]
        c = pos[1]
        el = l
        ec = pos[2]
      elsif c == 0 && (el <= l) && ec <= 0
        tl = Text.lines(index.text(rel))[l].to_s
        w = quoted_name(message)
        at_i = w.empty? ? nil : tl.index(/(?<![\w])#{Regexp.escape(w)}(?![\w])/)
        if at_i
          c = at_i
          ec = at_i + w.length
        else
          c = Text.indent(tl)
          ec = tl.length
        end
        el = l
      end
      ec = c + 1 if el == l && ec <= c
      d = Diag.new(l, c, el, ec, severity, message, code)
      d.source = "spinel"
      (@diags[rel] ||= [d].first(0)) << d
    end

    # The name a message quotes: 'lenght', `Foo`, "constant Foo".
    #: (String) -> String
    def quoted_name(msg)
      if (m = msg.match(/['`]([^'`]+)['`]/))
        return m[1].to_s.sub(/\A.*[#.]/, "")
      end
      if (m = msg.match(/constant ([A-Z][\w:]*)/))
        return m[1].to_s
      end
      ""
    end

    # [line, col, end col] of the first <% %> code naming the quoted name.
    #: (String, String) -> Array[Integer]
    def locate(text, message)
      w = quoted_name(message)
      lines = Text.lines(text)
      unless w.empty?
        Spans.erb(lines).each do |sp|
          i = sp.blank.index(/(?<![\w])#{Regexp.escape(w)}(?![\w])/)
          return [sp.line, sp.col + i, sp.col + i + w.length] unless i.nil?
        end
      end
      [0, 0, lines[0].to_s.length]
    end

    # ---- reading results -------------------------------------------------------------

    #: (String) -> void
    def build_failures(out)
      out.each_line do |raw|
        l = raw.chomp
        m = l.match(/\A(?:rusp: )?((?:app|config|db|lib)\/[^:\s]+):(\d+):\s*(.*)\z/)
        next if m.nil?
        rel = m[1].to_s
        d = Diag.new(m[2].to_s.to_i - 1, 0, m[2].to_s.to_i - 1, 200, Diag::ERROR, m[3].to_s, "rusp/build")
        d.source = "rusp build"
        (@diags[rel] ||= [d].first(0)) << d
      end
    end

    # Spinel's types file: one JSON object per line; only lines naming an
    # app file are parsed (the framework's positions are skipped unread).
    #: (AppIndex) -> void
    def apply_types(index)
      path = File.join(@shadow, "tmp/rusp/main.types.json")
      return unless File.exist?(path)
      section = ""
      File.foreach(path) do |raw|
        s = raw.strip
        if s.start_with?("\"types\"")
          section = "types"
          next
        elsif s.start_with?("\"diagnostics\"")
          section = "diagnostics"
          next
        elsif s.start_with?("\"codegen\"")
          section = "codegen"
          next
        end
        next if section == "codegen" || !s.start_with?("{\"file\"")
        next if s.include?(@rusp_home + "/lib/")
        s = s.delete_suffix(",")
        h = Rusp::JSON.parse(s)
        next unless h.is_a?(Hash)
        file = h["file"].to_s
        if section == "diagnostics"
          sev = h["severity"].to_s == "error" ? Diag::ERROR : Diag::WARNING
          code = "spinel"
          unless h["slot"].nil?
            # a slot that widened to untyped: a performance hint, not a mistake
            sev = Diag::HINT
            code = "spinel/widened"
          end
          add_mapped(index, file, h["line"].to_i, h["col"].to_i, (h["end_line"] || h["line"]).to_i, (h["end_col"] || 0).to_i, sev, h["message"].to_s, code)
          next
        end
        rel = app_file(file)
        next if rel.empty? || rel == "tmp/rusp/views.rb"
        te = TypeEntry.new(h["line"].to_i - 1, h["col"].to_i, h["end_line"].to_i - 1, h["end_col"].to_i)
        te.name = h["name"].to_s
        te.kind = h["kind"].to_s
        te.rbs = h["rbs"].to_s
        te.signature = h["signature"].to_s
        te.owner = h["owner"].to_s
        (@types[rel] ||= [te].first(0)) << te
      end
    end

    # Warnings Spinel writes but does not put in the types file:
    # "spinel: FILE:LINE: warning: MSG" and "warning: FILE:LINE: MSG".
    #: (AppIndex, String) -> void
    def apply_warnings(index, out)
      out.each_line do |raw|
        l = raw.chomp
        m = l.match(/\A(?:spinel: )?(?:warning: )?([^:\s][^:]*\.rb):(\d+)(?::(\d+))?: (warning: )?(.*)\z/)
        next if m.nil?
        msg = m[5].to_s
        next if msg.include?("inline RBS") || msg.include?("syntax errors found")
        sev = m[4].to_s.empty? && !l.start_with?("warning:") ? Diag::ERROR : Diag::WARNING
        # refusals are in the types file with their columns; take the warnings only
        next if sev == Diag::ERROR
        add_mapped(index, m[1].to_s, m[2].to_s.to_i, m[3].to_s.to_i, m[2].to_s.to_i, 0, sev, msg, "spinel")
      end
    end

    # `rusp lint --json`: {"findings": [{"file","line","rule","severity","message"}]}.
    #: (String) -> void
    def read_lint(out)
      i = out.index("{")
      return if i.nil?
      h = Rusp::JSON.parse(out[i, out.length - i].to_s)
      return unless h.is_a?(Hash)
      list = h["findings"]
      return unless list.is_a?(Array)
      @lint_diags.clear
      list.each do |f|
        next unless f.is_a?(Hash)
        rel = f["file"].to_s
        ln = f["line"].to_i - 1
        d = Diag.new(ln, 0, ln, 400, f["severity"].to_s == "error" ? Diag::ERROR : Diag::WARNING, f["message"].to_s, f["rule"].to_s)
        d.source = "rusp lint"
        (@lint_diags[rel] ||= [d].first(0)) << d
      end
    rescue StandardError => e
      @log << "rusp lint output not read: #{e.message}"
    end

    # `rusp check --json`: problems with category, file, line, gem, message, fix.
    #: (String) -> void
    def read_check(out)
      i = out.index("{")
      return if i.nil?
      h = Rusp::JSON.parse(out[i, out.length - i].to_s)
      return unless h.is_a?(Hash)
      @check_diags.clear
      %w[problems warnings].each do |k|
        list = h[k]
        next unless list.is_a?(Array)
        list.each do |p|
          next unless p.is_a?(Hash)
          next if p["category"].to_s == "code" # Spinel's own refusals: the analysis reports them
          rel = p["file"].to_s
          rel = "Gemfile" if rel.empty? && !p["gem"].to_s.empty?
          next if rel.empty?
          ln = p["line"].to_s.to_i - 1
          ln = gem_line(p["gem"].to_s) if ln < 0 && rel == "Gemfile"
          ln = 0 if ln < 0
          msg = p["message"].to_s
          msg += " (fix: #{p["fix"]})" unless p["fix"].to_s.empty?
          d = Diag.new(ln, 0, ln, 400, k == "problems" ? Diag::ERROR : Diag::WARNING, msg, "rusp check/" + p["category"].to_s)
          d.source = "rusp check"
          (@check_diags[rel] ||= [d].first(0)) << d
        end
      end
    rescue StandardError => e
      @log << "rusp check output not read: #{e.message}"
    end

    #: (String) -> Integer
    def gem_line(g)
      return -1 if g.empty? || !File.exist?(File.join(@root, "Gemfile"))
      File.read(File.join(@root, "Gemfile")).split("\n").each_with_index do |l, i|
        return i if l.match?(/\A\s*gem\s+["']#{Regexp.escape(g)}["']/)
      end
      -1
    end
  end
end
