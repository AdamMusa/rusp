# `rusp console`: IRB against the app's models, on Spinel's interpreter
# (Fluxpinel), over the same database the app uses.
#
# The binary Spinel compiles has no eval, so the console does not run in
# it: `rusp console` writes the app's Ruby as `rusp server` does
# (`rusp build --sources`: models, views, routes, the generated
# dispatch) and starts Fluxpinel on it with IRB. Fluxpinel is a whole Ruby
# (eval, send, define_method), and Rusp's native calls -- SQLite, crypto,
# the JSON escaper -- run in it as their C, so a query in the console is
# the query the app makes.
#
# This file is loaded only by the console (build/console.rb), never
# compiled into an app.
module Rusp
  module Console
    def self.start(sandbox)
      irb!
      APP.boot!
      env = ENV["RUSP_ENV"] || "development"
      puts "Loading #{env} environment (Rusp #{VERSION})"
      Console.sandbox! if sandbox
      Console.say_ready
      nil
    end

    # "ready in 1.2s" on standard error: since `rusp console` started
    # (RUSP_STARTED_AT, which the rusp command sets).
    def self.say_ready
      t = ENV["RUSP_STARTED_AT"].to_s
      return if t.empty?
      s = Time.now.to_f - t.to_f
      text = s < 1 ? "ready in #{(s * 1000).round}ms" : "ready in #{s.round(1)}s"
      color = $stderr.tty? && ENV["NO_COLOR"].to_s.empty? && ENV["RUSP_NO_COLOR"].to_s.empty?
      $stderr.puts(color ? "\e[2m#{text}\e[0m" : text)
    end

    # IRB, before the app boots: the irb, reline, prism and rdoc that ship
    # with Fluxpinel in the toolchain (never a Ruby's installed gems). When
    # it does not load, one line says what failed and how to fix it.
    def self.irb!
      require "irb"
    rescue LoadError, StandardError => e
      why = e.message.to_s.lines.first.to_s.strip
      why = why[0, 157] + "..." if why.size > 160
      warn "rusp console: IRB does not load on Fluxpinel (#{why}); its copy ships with the toolchain, " \
           "beside Fluxpinel: update Rusp (gem update rusp) and run `rusp check --fix`"
      exit 1
    end

    # --sandbox: one transaction around the session, rolled back on exit.
    # Records' own transactions become savepoints inside it.
    def self.sandbox!
      DB.execute("BEGIN IMMEDIATE")
      DB.class_variable_set(:@@depth, 1)
      puts "Any modifications you make will be rolled back on exit"
      at_exit do
        begin
          DB.class_variable_set(:@@depth, 0)
          DB.execute("ROLLBACK")
        rescue StandardError
          nil
        end
      end
    end
  end

  # A relation answers its query methods and the Array methods it gives
  # from its records; another name (Post.all.title) raises the
  # NoMethodError IRB shows as
  #   (irb):1:in '<main>': undefined method 'title' for an instance of Post::ActiveRecord_Relation (NoMethodError)
  # naming the model's relation as inspect does, at the line that called it.
  class Relation
    def method_missing(name, *args)
      e = NoMethodError.new("undefined method '#{name}' for an instance of #{model_name}::ActiveRecord_Relation", name, args, receiver: self)
      e.set_backtrace(caller)
      raise e
    end

    def respond_to_missing?(_name, _include_private = false)
      false
    end
  end

  # `app` in the console: requests through the app in process, as an
  # integration test makes them (`app.get "/"`).
  class ConsoleSession
    attr_reader :response

    def get(path, headers: {})
      process("GET", path, "", headers)
    end

    def head(path, headers: {})
      process("HEAD", path, "", headers)
    end

    def post(path, params: nil, json: nil, headers: {})
      body_for("POST", path, params, json, headers)
    end

    def patch(path, params: nil, json: nil, headers: {})
      body_for("PATCH", path, params, json, headers)
    end

    def delete(path, headers: {})
      process("DELETE", path, "", headers)
    end

    def body
      @response&.body
    end

    def status
      @response&.status
    end

    private

    def body_for(verb, path, params, json, headers)
      h = headers.dup
      if json
        h["Content-Type"] = "application/json"
        return process(verb, path, json.is_a?(String) ? json : JSON.generate(json), h)
      end
      form = (params || {}).map { |k, v| "#{Params.escape(k.to_s)}=#{Params.escape(v.to_s)}" }.join("&")
      h["Content-Type"] = "application/x-www-form-urlencoded"
      process(verb, path, form, h)
    end

    def process(verb, path, body, headers)
      head = +"#{verb} #{path} HTTP/1.1\r\nHost: localhost\r\n"
      head << "Content-Length: #{body.bytesize}\r\n" unless body.empty?
      headers.each { |k, v| head << "#{k}: #{v}\r\n" }
      head << "\r\n"
      req = Parser.new(1 << 30, 1 << 30).parse((head + body).b, 0)
      raise ArgumentError, "the request could not be parsed" if req.nil?
      res = APP.call(req)
      res.materialize_stream unless res.stream.nil?
      @response = res
      res.status
    end
  end
end

# Console helpers (top level).
def app
  $rusp_console_app ||= Rusp::ConsoleSession.new
end

# Writes the sources again and restarts the console on them, with the
# environment `rusp console` changed for this process put back
# (RUSP_CONSOLE_ENV: GEM_HOME, GEM_PATH, IRB_COMPLETOR).
def reload!
  puts "Reloading..."
  ENV["RUSP_CONSOLE_ENV"].to_s.split("\u0001").each do |kv|
    k, v = kv.split("=", 2)
    v.nil? ? ENV.delete(k) : ENV[k] = v
  end
  exec(*ENV["RUSP_CONSOLE_ARGV"].to_s.split("\u0001"))
end
