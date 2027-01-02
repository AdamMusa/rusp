# The language server: JSON-RPC 2.0 over stdin/stdout with LSP's
# Content-Length framing, one thread. An edit is checked at once (the
# edited file only); the other files the edit may affect wait in a queue,
# checked one file at a time while no message is waiting, so a keystroke
# never waits for more than one file's checks. Between messages it waits on
# stdin with a timeout, so the background analysis runs without blocking.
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
    # The commands of the quick fixes: create a file the client's edits
    # can't (and apply the rest), and open a created file.
    CMD_APPLY = "rusp.lsp.applyFix"
    CMD_OPEN = "rusp.lsp.open"

    # How long the editor stays quiet before the queued files (other files an
    # edit may affect) are checked, in seconds: while the user types, the
    # edited file alone is checked, at once; the rest waits for a pause.
    QUIET = 0.2

    #: (String, String, String, String) -> void
    def initialize(cli, spinel, rusp_home, cache)
      @cli = cli
      @spinel = spinel
      @rusp_home = rusp_home
      @cache = cache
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
      @progress_ok = false # the client takes window/workDoneProgress
      @progress_shown = false
      @queue = Text.strs # files to check again once the editor is quiet (what an edit may affect)
      @queue_at = -1.0 # when the queue may start (a burst of keystrokes: after it)
      @shutdown = false
      @seen_generation = 0
      @last_check_ms = 0.0
      @create_ok = false # the client's workspace edits can create files (resourceOperations "create")
      @show_ok = false # the client opens a file the server names (window/showDocument)
      @requests = 0 # requests of ours to the client (workspace/applyEdit, window/showDocument)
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
      unless @queue.empty?
        r = @queue_at - @analysis.now
        r = 0.0 if r < 0
        t = r if t < 0 || r < t
      end
      t
    end

    #: () -> void
    def tick
      progress
      if @analysis.poll || @analysis.generation != @seen_generation
        @seen_generation = @analysis.generation
        publish_all
      end
      unless @analysis.log.empty?
        @analysis.log.each { |l| log(l) }
        @analysis.log.clear
      end
      # one queued file per turn: the loop looks at stdin between two
      check_queued if !@queue.empty? && @analysis.now >= @queue_at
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
      return if method.empty? # a response to a request of ours (workDoneProgress/create)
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
        u = J.s(td["uri"])
        note_version(u, td["version"])
        if changes.is_a?(Array) && in_app?(u)
          text = @index.text(rel_of(u))
          changes.each do |ch|
            c = J.h(ch)
            r = c["range"]
            text = r.is_a?(Hash) ? apply_edit(text, J.h(r), J.s(c["text"])) : J.s(c["text"])
          end
          edited(u, text)
        end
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
      when "workspace/executeCommand"
        respond(id, execute_command(params))
      when "textDocument/references"
        respond(id, references(params))
      when "textDocument/prepareRename"
        respond(id, prepare_rename(params))
      when "textDocument/rename"
        respond(id, rename(params))
      when "textDocument/typeDefinition"
        respond(id, type_definition(params))
      when "textDocument/implementation"
        respond(id, definition(params))
      when "textDocument/signatureHelp"
        respond(id, signature_help(params))
      when "workspace/symbol"
        respond(id, workspace_symbols(params))
      when "textDocument/foldingRange"
        respond(id, folding(params))
      when "textDocument/selectionRange"
        respond(id, selection(params))
      when "textDocument/documentLink"
        respond(id, links(params))
      when "textDocument/codeLens"
        respond(id, lenses(params))
      when "textDocument/inlayHint"
        respond(id, inlay(params))
      when "textDocument/semanticTokens/full"
        respond(id, tokens(params))
      when "textDocument/prepareCallHierarchy"
        respond(id, prepare_calls(params))
      when "callHierarchy/incomingCalls"
        respond(id, incoming_calls(params))
      when "callHierarchy/outgoingCalls"
        respond(id, outgoing_calls(params))
      when "textDocument/formatting"
        respond(id, formatting(params))
      when "workspace/didChangeConfiguration"
        configure(J.h(params["settings"]))
      when "workspace/didChangeWorkspaceFolders"
        folders_changed(J.h(params["event"]))
      when "$/cancelRequest", "$/setTrace", "window/workDoneProgress/cancel"
        nil # (requests are answered in order, at once: nothing to cancel)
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
      caps = J.h(params["capabilities"])
      win = J.h(caps["window"])
      @progress_ok = win["workDoneProgress"] == true
      @show_ok = J.h(win["showDocument"])["support"] == true
      we = J.h(J.h(caps["workspace"])["workspaceEdit"])
      ops = we["resourceOperations"]
      @create_ok = we["documentChanges"] == true && ops.is_a?(Array) && ops.any? { |o| J.s(o) == "create" }
      root = J.s(params["rootUri"])
      root = J.s(params["rootPath"]) if root.empty?
      folders = params["workspaceFolders"]
      if root.empty? && folders.is_a?(Array) && !folders.empty?
        root = J.s(J.h(folders[0])["uri"])
      end
      set_root(Text.uri_to_path(root)) unless root.empty?
      {
        "capabilities" => {
          "textDocumentSync" => { "openClose" => true, "change" => 2, "save" => { "includeText" => false } },
          "completionProvider" => { "triggerCharacters" => [".", ":", "\"", "'", "@", "/", "#"], "resolveProvider" => false },
          "definitionProvider" => true,
          "typeDefinitionProvider" => true,
          "implementationProvider" => true,
          "referencesProvider" => true,
          "renameProvider" => { "prepareProvider" => true },
          "hoverProvider" => true,
          "signatureHelpProvider" => { "triggerCharacters" => ["(", ","], "retriggerCharacters" => [","] },
          "documentSymbolProvider" => true,
          "workspaceSymbolProvider" => true,
          "foldingRangeProvider" => true,
          "selectionRangeProvider" => true,
          "documentLinkProvider" => { "resolveProvider" => false },
          "codeLensProvider" => { "resolveProvider" => false },
          "inlayHintProvider" => true,
          "callHierarchyProvider" => true,
          "documentFormattingProvider" => true,
          "semanticTokensProvider" => { "legend" => { "tokenTypes" => Features::TOKEN_TYPES.map { |x| x }, "tokenModifiers" => Features::TOKEN_MODIFIERS.map { |x| x } }, "full" => true },
          "codeActionProvider" => { "codeActionKinds" => ["quickfix"] },
          "executeCommandProvider" => { "commands" => [CMD_APPLY, CMD_OPEN] },
          "workspace" => { "workspaceFolders" => { "supported" => true, "changeNotifications" => true } }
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
      @index.rusp_cache = @cache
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
      # the open documents now, every other file in the background
      @uris.each_key { |rel| check(rel, @index.text(rel)) }
      recheck_later(AppIndex::SCOPE_ALL, 0.0)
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
    # waiting are read (a burst of keystrokes is checked once, at its end);
    # the other files it may affect wait in the queue (recheck_later).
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
        # (a template's edit changes no other file's checks until it is saved)
        scope = rel.end_with?(".erb") ? AppIndex::SCOPE_FILE : @index.changed(rel)
        check(rel, @index.text(rel))
        @last_check_ms = (@analysis.now - t0) * 1000.0
        log("checks of #{rel} took #{@last_check_ms.round(1)}ms") if @last_check_ms > 50.0
        recheck_later(scope, QUIET)
      end
    end

    # Queues the other files an edit may affect (scope: AppIndex::SCOPE_*):
    # the open documents first. They are checked one at a time from delay
    # seconds on, while no message waits (check_queued).
    #: (String, Float) -> void
    def recheck_later(scope, delay)
      if scope == AppIndex::SCOPE_FILE
        @queue_at = @analysis.now + delay unless @queue.empty? # (still typing: the queue waits)
        return
      end
      files = Text.strs
      @uris.each_key { |k| files << k }
      if scope == AppIndex::SCOPE_VIEWS
        @index.view_files.each { |f| files << f }
      else
        @index.ruby_files.each { |f| files << f } # (the workspace's Ruby and templates in the background; the other files
        @index.view_files.each { |f| files << f } #  the checks cover are checked when open, and by `rusp lsp --check`)
      end
      files << @index.routes_file
      fresh = Text.strs
      files.each { |f| fresh << f unless fresh.include?(f) }
      @queue.each { |f| fresh << f unless fresh.include?(f) }
      @queue = fresh
      @queue_at = @analysis.now + delay
    end

    # The next queued file's checks, published.
    #: () -> void
    def check_queued
      f = @queue.shift
      return if f.nil?
      @pure[f] = Checks.run(@index, f, @index.text(f))
      publish(f)
    end

    #: (String) -> void
    def saved(uri)
      return unless in_app?(uri)
      rel = rel_of(uri)
      @index.refresh_files # (a file created outside the editor shows up here too)
      recheck_later(@index.changed(rel), QUIET)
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
      recheck_later(@index.changed(rel), QUIET)
      check(rel, @index.text(rel)) # (the file as it is on disk now)
    end

    #: (String, Integer) -> void
    def watched(uri, type)
      return unless in_app?(uri)
      rel = rel_of(uri)
      scope = @uris.key?(rel) ? AppIndex::SCOPE_FILE : @index.changed(rel)
      if rel.start_with?("app/views/") && type != 2
        @index.load_views
        scope = AppIndex::SCOPE_ALL
      end
      recheck_later(scope, 0.1)
      check(rel, @index.text(rel)) unless @uris.key?(rel) # (as it is on disk now; deleted: none)
      @analysis.request(rel) if type == 2 && !@uris.key?(rel) && (rel == "Gemfile" || rel == "Gemfile.lock")
    end

    # ---- diagnostics -----------------------------------------------------------------

    #: (String, String) -> void
    def check(rel, text)
      @pure[rel] = Checks.run(@index, rel, text)
      publish(rel)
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
      h["tags"] = d.tags.map { |t| t } unless d.tags.empty?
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
      @pure[rel] = Checks.run(@index, rel, @index.text(rel)) # (fixes from the files as they are now)
      diags_of(rel).each do |d|
        next if d.fixes.empty? || d.line > el || d.end_line < sl
        d.fixes.each_with_index do |f, i|
          action = { "title" => f.title, "kind" => "quickfix", "diagnostics" => [diag_json_in(d, lines)], "isPreferred" => i == 0 }
          if !f.create_file.empty? && !@create_ok
            # a client that can't create files: the server writes it (CMD_APPLY)
            action["command"] = { "title" => f.title, "command" => CMD_APPLY, "arguments" => [fix_json(rel, f)] }
          elsif !f.create_file.empty?
            target = Text.path_to_uri(@index.abs(f.create_file))
            changes = [{ "kind" => "create", "uri" => target, "options" => { "ignoreIfExists" => true } }]
            unless f.create_text.empty?
              changes << { "textDocument" => { "uri" => target, "version" => nil },
                           "edits" => [{ "range" => J.range(0, 0, 0, 0), "newText" => f.create_text }] }
            end
            edits_by_file(rel, f).each { |u, list| changes << { "textDocument" => { "uri" => u, "version" => nil }, "edits" => list } }
            action["edit"] = { "documentChanges" => changes }
            action["command"] = { "title" => "Open #{f.create_file}", "command" => CMD_OPEN, "arguments" => [target] } if @show_ok
          else
            action["edit"] = { "changes" => edits_by_file(rel, f) }
          end
          out << action
        end
      end
      out
    end

    # A fix's edits as LSP TextEdits, by document (columns in UTF-16 units).
    #: (String, Fix) -> Hash[String, untyped]
    def edits_by_file(rel, f)
      out = { "" => [{ "range" => J.range(0, 0, 0, 0), "newText" => "" }] }
      out.delete("")
      f.edits.each do |e|
        file = e.file.empty? ? rel : e.file
        lines = Text.lines(@index.text(file))
        u = uri_of(file)
        list = (out[u] ||= [{ "range" => J.range(0, 0, 0, 0), "newText" => "" }].first(0))
        list << { "range" => J.range(e.line, utf16_col(lines, e.line, e.col), e.end_line, utf16_col(lines, e.end_line, e.end_col)), "newText" => e.text }
      end
      out
    end

    # A fix as CMD_APPLY's argument.
    #: (String, Fix) -> Hash[String, untyped]
    def fix_json(rel, f)
      { "create" => f.create_file, "text" => f.create_text, "changes" => edits_by_file(rel, f) }
    end

    # workspace/executeCommand: CMD_APPLY writes the file a fix creates (when
    # it doesn't exist), sends the fix's other edits as workspace/applyEdit
    # and opens the file; CMD_OPEN opens a file.
    #: (Hash[String, untyped]) -> untyped
    def execute_command(params)
      cmd = J.s(params["command"])
      args = params["arguments"]
      arg = args.is_a?(Array) && !args.empty? ? args[0] : nil
      if cmd == CMD_OPEN
        show(J.s(arg))
      elsif cmd == CMD_APPLY
        h = J.h(arg)
        file = J.s(h["create"])
        target = ""
        unless file.empty? || file.include?("..") || file.start_with?("/")
          path = @index.abs(file)
          unless File.exist?(path)
            mkdirs(File.dirname(path))
            File.write(path, J.s(h["text"]))
          end
          target = Text.path_to_uri(path)
          watched(target, 1)
        end
        changes = J.h(h["changes"])
        unless changes.empty?
          @requests += 1
          send_json({ "jsonrpc" => "2.0", "id" => "rusp-edit-#{@requests}", "method" => "workspace/applyEdit", "params" => { "label" => "Rusp", "edit" => { "changes" => changes } } })
        end
        show(target) unless target.empty?
      end
      nil
    end

    # Asks the client to open a document (window/showDocument), when it can.
    #: (String) -> void
    def show(uri)
      return if uri.empty? || !@show_ok
      @requests += 1
      send_json({ "jsonrpc" => "2.0", "id" => "rusp-show-#{@requests}", "method" => "window/showDocument", "params" => { "uri" => uri, "takeFocus" => true } })
    end

    #: (String) -> void
    def mkdirs(dir)
      return if dir.empty? || Dir.exist?(dir)
      mkdirs(File.dirname(dir))
      Dir.mkdir(dir)
    end

    # ---- the rest of the protocol (lsp/features.rb) ------------------------------------

    # text with one incremental edit applied (range in UTF-16 units).
    #: (String, Hash[String, untyped], String) -> String
    def apply_edit(text, r, repl)
      a = offset(text, J.h(r["start"]))
      b = offset(text, J.h(r["end"]))
      b = a if b < a
      text[0, a].to_s + repl + text[b, text.length - b].to_s
    end

    # The character offset of an LSP position (UTF-16 character) in text.
    #: (String, Hash[String, untyped]) -> Integer
    def offset(text, pos)
      line = J.i(pos["line"])
      ch = J.i(pos["character"])
      i = 0
      l = 0
      while l < line
        nl = text.index("\n", i)
        return text.length if nl.nil?
        i = nl + 1
        l += 1
      end
      units = 0
      while units < ch && i < text.length
        c = text[i].to_s
        break if c == "\n"
        units += c.ord > 0xFFFF ? 2 : 1
        i += 1
      end
      i
    end

    # A position's character column from the editor's UTF-16 one.
    #: (String, Integer, Integer) -> Integer
    def char_col(text, line, ch)
      l = Text.lines(text)[line].to_s
      return ch if l.bytesize == l.length
      units = 0
      i = 0
      l.each_char do |c|
        break if units >= ch
        units += c.ord > 0xFFFF ? 2 : 1
        i += 1
      end
      i
    end

    # [rel, text, line, character (as characters)] of a request, [] outside the app.
    #: (Hash[String, untyped]) -> Array[String]
    def at(params)
      w = where(params)
      return w if w.empty?
      w[3] = char_col(w[1], w[2].to_i, w[3].to_i).to_s
      w
    end

    #: (Hit) -> Hash[String, untyped]
    def hit_range(h)
      lines = Text.lines(@index.text(h.file))
      J.range(h.line, utf16_col(lines, h.line, h.col), h.line, utf16_col(lines, h.line, h.col + h.len))
    end

    #: (String) -> String
    def uri_of(rel)
      @uris[rel] || Text.path_to_uri(@index.abs(rel))
    end

    #: (Hit) -> Hash[String, untyped]
    def hit_loc(h)
      { "uri" => uri_of(h.file), "range" => hit_range(h) }
    end

    #: (Hash[String, untyped]) -> untyped
    def references(params)
      w = at(params)
      return [] if w.empty?
      Features.references(@index, w[0], w[1], w[2].to_i, w[3].to_i).map { |h| hit_loc(h) }
    end

    #: (Hash[String, untyped]) -> untyped
    def prepare_rename(params)
      w = at(params)
      return nil if w.empty?
      t = Features.word_at(@index, w[0], w[1], w[2].to_i, w[3].to_i)
      return nil if t.empty?
      l = Text.lines(w[1])[w[2].to_i].to_s
      r = Text.word_range(l, w[3].to_i)
      from = t[0].start_with?("@") ? r[0] - 1 : r[0]
      h = Hit.new(w[0], w[2].to_i, from, r[1] - from)
      { "range" => hit_range(h), "placeholder" => t[0] }
    end

    #: (Hash[String, untyped]) -> untyped
    def rename(params)
      w = at(params)
      return nil if w.empty?
      t = Features.word_at(@index, w[0], w[1], w[2].to_i, w[3].to_i)
      return nil if t.empty?
      name = Features.valid_name(t[0], J.s(params["newName"]))
      raise "#{J.s(params["newName"])} can't be the name of #{t[0]}" if name.empty?
      changes = { "" => [{ "range" => J.range(0, 0, 0, 0), "newText" => "" }] }
      changes.delete("")
      Features.references(@index, w[0], w[1], w[2].to_i, w[3].to_i).each do |h|
        list = (changes[uri_of(h.file)] ||= [{ "range" => J.range(0, 0, 0, 0), "newText" => "" }].first(0))
        list << { "range" => hit_range(h), "newText" => name }
      end
      table = t[1] == "name" ? column_table(t[0]) : ""
      return { "changes" => changes } if table.empty?
      # a column: the edits, and a migration that renames it in the database
      docs = [{ "kind" => "create", "uri" => "", "options" => { "ignoreIfExists" => true } }].first(0)
      changes.each { |u, list| docs << { "textDocument" => { "uri" => u, "version" => nil }, "edits" => list } }
      stamp = Time.now.utc.strftime("%Y%m%d%H%M%S")
      file = "db/migrate/#{stamp}_rename_#{t[0]}_to_#{name}_in_#{table}.rb"
      target = Text.path_to_uri(@index.abs(file))
      klass = "Rename#{Text.camelize(t[0])}To#{Text.camelize(name)}In#{Text.camelize(table)}"
      docs << { "kind" => "create", "uri" => target, "options" => { "ignoreIfExists" => true } }
      docs << { "textDocument" => { "uri" => target, "version" => nil },
                "edits" => [{ "range" => J.range(0, 0, 0, 0), "newText" => "class #{klass} < ActiveRecord::Migration[8.1]\n  def change\n    rename_column :#{table}, :#{t[0]}, :#{name}\n  end\nend\n" }] }
      { "documentChanges" => docs }
    end

    # The one table with a column of this name ("" when none or several).
    #: (String) -> String
    def column_table(col)
      found = ""
      @index.models.each do |_n, m|
        next unless @index.schema.column_names(m.table).include?(col)
        return "" if !found.empty? && found != m.table
        found = m.table
      end
      found
    end

    # A variable that holds one record of a model: the model's class; else
    # what definition answers.
    #: (Hash[String, untyped]) -> untyped
    def type_definition(params)
      w = at(params)
      return nil if w.empty?
      t = Features.word_at(@index, w[0], w[1], w[2].to_i, w[3].to_i)
      unless t.empty?
        rhs = w[1].match(/#{Regexp.escape(t[0])}\s*=\s*([A-Z]\w*)\./)
        unless rhs.nil?
          c = @index.class_named(rhs[1].to_s)
          return [loc_json(Loc.new(c.file, c.line, c.col))] unless c.nil?
        end
      end
      definition(params)
    end

    #: (Hash[String, untyped]) -> untyped
    def signature_help(params)
      w = at(params)
      return nil if w.empty?
      sig = Features.signature(@index, w[0], w[1], w[2].to_i, w[3].to_i)
      return nil if sig.empty?
      ps = sig[1].split("\t").map { |p| { "label" => p } }
      { "signatures" => [{ "label" => sig[0], "parameters" => ps }], "activeSignature" => 0, "activeParameter" => sig[2].to_i }
    end

    #: (Hash[String, untyped]) -> untyped
    def workspace_symbols(params)
      Features.workspace_symbols(@index, J.s(params["query"])).first(300).map do |h|
        kind = h.text.start_with?("class") ? 5 : (h.text.start_with?("module") ? 2 : (h.text.start_with?("route") ? 12 : 6))
        { "name" => h.text.split(" ", 2)[1].to_s, "kind" => kind, "location" => hit_loc(h), "containerName" => h.file }
      end
    end

    #: (Hash[String, untyped]) -> String
    def doc_rel(params)
      uri = J.s(J.h(params["textDocument"])["uri"])
      in_app?(uri) ? rel_of(uri) : ""
    end

    #: (Hash[String, untyped]) -> untyped
    def folding(params)
      rel = doc_rel(params)
      return [] if rel.empty?
      Features.folding(rel, @index.text(rel)).map { |r| { "startLine" => r[0], "endLine" => r[1] } }
    end

    #: (Hash[String, untyped]) -> untyped
    def selection(params)
      rel = doc_rel(params)
      list = params["positions"]
      return [] if rel.empty? || !list.is_a?(Array)
      text = @index.text(rel)
      lines = Text.lines(text)
      list.map do |p|
        pos = J.h(p)
        line = J.i(pos["line"])
        rs = Features.selection(rel, text, line, char_col(text, line, J.i(pos["character"])))
        node = nil
        rs.reverse.each do |r|
          h = { "range" => J.range(r[0], utf16_col(lines, r[0], r[1]), r[2], utf16_col(lines, r[2], r[3])) }
          h["parent"] = node unless node.nil?
          node = h
        end
        node
      end
    end

    #: (Hash[String, untyped]) -> untyped
    def links(params)
      rel = doc_rel(params)
      return [] if rel.empty?
      Features.links(@index, rel, @index.text(rel)).map { |h| { "range" => hit_range(h), "target" => Text.path_to_uri(@index.abs(h.text)) } }
    end

    #: (Hash[String, untyped]) -> untyped
    def lenses(params)
      rel = doc_rel(params)
      return [] if rel.empty?
      Features.lenses(@index, rel, @index.text(rel)).map do |h|
        cmd = h.text == "Run test" ? { "title" => "Run test", "command" => "rusp.runTest", "arguments" => ["#{rel}:#{h.line + 1}"] } : { "title" => h.text, "command" => "" }
        { "range" => hit_range(h), "command" => cmd }
      end
    end

    #: (Hash[String, untyped]) -> untyped
    def inlay(params)
      rel = doc_rel(params)
      return [] if rel.empty?
      types = @analysis.types[rel] || [TypeEntry.new(0, 0, 0, 0)].first(0)
      lines = Text.lines(@index.text(rel))
      Features.inlay(@index.text(rel), types).map do |h|
        { "position" => J.pos(h.line, utf16_col(lines, h.line, h.col)), "label" => h.text, "kind" => 1, "paddingLeft" => false }
      end
    end

    #: (Hash[String, untyped]) -> untyped
    def tokens(params)
      rel = doc_rel(params)
      return { "data" => [] } if rel.empty?
      { "data" => Features.tokens(rel, @index.text(rel)) }
    end

    #: (Hit, String) -> Hash[String, untyped]
    def call_item(h, name)
      r = hit_range(h)
      { "name" => name, "kind" => 6, "uri" => uri_of(h.file), "range" => r, "selectionRange" => r, "data" => name }
    end

    #: (Hash[String, untyped]) -> untyped
    def prepare_calls(params)
      w = at(params)
      return nil if w.empty?
      t = Features.word_at(@index, w[0], w[1], w[2].to_i, w[3].to_i)
      return nil if t.empty? || t[1] != "name"
      loc = @index.app_defs[t[0]]
      return nil if loc.nil?
      lc = Loc.parse(loc)
      [call_item(Hit.new(lc.file, lc.line, lc.col, t[0].length), t[0])]
    end

    #: (Hash[String, untyped]) -> untyped
    def incoming_calls(params)
      name = J.s(J.h(params["item"])["name"])
      Features.callers(@index, name).map do |h|
        refs = [Hit.new("", 0, 0, 0)].first(0)
        meth = Features.method_at(@index, h.file, @index.text(h.file), h.line)
        Features.scan_file(@index, h.file, name, h.line, meth.nil? ? h.line : meth.end_line, refs)
        { "from" => call_item(h, h.text), "fromRanges" => refs.map { |x| hit_range(x) } }
      end
    end

    #: (Hash[String, untyped]) -> untyped
    def outgoing_calls(params)
      name = J.s(J.h(params["item"])["name"])
      Features.callees(@index, name).map { |h| { "to" => call_item(h, h.text), "fromRanges" => [hit_range(h)] } }
    end

    #: (Hash[String, untyped]) -> untyped
    def formatting(params)
      rel = doc_rel(params)
      return [] if rel.empty?
      text = @index.text(rel)
      out = Features.formatted(rel, text)
      return [] if out == text
      lines = Text.lines(text)
      [{ "range" => J.range(0, 0, lines.length, 0), "newText" => out }]
    end

    # workspace/didChangeConfiguration: {"rusp": {"spinelAnalysis": false, ...}}.
    #: (Hash[String, untyped]) -> void
    def configure(settings)
      r = J.h(settings["rusp"])
      v = r["spinelAnalysis"]
      @analysis.enabled = (v != false) unless v.nil?
    end

    # A folder added with an app in it (and none open yet): it becomes the app.
    #: (Hash[String, untyped]) -> void
    def folders_changed(event)
      added = event["added"]
      return unless added.is_a?(Array)
      added.each do |f|
        p = Text.uri_to_path(J.s(J.h(f)["uri"]))
        r = Server.app_root(p)
        if !r.empty? && (!@is_app || @uris.empty?)
          set_root(r)
          break
        end
      end
    end

    # The background analysis as editor progress (window/workDoneProgress).
    #: () -> void
    def progress
      running = @analysis.running?
      return if running == @progress_shown || !@progress_ok
      @progress_shown = running
      token = "rusp-analysis"
      if running
        send_json({ "jsonrpc" => "2.0", "id" => "rusp-progress-#{@analysis.generation}", "method" => "window/workDoneProgress/create", "params" => { "token" => token } })
        notify("$/progress", { "token" => token, "value" => { "kind" => "begin", "title" => "Spinel's analysis", "message" => "the whole program, after the save" } })
      else
        notify("$/progress", { "token" => token, "value" => { "kind" => "end", "message" => "done in #{@analysis.last_ms.round}ms" } })
      end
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
