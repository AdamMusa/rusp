# The app's Rack middleware chain, read from the source at build time
# (lib/rusp/server/rack.rb runs it):
#
#   config.middleware.use Klass, *args           config/application.rb, config/app.rb,
#   config.middleware.insert_before Anchor, K    config/environments/<env>.rb (built in for
#                                                that environment: `if Rusp.env.name == "<env>"`),
#                                                config/initializers/*.rb, and the
#   config.middleware.insert_after Anchor, K     Gemfile's gems (a Railtie's `app.middleware.use K`)
#   config.middleware.unshift K / delete K / swap Old, New
#
# become tmp/rusp/rack_stack.rb, which builds the chain once with literal
# constructor calls, the first registered outermost:
#
#   module Rusp::RackStack
#     def self.build(app)
#       app = Inner.new(app)
#       app = Outer.new(app, *args)
#       app
#     end
#   end
#
# An anchor that is not in the chain (one of the framework's own middleware
# names) places the class outermost. A registration with a block, or whose
# class is not a constant, is reported and left out. With no registration
# there is no file and lib/rusp/server/rack.rb is not loaded: the request
# path is the one every app has.
module RuspCLI
  # Rack middleware of the rack gem that Rusp does not compile, with what
  # takes its place: left out of the chain, with a warning.
  RACK_BUILT_IN = { "Rack::Deflater" => "assets are served precompressed (gzip); a proxy in front compresses the pages (docs/deploy.md)" }
  $rusp_cli_rack = false
  $rusp_cli_prevent_writes = false # (cli/rusp.rb: while_preventing_writes used)

  # [the chain, outermost first: [class, arguments]], and the notes.
  #: (Array[String]) -> Array[untyped]
  def self.rack_chain(files)
    chain = [["", "", "", ""]].first(0)
    notes = [""].first(0)
    files.each do |f|
      next unless File.file?(f)
      lines = File.read(f).lines
      lines.each_with_index do |raw, i|
        code = gen_strip_comment(raw.chomp)
        m = code.match(/\A\s*(?:[\w:]+\.)*(?:config|middleware_stack|app)\.(?:app_)?middleware\.(use|unshift|insert_before|insert_after|insert|delete|swap)\b\s*\(?\s*(.*?)\s*\)?\s*\z/)
        next unless m
        verb = m[1].to_s
        args = gems_split_args(m[2].to_s.sub(/\s*(do|\{).*\z/, ""))
        # a block the middleware's constructor is given (Klass.new(app, ...) { |config| ... }):
        # the lines up to its `end`, or the braces' body on the line
        block = ""
        if (bm = code.match(/\bdo\s*(\|[^|]*\|)?\s*\z/))
          ind = code.length - code.lstrip.length
          body = +""
          j = i + 1
          while j < lines.size
            l = lines[j].to_s
            lc = gen_strip_comment(l.chomp)
            break if lc.strip == "end" && (lc.length - lc.lstrip.length) <= ind
            body << l
            j += 1
          end
          block = " do #{bm[1]}\n#{body}      end"
        elsif (bm = code.match(/\{\s*(\|[^|]*\|)?(.*)\}\s*\z/))
          block = " { #{bm[1]} #{bm[2].to_s.strip} }"
        end
        klass = verb.start_with?("insert") || verb == "swap" ? args[1].to_s : args[0].to_s
        rest = verb.start_with?("insert") || verb == "swap" ? args[2..].to_a : args[1..].to_a
        unless klass.match?(/\A(::)?[A-Z][\w:]*\z/) || verb == "delete"
          notes << "#{f}:#{i + 1}: a middleware named by an expression (#{klass}) is not compiled"
          next
        end
        klass = klass.delete_prefix("::")
        unless RACK_BUILT_IN[klass].nil?
          notes << "#{f}:#{i + 1}: #{klass} is not compiled: #{RACK_BUILT_IN[klass]}"
          next
        end
        # (config/environments/<env>.rb: only in that environment, as the binary runs)
        envm = f.match(/config\/environments\/(\w+)\.rb\z/)
        entry = [klass, rest.join(", "), envm.nil? ? "" : envm[1].to_s, block]
        anchor = args[0].to_s.delete_prefix("::")
        at = chain.index { |e| e[0] == anchor }
        case verb
        when "use" then chain << entry
        when "unshift" then chain.unshift(entry)
        when "insert_before", "insert"
          if anchor.match?(/\A\d+\z/)
            chain.insert([anchor.to_i, chain.size].min, entry)
          else
            at.nil? ? chain.unshift(entry) : chain.insert(at, entry)
          end
        when "insert_after"
          at.nil? ? chain.unshift(entry) : chain.insert(at + 1, entry)
        when "delete"
          chain.reject! { |e| e[0] == args[0].to_s.delete_prefix("::") }
        when "swap"
          at.nil? ? chain << entry : chain[at] = entry
        end
      end
    end
    [chain, notes]
  end

  # tmp/rusp/rack_stack.rb for the app (in the app's directory), "" when it
  # registers no Rack middleware. Sets $rusp_cli_rack.
  #: (Array[String]) -> String
  def self.rack_stack_code(files)
    r = rack_chain(files)
    chain = r[0]
    r[1].each { |n| say "     warning  #{n}" }
    $rusp_cli_rack = !chain.empty?
    return "" if chain.empty?
    code = +"# Generated by `rusp build` from the app's and its gems' middleware registrations (cli/rack.rb).\n"
    code << "module Rusp\n  module RackStack\n    def self.build(app)\n"
    chain.reverse_each do |e|
      a = e[1].to_s
      guard = e[2].to_s.empty? ? "" : " if Rusp.env.name == #{e[2].to_s.dump}"
      blk = e[3].to_s
      if blk.empty?
        code << "      app = #{e[0]}.new(app#{a.empty? ? "" : ", " + a})#{guard}\n"
      else
        code << "      app = #{e[0]}.new(app#{a.empty? ? "" : ", " + a})#{blk}#{guard}\n"
      end
    end
    code << "      app\n    end\n\n    def self.app\n      @app ||= build(RackApp.new)\n    end\n  end\nend\n"
    code
  end

  # The files whose registrations count: the app's config and the
  # Gemfile's gems the build compiles (their lowered copies where made).
  #: () -> Array[String]
  def self.rack_sources
    (["config/application.rb", "config/app.rb"] + Dir.glob("config/environments/*.rb").sort +
     Dir.glob("config/initializers/*.rb").sort + dispatch_gem_files).select { |f| File.file?(f) }
  end
end
