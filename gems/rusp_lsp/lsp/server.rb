# The language server: JSON-RPC 2.0 over stdin/stdout with LSP's
# Content-Length framing, one thread. Between messages it waits on stdin
# with a timeout, so the background analysis and the debounced rechecks
# run without blocking a keystroke.
module RuspLsp
  # Reading untyped JSON values (Rusp::JSON.parse gives Hash[String, untyped]).
  module J
    #: (untyped) -> Hash[String, untyped]
    def self.h(v)
      v.is_a?(Hash) ? v : Rusp::JSON.parse("{}")
    end

    #: (untyped) -> String
    def self.s(v)
      v.nil? ? "" : v.to_s
    end

    #: (untyped) -> Integer
    def self.i(v)
      v.is_a?(Integer) ? v : v.to_s.to_i
    end

    #: (Integer, Integer) -> Hash[String, untyped]
    def self.pos(line, ch)
      { "line" => line, "character" => ch }
    end

    #: (Integer, Integer, Integer, Integer) -> Hash[String, untyped]
    def self.range(l1, c1, l2, c2)
      { "start" => pos(l1, c1), "end" => pos(l2, c2) }
    end
  end

  class Server
    VERSION_NAME = "rusp-lsp"

    #: (String, String, String) -> void
    def initialize(cli, spinel, rusp_home)
      @cli = cli
      @spinel = spinel
      @rusp_home = rusp_home
      @buf = (+"").force_encoding("BINARY")
      @root = ""
      @index = AppIndex.new("", rusp_home)
      @analysis = Analysis.new(@index, cli, spinel, rusp_home)
      @ready = false
      @uris = { "" => "" } # rel -> uri of open documents
      @uris.delete("")
      @pure = { "" => [Diag.new(0, 0, 0, 0, 0, "", "")] }
      @pure.delete("")
      @published = { "" => "" }
      @published.delete("")
      @versions = { "" => 0 } # rel -> the editor's version of an open document
      @versions.delete("")
      @pending = Text.strs # documents edited since their last check (a burst of keystrokes: one check)
      @recheck_at = -1.0
      @shutdown = false
      @seen_generation = 0
      @last_check_ms = 0.0
      @log_path = ENV["RUSP_LSP_LOG"].to_s
      @is_app = false
    end

    # ---- the loop ---------------------------------------------------------------

    #: () -> void
    def run
      loop do
        t = next_timeout
        ready = IO.select([STDIN], nil, nil, t < 0 ? 3600.0 : t)
        if ready
          chunk = begin
            STDIN.readpartial(65_536)
          rescue EOFError
            nil
          end
          break if chunk.nil?
          @buf << chunk.force_encoding("BINARY")
          while (msg = take_message)
            handle(msg)
          end
          flush_pending
        end
        tick
      end
      @analysis.cancel
    end

    #: () -> Float
    def next_timeout
      t = @analysis.timeout
      if @recheck_at >= 0
        r = @recheck_at - @analysis.now
        r = 0.0 if r < 0
        t = r if t < 0 || r < t
      end
      t
    end

    #: () -> void
    def tick
      if @analysis.poll || @analysis.generation != @seen_generation
        @seen_generation = @analysis.generation
        publish_all
        @analysis.log.each { |l| log(l) }
        @analysis.log.clear
      end
      if @recheck_at >= 0 && @analysis.now >= @recheck_at
        @recheck_at = -1.0
        recheck_all
      end
    end

    # One framed message from the buffer, parsed; nil when incomplete.
    #: () -> Hash[String, untyped]?
    def take_message
      head_end = @buf.index("\r\n\r\n")
      return nil if head_end.nil?
      head = @buf.byteslice(0, head_end).to_s
      m = head.match(/Content-Length:\s*(\d+)/i)
      len = m.nil? ? 0 : m[1].to_s.to_i
      total = head_end + 4 + len
      return nil if @buf.bytesize < total
      body = @buf.byteslice(head_end + 4, len).to_s.force_encoding("UTF-8")
      @buf = @buf.byteslice(total, @buf.bytesize - total).to_s.force_encoding("BINARY")
      v = begin
        Rusp::JSON.parse(body)
      rescue StandardError => e
        log("bad message: #{e.message}")
        nil
      end
      v.is_a?(Hash) ? v : nil
    end

    #: (Hash[String, untyped]) -> void
    def send_json(obj)
      body = Rusp::JSON.generate(obj)
      STDOUT.write("Content-Length: #{body.bytesize}\r\n\r\n")
      STDOUT.write(body)
      STDOUT.flush
    end

    #: (untyped, untyped) -> void
    def respond(id, result)
      send_json({ "jsonrpc" => "2.0", "id" => id, "result" => result })
    end

    #: (String, untyped) -> void
    def notify(method, params)
      send_json({ "jsonrpc" => "2.0", "method" => method, "params" => params })
    end

    #: (String) -> void
    def log(msg)
      STDERR.puts("rusp lsp: " + msg)
      File.open(@log_path, "a") { |f| f.puts(msg) } unless @log_path.empty?
    end

    # ---- dispatch -----------------------------------------------------------------

    #: (Hash[String, untyped]) -> void
    def handle(msg)
      method = J.s(msg["method"])
      id = msg["id"]
      params = J.h(msg["params"])
      flush_pending unless id.nil? # a request answers from the latest text
      case method
      when "initialize"
        respond(id, initialize_result(params))
      when "initialized"
        start
      when "shutdown"
        @shutdown = true
        @analysis.cancel
        respond(id, nil)
      when "exit"
        @analysis.cancel
        exit(@shutdown ? 0 : 1)
      when "textDocument/didOpen"
        td = J.h(params["textDocument"])
        note_version(J.s(td["uri"]), td["version"])
        opened(J.s(td["uri"]), J.s(td["text"]))
      when "textDocument/didChange"
        td = J.h(params["textDocument"])
        changes = params["contentChanges"]
        text = ""
        if changes.is_a?(Array) && !changes.empty?
          text = J.s(J.h(changes[changes.length - 1])["text"])
        end
        note_version(J.s(td["uri"]), td["version"])
        edited(J.s(td["uri"]), text)
      when "textDocument/didSave"
        saved(J.s(J.h(params["textDocument"])["uri"]))
      when "textDocument/didClose"
        closed(J.s(J.h(params["textDocument"])["uri"]))
      when "workspace/didChangeWatchedFiles"
        list = params["changes"]
        if list.is_a?(Array)
          list.each { |c| watched(J.s(J.h(c)["uri"]), J.i(J.h(c)["type"])) }
        end
      when "textDocument/completion"
        respond(id, completion(params))
      when "textDocument/definition"
        respond(id, definition(params))
      when "textDocument/hover"
        respond(id, hover(params))
      when "textDocument/documentSymbol"
        respond(id, symbols(params))
      when "textDocument/codeAction"
        respond(id, code_actions(params))
      when "rusp/status"
        respond(id, status)
      else
        # an unknown request gets MethodNotFound; notifications are ignored
        send_json({ "jsonrpc" => "2.0", "id" => id, "error" => { "code" => -32_601, "message" => "unknown method #{method}" } }) unless id.nil?
      end
    rescue StandardError => e
      log("#{method}: #{e.class}: #{e.message}")
      send_json({ "jsonrpc" => "2.0", "id" => id, "error" => { "code" => -32_603, "message" => e.message } }) unless id.nil?
    end

    #: (Hash[String, untyped]) -> Hash[String, untyped]
    def initialize_result(params)
      root = J.s(params["rootUri"])
      root = J.s(params["rootPath"]) if root.empty?
      folders = params["workspaceFolders"]
      if root.empty? && folders.is_a?(Array) && !folders.empty?
        root = J.s(J.h(folders[0])["uri"])
      end
      set_root(Text.uri_to_path(root)) unless root.empty?
      {
        "capabilities" => {
          "textDocumentSync" => { "openClose" => true, "change" => 1, "save" => { "includeText" => false } },
          "completionProvider" => { "triggerCharacters" => [".", ":", "\"", "'", "@", "/", "#"], "resolveProvider" => false },
          "definitionProvider" => true,
          "hoverProvider" => true,
          "documentSymbolProvider" => true,
          "codeActionProvider" => { "codeActionKinds" => ["quickfix"] }
        },
        "serverInfo" => { "name" => VERSION_NAME, "version" => RuspLsp.version }
      }
    end

    # The app root: the folder with config/routes.rb (or a one-file app.rb)
    # at or above path.
    #: (String) -> String
    def self.app_root(path)
      d = File.directory?(path) ? path : File.dirname(path)
      while d.length > 1
        return d if File.exist?(File.join(d, "config/routes.rb")) || (File.exist?(File.join(d, "app.rb")) && !File.exist?(File.join(d, "lib/rusp.rb")))
        d = File.dirname(d)
      end
      ""
    end

    #: (String) -> void
    def set_root(path)
      r = Server.app_root(path)
      @is_app = !r.empty?
      r = path if r.empty?
      return if r == @root
      @analysis.cancel
      @root = r.delete_suffix("/")
      @index = AppIndex.new(@root, @rusp_home)
      @analysis = Analysis.new(@index, @cli, @spinel, @rusp_home)
      @pure.clear
      if @ready
        load
      end
    end

    #: () -> void
    def start
      @ready = true
      load
    end

    #: () -> void
    def load
      unless @is_app
        # (a folder of several apps, or none: the first file opened from an app picks it)
        log("no Rusp app at #{@root} (no config/routes.rb or app.rb)")
        return
      end
      t0 = @analysis.now
      @index.load_all
      @uris.each_key { |rel| @index.changed(rel) }
      t1 = @analysis.now
      log("indexed #{@root} in #{((t1 - t0) * 1000).round}ms: #{@index.models.size} models, #{@index.controllers.size} controllers, #{@index.routes.size} routes, #{@index.views.size + @index.partials.size + @index.layouts.size} templates")
      recheck_all
      @analysis.probe_commands
      @analysis.request_all
    end

    # ---- documents ------------------------------------------------------------------

    #: (String) -> String
    def rel_of(uri)
      @index.rel(Text.uri_to_path(uri))
    end

    #: (String) -> bool
    def in_app?(uri)
      p = Text.uri_to_path(uri)
      @is_app && p.start_with?(@root + "/")
    end

    #: (String, String) -> void
    def opened(uri, text)
      unless in_app?(uri) && @is_app
        r = Server.app_root(Text.uri_to_path(uri))
        set_root(r) unless r.empty?
      end
      return unless in_app?(uri)
      rel = rel_of(uri)
      @uris[rel] = uri
      @index.set_text(rel, text)
      @index.changed(rel) if @ready
      check(rel, text)
    end

    #: (String, untyped) -> void
    def note_version(uri, v)
      return unless in_app?(uri) && v.is_a?(Integer)
      @versions[rel_of(uri)] = J.i(v)
    end

    # An edit: its text is kept now and checked once the messages already
    # waiting are read (a burst of keystrokes is checked once, at its end).
    #: (String, String) -> void
    def edited(uri, text)
      return unless in_app?(uri)
      rel = rel_of(uri)
      @uris[rel] = uri
      @index.set_text(rel, text)
      @pending << rel unless @pending.include?(rel)
    end

    #: () -> void
    def flush_pending
      return if @pending.empty?
      list = @pending.dup
      @pending.clear
      list.each do |rel|
        t0 = @analysis.now
        @index.changed(rel) unless rel.end_with?(".erb")
        check(rel, @index.text(rel))
        @last_check_ms = (@analysis.now - t0) * 1000.0
        log("checks of #{rel} took #{@last_check_ms.round(1)}ms") if @last_check_ms > 50.0
        # other files' diagnostics may depend on this one (a model's columns, a route)
        @recheck_at = @analysis.now + 0.5 unless rel.end_with?(".erb")
      end
    end

    #: (String) -> void
    def saved(uri)
      return unless in_app?(uri)
      rel = rel_of(uri)
      @index.changed(rel)
      @recheck_at = @analysis.now + 0.05
      @analysis.request(rel)
    end

    #: (String) -> void
    def closed(uri)
      return unless in_app?(uri)
      rel = rel_of(uri)
      @uris.delete(rel)
      @versions.delete(rel)
      @pending.delete(rel)
      @index.forget_text(rel)
      @index.changed(rel)
      @recheck_at = @analysis.now + 0.05
    end

    #: (String, Integer) -> void
    def watched(uri, type)
      return unless in_app?(uri)
      rel = rel_of(uri)
      @index.changed(rel) unless @uris.key?(rel)
      @index.load_views if rel.start_with?("app/views/") && type != 2
      @recheck_at = @analysis.now + 0.1
      @analysis.request(rel) if type == 2 && !@uris.key?(rel) && (rel == "Gemfile" || rel == "Gemfile.lock")
    end

    # ---- diagnostics -----------------------------------------------------------------

    #: (String, String) -> void
    def check(rel, text)
      @pure[rel] = Checks.run(@index, rel, text)
      publish(rel)
    end

    # Every app file: after a save, a rename, a model or routes change.
    #: () -> void
    def recheck_all
      files = @index.ruby_files + @index.view_files
      files << @index.routes_file unless files.include?(@index.routes_file)
      @uris.each_key { |k| files << k unless files.include?(k) }
      files.each { |f| @pure[f] = Checks.run(@index, f, @index.text(f)) }
      publish_all
    end

    #: () -> void
    def publish_all
      seen = Text.strs
      [@pure.keys, @analysis.diags.keys, @analysis.lint_diags.keys, @analysis.check_diags.keys, @published.keys].each do |ks|
        ks.each do |k|
          next if seen.include?(k)
          seen << k
          publish(k)
        end
      end
    end

    #: (String) -> Array[Diag]
    def diags_of(rel)
      out = [Diag.new(0, 0, 0, 0, 0, "", "")]
      out.pop
      (@pure[rel] || out.dup).each { |d| out << d }
      (@analysis.diags[rel] || out.first(0)).each { |d| out << d }
      (@analysis.lint_diags[rel] || out.first(0)).each { |d| out << d }
      (@analysis.check_diags[rel] || out.first(0)).each { |d| out << d }
      out
    end

    # A character column as the UTF-16 units editors count (a character
    # outside the Basic Multilingual Plane, an emoji, is two).
    #: (Array[String], Integer, Integer) -> Integer
    def utf16_col(lines, line, col)
      l = lines[line]
      return col if l.nil? || l.bytesize == l.length
      extra = 0
      i = 0
      l.each_char do |ch|
        break if i >= col
        extra += 1 if ch.ord > 0xFFFF
        i += 1
      end
      col + extra
    end

    #: (Diag, Array[String]) -> Hash[String, untyped]
    def diag_json_in(d, lines)
      h = {
        "range" => J.range(d.line, utf16_col(lines, d.line, d.col), d.end_line, utf16_col(lines, d.end_line, d.end_col)),
        "severity" => d.severity,
        "source" => d.source,
        "message" => d.message,
        "code" => d.code
      }
      h
    end

    #: (String) -> void
    def publish(rel)
      lines = Text.lines(@index.text(rel))
      list = diags_of(rel).map { |d| diag_json_in(d, lines) }
      body = Rusp::JSON.generate(list)
      return if @published[rel] == body
      return if list.empty? && !@published.key?(rel)
      @published[rel] = body
      uri = @uris[rel] || Text.path_to_uri(@index.abs(rel))
      params = { "uri" => uri, "diagnostics" => list }
      v = @versions[rel]
      params["version"] = v if !v.nil? && @uris.key?(rel)
      notify("textDocument/publishDiagnostics", params)
    end

    # ---- requests -----------------------------------------------------------------------

    # [rel, text, line, character] of a position request.
    #: (Hash[String, untyped]) -> Array[String]
    def where(params)
      uri = J.s(J.h(params["textDocument"])["uri"])
      pos = J.h(params["position"])
      out = Text.strs
      return out unless in_app?(uri)
      rel = rel_of(uri)
      out << rel << @index.text(rel) << J.i(pos["line"]).to_s << J.i(pos["character"]).to_s
      out
    end

    #: (Hash[String, untyped]) -> Hash[String, untyped]
    def completion(params)
      w = where(params)
      items = [{ "label" => "" }]
      items.pop
      unless w.empty?
        line = w[2].to_i
        ch = w[3].to_i
        Complete.items(@index, w[0], w[1], line, ch).first(300).each do |it|
          h = { "label" => it.label, "kind" => it.kind, "detail" => it.detail }
          h["textEdit"] = { "range" => J.range(line, it.from, line, ch), "newText" => it.insert } if it.from >= 0 && it.from <= ch
          items << h
        end
      end
      { "isIncomplete" => false, "items" => items }
    end

    #: (Loc) -> Hash[String, untyped]
    def loc_json(l)
      path = l.file.start_with?("/") ? l.file : @index.abs(l.file)
      { "uri" => Text.path_to_uri(path), "range" => J.range(l.line, l.col, l.line, l.col) }
    end

    #: (Hash[String, untyped]) -> untyped
    def definition(params)
      w = where(params)
      return nil if w.empty?
      locs = Navigate.definition(@index, w[0], w[1], w[2].to_i, w[3].to_i)
      return nil if locs.empty?
      locs.map { |l| loc_json(l) }
    end

    #: (Hash[String, untyped]) -> untyped
    def hover(params)
      w = where(params)
      return nil if w.empty?
      types = @analysis.types[w[0]] || [TypeEntry.new(0, 0, 0, 0)].first(0)
      s = Navigate.hover(@index, w[0], w[1], w[2].to_i, w[3].to_i, types)
      return nil if s.empty?
      { "contents" => { "kind" => "markdown", "value" => s } }
    end

    #: (Sym) -> Hash[String, untyped]
    def sym_json(s)
      {
        "name" => s.name, "kind" => s.kind, "detail" => s.detail,
        "range" => J.range(s.line, s.col, s.end_line, s.end_line == s.line ? s.col + s.sel_len : 0),
        "selectionRange" => J.range(s.line, s.sel_col, s.line, s.sel_col + s.sel_len),
        "children" => s.children.map { |c| sym_json(c) }
      }
    end

    #: (Hash[String, untyped]) -> untyped
    def symbols(params)
      uri = J.s(J.h(params["textDocument"])["uri"])
      return [] unless in_app?(uri)
      rel = rel_of(uri)
      Navigate.symbols(@index, rel, @index.text(rel)).map { |s| sym_json(s) }
    end

    #: (Hash[String, untyped]) -> untyped
    def code_actions(params)
      uri = J.s(J.h(params["textDocument"])["uri"])
      out = [{ "title" => "" }]
      out.pop
      return out unless in_app?(uri)
      rel = rel_of(uri)
      r = J.h(params["range"])
      sl = J.i(J.h(r["start"])["line"])
      el = J.i(J.h(r["end"])["line"])
      lines = Text.lines(@index.text(rel))
      diags_of(rel).each do |d|
        next if d.fix_title.empty? || d.line > el || d.end_line < sl
        action = { "title" => d.fix_title, "kind" => "quickfix", "diagnostics" => [diag_json_in(d, lines)], "isPreferred" => true }
        if !d.fix_file.empty?
          target = Text.path_to_uri(@index.abs(d.fix_file))
          action["edit"] = { "documentChanges" => [{ "kind" => "create", "uri" => target, "options" => { "ignoreIfExists" => true } }] }
        else
          range = J.range(d.line, utf16_col(lines, d.line, d.col), d.end_line, utf16_col(lines, d.end_line, d.end_col))
          action["edit"] = { "changes" => { uri => [{ "range" => range, "newText" => d.fix_text }] } }
        end
        out << action
      end
      out
    end

    # rusp/status: what the server knows (for tests and the docs).
    #: () -> Hash[String, untyped]
    def status
      {
        "root" => @root, "models" => @index.models.size, "controllers" => @index.controllers.size,
        "routes" => @index.routes.size, "lastCheckMs" => @last_check_ms, "analysisRunning" => @analysis.running?,
        "analysisGeneration" => @analysis.generation, "analysisMs" => @analysis.last_ms,
        "lint" => @analysis.lint?, "check" => @analysis.check?
      }
    end
  end
end
