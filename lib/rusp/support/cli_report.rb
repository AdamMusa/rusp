# An app error that stops a `rusp` command (db:migrate, runner, routes,
# test, console...) with the message, the app's own file
# and line (a generated file under tmp/rusp/ named by the app file it was
# written from), the code around it and a hint -- instead of the raw
# backtrace through tmp/rusp/main.rb. `--trace` on the command, or
# RUSP_TRACE=1, keeps the raw backtrace.
#
# Loaded first by the sources `rusp` writes for Fluxpinel (never compiled
# into a binary); active when the command that runs them says so
# (RUSP_CLI_REPORT=1: dev_exec, rusp console), not under `rusp server`,
# whose error page reports a boot error itself.
module Rusp
  $rusp_cli_report_off = false

  module CliReport
    def self.install(root)
      return if ENV["RUSP_CLI_REPORT"].to_s != "1" || ENV["RUSP_TRACE"].to_s == "1"
      at_exit do
        e = $!
        # (off while a runner that reports its own errors runs: rusp test's RSpec, cli/rspec.rb)
        if e && !e.is_a?(SystemExit) && !e.is_a?(Interrupt) && !$rusp_cli_report_off
          $stderr.puts CliReport.text(e, root)
          $stderr.flush
          exit!(1)
        end
      end
    end

    # [file, line] of the first frame in the app's own code (tmp/rusp/ paths
    # mapped back), else of the first frame at all; a SyntaxError's from
    # its message.
    def self.place(e, root)
      frames = e.backtrace.to_a.map { |l| l.match(/\A(.+?):(\d+)(?::in |\z)/) }.compact.map { |m| [m[1].to_s, m[2].to_i] }
      if e.is_a?(SyntaxError) && (m = e.message.match(/\A(.+?\.rb):(\d+):/))
        frames.unshift([m[1].to_s, m[2].to_i])
      end
      mapped = frames.map { |f, n| CliReport.app_source(f, n, root) }
      mine = mapped.find { |f, _| f.start_with?(root + "/") && !f.start_with?(File.join(root, "tmp/rusp") + "/") }
      mine || mapped.first || ["", 0]
    end

    # The app file a generated tmp/rusp/ file was written from (the same
    # line, or the nearest one with the same text), else the file as it is.
    def self.app_source(file, line, root)
      build = File.join(root, "tmp/rusp") + "/"
      return [file, line] unless file.start_with?(build)
      rel = file.delete_prefix(build)
      cands = [File.join(root, "app", rel), File.join(root, rel)]
      cands.unshift(File.join(root, "db/migrate", rel.delete_prefix("migrate/"))) if rel.start_with?("migrate/")
      src = cands.find { |c| File.file?(c) }
      return [file, line] if src.nil?
      want = (File.readlines(file)[line - 1] rescue nil).to_s.strip
      lines = File.readlines(src)
      return [src, line] if want.empty? || lines[line - 1].to_s.strip == want
      near = (1..lines.size).select { |i| lines[i - 1].to_s.strip == want }.min_by { |i| (i - line).abs }
      [src, near || line]
    rescue SystemCallError
      [file, line]
    end

    def self.text(e, root)
      file, line = CliReport.place(e, root)
      msg = e.message.to_s
      msg = msg.lines.reject { |l| l.match?(/\A.+\.rb:\d+:/) }.join.strip if e.is_a?(SyntaxError) && msg.match?(/\A.+\.rb:\d+:/)
      msg = e.message.to_s.lines.first.to_s.strip if msg.empty?
      out = +"rusp: #{e.class}: #{msg.lines.first.to_s.strip}\n"
      msg.lines.drop(1).each { |l| out << "  " << l.rstrip << "\n" }
      shown = file.start_with?(root + "/") ? file.delete_prefix(root + "/") : file
      out << "  #{shown}:#{line}\n" unless file.empty?
      out << CliReport.excerpt(file, line)
      out << "\n  hint: #{CliReport.hint(e, shown)}\n"
      out << "  (--trace, or RUSP_TRACE=1, shows the full backtrace)"
      out
    end

    # Two lines either side of the line, numbered, the line marked.
    def self.excerpt(file, line)
      return "" unless line > 0 && File.file?(file)
      lines = File.readlines(file)
      from = [line - 2, 1].max
      to = [line + 2, lines.size].min
      return "" if from > to
      w = to.to_s.size
      out = +"\n"
      (from..to).each { |i| out << "  #{i == line ? ">" : " "} #{i.to_s.rjust(w)} | #{lines[i - 1].to_s.chomp}\n" }
      out
    rescue SystemCallError
      ""
    end

    def self.hint(e, file)
      m = e.message.to_s
      if e.is_a?(SyntaxError)
        "fix the syntax at that line (a missing `end`, quote or bracket is often reported further down)"
      elsif file.include?(":") && file.match?(%r{\Aapp/})
        kind = { "models" => "model", "controllers" => "controller", "jobs" => "job", "mailers" => "mailer",
                 "channels" => "channel" }.fetch(file.split("/")[1].to_s, "KIND")
        "#{file} is not a Ruby file name: an earlier `rusp generate` took a field for the name; " \
          "remove it (`rusp destroy #{kind} #{File.basename(file, ".rb")}`) and generate again with the name first"
      elsif e.is_a?(NoMethodError)
        "#{e.name} is not defined there: check its spelling, or the object it is called on (nil?)"
      elsif e.is_a?(NameError) && m.include?("uninitialized constant")
        "#{m[/uninitialized constant (\S+)/, 1]} is not defined: check its spelling, or that its file is in app/ " \
          "under the name Rusp expects (app/models/article.rb for Article)"
      elsif m.match?(/\Atable ".*" already exists\z/)
        "the database has that table already (an earlier migration, or made by hand): remove this migration, " \
          "or give create_table if_not_exists: true to leave the table as it is"
      elsif e.class.name.to_s.include?("Record") || m.match?(/no such (table|column)/i)
        "a table or column the code expects is missing: run `rusp db:migrate`, or check the migration"
      else
        "the error is raised at that line of the app"
      end
    end
  end
end
