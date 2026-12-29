# `rusp lsp` as an editor starts it, before the rest of the command loads:
# the release's language server that the last start ran (lsp/launch.txt in
# the cache, which run_lsp writes) is exec'd at once when nothing it was
# chosen from has changed: this Rusp, the folder, its rusp.lock and SPINEL.
# Otherwise the command loads as usual and run_lsp chooses (and downloads)
# the server. A clone of Rusp, which compiles its server, never takes this
# path.
module RuspLspLaunch
  # What the choice depends on.
  #: () -> String
  def self.key
    lock = File.file?("rusp.lock") ? File.read("rusp.lock") : ""
    [RUSP_HOME, RUSP_VERSION, RUSP_CLI, ENV["SPINEL"].to_s, Dir.pwd, lock].join("\n").dump
  end

  #: () -> String
  def self.file
    File.join(RUSP_CACHE_DIR, "lsp", "launch.txt")
  end

  # The server's command line from the record, [] when it does not apply.
  #: (Array[String]) -> Array[String]
  def self.recorded(argv)
    none = [""].first(0)
    return none if argv[0] != "lsp" || argv.any? { |a| %w[--build --check --help -h].include?(a) }
    return none unless File.file?(file)
    lines = File.read(file).split("\n")
    return none if lines.length < 2 || lines[0] != key
    args = lines[1..].to_a
    return none unless File.file?(args[0].to_s) && File.executable?(args[0].to_s)
    i = args.index("--spinel")
    return none if i && !args[i + 1].to_s.empty? && !File.exist?(args[i + 1].to_s)
    args
  rescue SystemCallError, IOError
    [""].first(0)
  end

  # Records the server run_lsp is about to exec (args: its command line,
  # without the editor's own arguments).
  #: (Array[String]) -> void
  def self.record(args)
    tmp = "#{file}.#{Process.pid}"
    File.write(tmp, ([key] + args).join("\n") + "\n")
    File.rename(tmp, file)
  rescue SystemCallError, IOError
    nil
  end
end

launch = RuspLspLaunch.recorded(ARGV)
exec(*launch, *ARGV[1..].to_a) unless launch.empty?
