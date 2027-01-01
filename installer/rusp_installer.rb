# frozen_string_literal: true

# The rusp gem's installer: what Rusp downloads, and how it is checked and
# put in place. The gem holds the launcher (exe/rusp), the rusp command's
# Ruby (cli/), the framework (lib/), this file and toolchain.json; what is
# compiled for a platform, or large, is a release asset, downloaded the
# first time a command needs it:
#
#   spinel-<rev>-<platform>.tar.gz           Spinel, Fluxpinel and the runtime they compile with
#                                            (rusp build, server, console, test, routes, db:...)
#   sqlite-<key>-<platform>.tar.gz           the vendored SQLite compiled as Rusp compiles it
#                                            (an app whose database is SQLite; key: a hash of
#                                            vendor/sqlite, its flags included)
#   sqlite-<key>-source.tar.gz               vendor/sqlite's sqlite3.c and sqlite3.h, which the gem
#                                            leaves out: only where no prebuilt SQLite fits
#
# Rusp versions before 0.1.0.alpha4 also had rusp-framework-<version>.tar.gz
# (lib/, cli/, vendor/sqlite, gems/) and rusp-cli-<version>-<platform>.tar.gz
# (the rusp command, compiled); `rusp upgrade` back to one installs them.
#
# toolchain.json, shipped in the gem, names each asset with its URL, size
# and sha256: a download is accepted only if it matches the gem's own
# record (never a checksum fetched next to the file). URLs are https://;
# RUSP_TOOLCHAIN_URL replaces the base (a mirror, or file:// for tests and
# offline installs), and `--from DIR` reads the assets from a directory.
# An archive is unpacked into a scratch directory beside its destination,
# refusing any entry or link that would land outside it, then renamed into
# place: an interrupted install leaves nothing half written.
#
# Each download shows its progress (Progress): on a terminal one line,
# redrawn, with the size, a bar, the percentage and the speed; elsewhere a
# line when it starts. RUSP_DOWNLOAD_RATE (bytes a second) caps the speed.
# A dropped connection, a timeout, a failed TLS handshake or a 5xx answer
# is tried again (3 attempts, 1 s then 2 s apart), resuming from the bytes
# received when the server takes a Range request. A mirror on this machine
# (http://127.0.0.1, localhost) may be plain HTTP: the checksum is what
# vouches for a file.
require "digest"
require "fileutils"
require "json"
require "tmpdir"

module RuspInstaller
  class Error < StandardError; end

  # The libraries a download, an unpack or a signature check needs, loaded
  # by those (net!): a command that only reads the gem's record (`rusp
  # server` asks where the language server is) does not hold Net::HTTP,
  # RubyGems' tar reader and OpenSSL in memory (~7 MB) for as long as it runs.
  def self.net!
    return if defined?(@net) && @net
    require "net/http"
    require "rubygems/package"
    begin
      require "openssl"
    rescue LoadError
      nil # no TLS here: https downloads fail and --fix builds from source
    end
    require "uri"
    require "zlib"
    @net = true
  end

  PLATFORMS = %w[darwin-arm64 darwin-x86_64 linux-x86_64 linux-arm64 windows-x86_64].freeze

  # darwin-arm64, linux-x86_64, windows-x86_64, ... ("" for a machine there
  # are no assets for: the Linux assets are built for glibc, so a musl
  # system such as Alpine builds Spinel and the rusp command from source;
  # windows is a Windows Ruby, RubyInstaller's or MSYS2's, not Cygwin's).
  def self.platform
    os = RbConfig::CONFIG["host_os"].to_s
    cpu = RbConfig::CONFIG["host_cpu"].to_s
    os = if os.include?("darwin") then "darwin"
         elsif os.include?("musl") then ""
         elsif os.include?("linux") then "linux"
         elsif os.include?("mingw") || os.include?("mswin") then "windows"
         else ""
         end
    cpu = case cpu
          when "arm64", "aarch64" then "arm64"
          when "x86_64", "amd64", "x64" then "x86_64"
          else ""
          end
    os.empty? || cpu.empty? ? "" : "#{os}-#{cpu}"
  end

  # A program's file name here: name.exe on Windows.
  def self.exe(name)
    Gem.win_platform? ? "#{name}.exe" : name
  end

  # The gem's record of its assets.
  class Toolchain
    attr_reader :data

    def initialize(path)
      @data = JSON.parse(File.read(path))
    end

    def version
      @data["version"].to_s
    end

    def spinel
      @data["spinel"].to_s
    end

    def framework
      @data.dig("assets", "framework")
    end

    def cli(platform)
      @data.dig("assets", "cli", platform)
    end

    # [key, asset] of the prebuilt SQLite for a platform, or nil.
    def sqlite(platform)
      s = @data.dig("assets", "sqlite") || {}
      s["key"] && s[platform] ? [s["key"].to_s, s[platform]] : nil
    end

    # The prebuilt language server (rusp-lsp) for a platform, or nil.
    def lsp(platform)
      @data.dig("assets", "lsp", platform)
    end

    # The Spinel asset of a revision (full or abbreviated) for a platform.
    def spinel_asset(rev, platform)
      (@data.dig("assets", "spinel") || {}).each do |r, by_platform|
        next unless r.start_with?(rev) || rev.start_with?(r)
        return [r, by_platform[platform]] if by_platform[platform]
      end
      nil
    end
  end

  # What a prebuilt SQLite must have been compiled from: vendor/sqlite's
  # source and its build script, whose flags decide the library (a Rusp with
  # other SQLite settings has another key, and compiles its own).
  def self.sqlite_key(framework)
    d = Digest::SHA256.new
    %w[sqlite3.c sqlite3.h build.sh].each do |f|
      path = File.join(framework, "vendor/sqlite", f)
      d << f << "\0" << (File.exist?(path) ? File.binread(path) : "") << "\0"
    end
    d.hexdigest[0, 16]
  end

  # Where an asset is read from: --from DIR, RUSP_TOOLCHAIN_URL (whose
  # {version} is the version the asset belongs to), or its URL.
  def self.source(asset, from, version)
    return File.join(from, asset["name"]) unless from.to_s.empty?
    base = ENV["RUSP_TOOLCHAIN_URL"].to_s
    return "#{base.gsub("{version}", version.to_s).chomp("/")}/#{asset["name"]}" unless base.empty?
    asset["url"].to_s
  end

  # "12.3 MB", "640 KB".
  def self.size_text(bytes)
    bytes >= 1_048_576 ? "#{(bytes / 1_048_576.0).round(1)} MB" : "#{(bytes / 1024.0).round} KB"
  end

  def self.utf8?
    loc = [ENV["LC_ALL"], ENV["LC_CTYPE"], ENV["LANG"]].map(&:to_s).find { |l| !l.empty? }.to_s.downcase
    loc.include?("utf-8") || loc.include?("utf8")
  end

  # One download's progress. On a terminal: a line redrawn at most ten
  # times a second, "  name  12.3 MB  [#####-----]  48%  3.1 MB/s"; else
  # one line when it starts. finish answers the seconds it took.
  class Progress
    attr_reader :bytes

    def initialize(label, total, io = $stdout)
      @label = label
      @total = total.to_i
      @io = io
      @tty = io.tty?
      @t0 = now
      @drawn = 0.0
      @bytes = 0
      @rate = ENV["RUSP_DOWNLOAD_RATE"].to_i
      # (one line when it starts, off a terminal; none when Setup.announce said it)
      @io.puts "  downloading #{label} (#{RuspInstaller.size_text(@total)})" unless @tty || RuspInstaller.announced
      RuspInstaller.announced = false
      @io.flush
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def add(n)
      @bytes += n
      sleep(@bytes.to_f / @rate - (now - @t0)) if @rate > 0 && @bytes.to_f / @rate > now - @t0
      return unless @tty
      t = now
      return if t - @drawn < 0.1 && @bytes < @total
      @drawn = t
      draw(t)
    end

    def draw(t)
      frac = @total > 0 ? [@bytes.to_f / @total, 1.0].min : 0.0
      full, empty = RuspInstaller.utf8? ? ["█", "░"] : ["#", "-"]
      n = (frac * 24).round
      speed = @bytes / [t - @t0, 0.001].max
      @io.print "\r\e[2K  #{@label}  #{RuspInstaller.size_text(@total)}  [#{full * n}#{empty * (24 - n)}] #{(frac * 100).round.to_s.rjust(3)}%  #{RuspInstaller.size_text(speed.round)}/s"
      @io.flush
    end

    # A message under (or instead of) the bar: "retrying (2/3)...".
    def note(text)
      @io.print "\r\e[2K" if @tty
      @io.puts "  #{@label}: #{text}"
      @io.flush
    end

    # Starting again from byte `at` (0: from the start).
    def restart(at)
      @bytes = at
    end

    # The line cleared (on a terminal); the seconds the download took.
    def finish
      if @tty
        @io.print "\r\e[2K"
        @io.flush
      end
      now - @t0
    end
  end

  # [bytes, seconds] of the last download (for the line saying it is done);
  # whether the next download's line was printed already (Setup.announce).
  @last_fetch = [0, 0.0]
  @announced = false
  class << self
    attr_accessor :last_fetch, :announced
  end

  # Fetches an asset into dir and checks it against the gem's record.
  # Answers the file; raises Error saying what is wrong.
  def self.fetch(asset, from, dir, version, label = nil)
    net!
    src = source(asset, from, version)
    out = File.join(dir, asset["name"])
    bar = Progress.new(label || asset["name"], asset["size"].to_i)
    case src
    when %r{\Ahttps://}, %r{\Ahttp://(127\.0\.0\.1|localhost|\[::1\])[:/]}
      download_retrying(URI(src), out, bar)
    when %r{\Afile://}
      copy(URI(src).path, out, bar)
    when %r{\A/}
      raise Error, "#{src}: no such file" unless File.file?(src)
      copy(src, out, bar)
    else
      raise Error, "refusing #{src}: only https:// (or file:// and --from DIR) is used"
    end
    self.last_fetch = [bar.bytes, bar.finish]
    verify(asset, out)
    out
  rescue URI::InvalidURIError, SystemCallError, IOError, SocketError, Timeout::Error, Net::HTTPExceptions, Net::OpenTimeout, Net::ReadTimeout, (defined?(OpenSSL) ? OpenSSL::SSL::SSLError : IOError) => e
    bar&.finish
    raise Error, "#{asset["name"]}: #{e.message}"
  rescue Error
    bar&.finish
    raise
  end

  # A local file (file://, --from), in chunks through the progress line.
  def self.copy(src, out, bar)
    File.open(src, "rb") do |i|
      File.open(out, "wb") do |o|
        while (chunk = i.read(65_536))
          o.write(chunk)
          bar.add(chunk.bytesize)
        end
      end
    end
  end

  ATTEMPTS = 3

  # An error worth another attempt (the network, not the file).
  class Transient < StandardError; end

  def self.transient
    net!
    @transient ||= [Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ECONNABORTED, Errno::ETIMEDOUT, Errno::EPIPE,
                    Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, EOFError, Timeout::Error, Net::OpenTimeout, Net::ReadTimeout,
                    SocketError, (defined?(OpenSSL) ? OpenSSL::SSL::SSLError : EOFError)].freeze
  end

  # download, up to ATTEMPTS times, each one resuming where the last stopped.
  def self.download_retrying(uri, out, bar)
    File.binwrite(out, "")
    attempt = 1
    begin
      download(uri, out, 0, bar)
    rescue Transient, *transient => e
      raise Error, "#{uri}: #{e.message} (#{attempt} attempts)" if attempt >= ATTEMPTS
      attempt += 1
      bar.note("#{e.message}; retrying (#{attempt}/#{ATTEMPTS})...")
      sleep(attempt - 1)
      retry
    end
  end

  # A progress line that draws nothing (small files: rusp upgrade's toolchain-<version>.json).
  class Quiet
    def restart(_at) = nil
    def add(_n) = nil
  end

  def self.download(uri, out, hops, bar = Quiet.new)
    net!
    raise Error, "#{uri}: too many redirects" if hops > 5
    local = uri.scheme == "http" && %w[127.0.0.1 localhost ::1 [::1]].include?(uri.host)
    raise Error, "refusing #{uri}: not https" unless uri.scheme == "https" || local
    have = File.size(out)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 30
    http.read_timeout = 120
    http.max_retries = 0 # (each attempt is counted and shown: download_retrying)
    http.start do
      req = Net::HTTP::Get.new(uri)
      req["Range"] = "bytes=#{have}-" if have > 0
      http.request(req) do |res|
        case res
        when Net::HTTPRedirection
          return download(URI.join(uri.to_s, res["location"]), out, hops + 1, bar)
        when Net::HTTPSuccess
          resumed = res.code == "206"
          bar.restart(resumed ? have : 0)
          File.open(out, resumed ? "ab" : "wb") do |f|
            res.read_body do |chunk|
              f.write(chunk)
              bar.add(chunk.bytesize)
            end
          end
        when Net::HTTPServerError, Net::HTTPTooManyRequests
          raise Transient, "HTTP #{res.code}"
        else
          raise Error, "#{uri}: HTTP #{res.code}"
        end
      end
    end
  end

  def self.verify(asset, file)
    size = File.size(file)
    if asset["size"] && size != asset["size"].to_i
      raise Error, "#{asset["name"]}: #{size} bytes, but the gem's toolchain.json says #{asset["size"]}"
    end
    sum = Digest::SHA256.file(file).hexdigest
    return if sum == asset["sha256"].to_s
    raise Error, "#{asset["name"]}: sha256 #{sum} does not match the gem's toolchain.json (#{asset["sha256"]}); refusing it"
  end

  # Unpacks a .tar.gz into dest (which must not exist), through a scratch
  # directory renamed into place. Entries and links must stay inside.
  def self.install(archive, dest)
    net!
    parent = File.dirname(dest)
    FileUtils.mkdir_p(parent, mode: 0o700)
    tmp = "#{dest}.tmp-#{Process.pid}"
    FileUtils.rm_rf(tmp)
    Dir.mkdir(tmp, 0o700)
    root = File.realpath(tmp)
    links = []
    Zlib::GzipReader.open(archive) do |gz|
      Gem::Package::TarReader.new(gz).each do |entry|
        name = entry.full_name.sub(%r{\A\./}, "")
        next if name.empty? || name == "."
        path = inside!(root, name)
        if entry.directory?
          FileUtils.mkdir_p(path)
        elsif entry.symlink?
          links << [path, entry.header.linkname]
        elsif entry.file?
          FileUtils.mkdir_p(File.dirname(path))
          File.open(path, "wb") { |f| IO.copy_stream(entry, f) }
          File.chmod(entry.header.mode & 0o755, path)
        else
          raise Error, "#{File.basename(archive)}: #{name} is neither a file, a directory nor a link"
        end
      end
    end
    links.each do |path, target|
      raise Error, "#{File.basename(archive)}: link #{path.delete_prefix(root + "/")} -> #{target} leaves the archive" if target.start_with?("/")
      inside!(root, File.join(File.dirname(path.delete_prefix(root + "/")), target))
      FileUtils.mkdir_p(File.dirname(path))
      File.symlink(target, path)
    end
    if File.exist?(dest)
      FileUtils.rm_rf(tmp) # another install finished first
    else
      File.rename(tmp, dest)
    end
    dest
  rescue StandardError
    FileUtils.rm_rf(tmp) if tmp
    raise
  end

  # The absolute path of an archive entry, refusing one outside root.
  def self.inside!(root, name)
    raise Error, "refusing the archive entry #{name}: an absolute path" if name.start_with?("/")
    parts = []
    name.split("/").each do |p|
      next if p.empty? || p == "."
      if p == ".."
        raise Error, "refusing the archive entry #{name}: it leaves the target directory" if parts.empty?
        parts.pop
      else
        parts << p
      end
    end
    File.join(root, *parts)
  end

  # Fetches, checks and installs one asset into dest; answers dest, or nil
  # with the reason in `notes` when it cannot (the caller falls back).
  def self.get(asset, from, dest, notes, version, label = nil)
    return dest if File.exist?(dest)
    Dir.mktmpdir("rusp-fetch") do |dir|
      file = fetch(asset, from, dir, version, label)
      install(file, dest)
    end
  rescue Error => e
    notes << e.message
    nil
  rescue SystemCallError, IOError => e # (a full disk while unpacking: install left nothing behind)
    notes << "#{asset["name"]}: #{e.message}"
    nil
  end
end

module RuspInstaller
  # ---- other versions (rusp upgrade) ---------------------------------------------
  #
  # A version's toolchain.json is trusted when it came inside that version's
  # gem (RubyGems installed it), when this machine verified and cached it
  # before (~/.cache/rusp/<version>/toolchain.json), or when it is fetched
  # from the release as toolchain-<version>.json with a detached Ed25519
  # signature (toolchain-<version>.json.sig) made by a key the trusted
  # toolchain in use lists under "signing_keys". A verified toolchain's own
  # keys are trusted for the next step, so keys can be rotated: the release
  # signed by the old key introduces the new one.

  # Where a version's files are published (RUSP_TOOLCHAIN_URL may hold
  # {version}; without it, every version is in the same directory).
  def self.release_base(version)
    base = ENV["RUSP_TOOLCHAIN_URL"].to_s
    return base.gsub("{version}", version).chomp("/") unless base.empty?
    version == "latest" ? "https://github.com/AdamMusa/rusp/releases/latest/download" : "https://github.com/AdamMusa/rusp/releases/download/v#{version}"
  end

  # A small file over https:// or file:// (at most 1 MB).
  def self.read_url(url)
    net!
    case url
    when %r{\Afile://}
      path = URI(url).path
      raise Error, "#{url}: not found" unless File.file?(path)
      File.binread(path, 1 << 20)
    when %r{\Ahttps://}
      Dir.mktmpdir("rusp-fetch") do |dir|
        out = File.join(dir, "f")
        download(URI(url), out, 0)
        raise Error, "#{url}: larger than 1 MB" if File.size(out) > (1 << 20)
        File.binread(out)
      end
    else
      raise Error, "refusing #{url}: only https:// (or file://) is used"
    end
  rescue SystemCallError, IOError, SocketError, Timeout::Error, Net::OpenTimeout, Net::ReadTimeout => e
    raise Error, "#{url}: #{e.message}"
  end

  def self.signed?(data, sig_b64, keys)
    net!
    return false unless defined?(OpenSSL)
    sig = sig_b64.to_s.unpack1("m") # base64 (the base64 library is not a default gem any more)
    keys.any? do |pem|
      OpenSSL::PKey.read(pem).verify(nil, sig, data)
    rescue OpenSSL::PKey::PKeyError
      false
    end
  end

  # The newest published version ("" if it cannot be told): latest.json of
  # the latest release, {"version": "x.y.z"}. Only a pointer: what it names
  # is verified like any other version. GitHub's latest release is never a
  # pre-release, so with pre (a prerelease is installed, as `gem install
  # --pre` would) RubyGems' list of rusp versions counts too.
  def self.latest_version(pre = false)
    found = [""]
    begin
      found << JSON.parse(read_url("#{release_base("latest")}/latest.json"))["version"].to_s
    rescue Error, JSON::ParserError
      nil
    end
    if pre && ENV["RUSP_TOOLCHAIN_URL"].to_s.empty?
      begin
        JSON.parse(read_url("https://rubygems.org/api/v1/versions/rusp.json")).each { |v| found << v["number"].to_s if v.is_a?(Hash) }
      rescue Error, JSON::ParserError
        nil
      end
    end
    found.select { |v| v.match?(/\A\d+\.\d+\.\d+(\.[0-9A-Za-z]+)*\z/) }.max_by { |v| Gem::Version.new(v) }.to_s
  end

  # [text, how] of a version's toolchain.json, from the release, verified
  # against keys; raises Error when it cannot be trusted.
  def self.fetch_toolchain(version, keys)
    base = release_base(version)
    text = read_url("#{base}/toolchain-#{version}.json")
    sig = read_url("#{base}/toolchain-#{version}.json.sig")
    raise Error, "toolchain-#{version}.json: no signing key is trusted here" if keys.empty?
    unless signed?(text, sig, keys)
      raise Error, "toolchain-#{version}.json: its signature does not verify with the keys this Rusp trusts; refusing it"
    end
    data = JSON.parse(text)
    raise Error, "toolchain-#{version}.json is for #{data["version"].inspect}" unless data["version"] == version
    [text, "signed release file, verified"]
  rescue JSON::ParserError => e
    raise Error, "toolchain-#{version}.json: #{e.message}"
  end

  # CHANGELOG.md sections strictly after `from` up to and including `to`
  # (versions ascending), as [version, text].
  def self.changelog(path, from, to)
    return [] unless File.exist?(path)
    lo, hi = [Gem::Version.new(from), Gem::Version.new(to)].sort
    sections = File.read(path).split(/^(?=## )/).filter_map do |sec|
      v = sec[/\A## v?(\d[\w.]*)/, 1]
      next unless v
      gv = Gem::Version.new(v)
      [v, sec.strip] if gv > lo && gv <= hi
    end
    sections.sort_by { |v, _| Gem::Version.new(v) }
  end
end

module RuspInstaller
  # ---- setting up, piece by piece (the launcher and the rusp command) ------------
  #
  # Each piece is installed when a command first needs it, or all at once by
  # `rusp check --fix`: Spinel with Fluxpinel (rusp build, server, console,
  # test, routes, db:...), the prebuilt SQLite (an app whose database is
  # SQLite), the SQLite source (only where no prebuilt SQLite fits), the
  # language server (rusp lsp, an app with rusp_lsp in its Gemfile). A
  # download says what it is, its size and why, shows its progress, and is
  # checked against the gem's toolchain.json before it is put in place.
  module Setup
    CODES = { "bold" => "1", "dim" => "2", "red" => "31", "green" => "32", "yellow" => "33", "cyan" => "36" }.freeze

    module_function

    def say(msg)
      puts msg
      $stdout.flush
    end

    # Colour only on a terminal, never with NO_COLOR or RUSP_NO_COLOR (the
    # rusp command's own output follows the same rule: cli/ui.rb).
    def paint(text, style, io = $stdout)
      off = !ENV["NO_COLOR"].to_s.empty? || !ENV["RUSP_NO_COLOR"].to_s.empty? || ENV["TERM"] == "dumb"
      return text if off || text.empty? || !io.tty?
      "\e[#{style.split.map { |w| CODES[w] }.compact.join(";")}m#{text}\e[0m"
    end

    def utf8?
      RuspInstaller.utf8?
    end

    # A checklist row: ✓ ok, ✗ fail, i note; the fix under it, dimmed.
    def item(state, text, fix = "")
      marks = utf8? ? { "ok" => "✓", "fail" => "✗", "note" => "i" } : { "ok" => "ok  ", "fail" => "FAIL", "note" => "note" }
      mark = paint(marks[state], { "ok" => "green", "fail" => "red", "note" => "cyan" }[state])
      say "  #{mark} #{text}"
      say "#{utf8? ? "    " : "       "}#{paint("fix: #{fix}", "dim")}" unless fix.empty?
    end

    # An error: "rusp:" and the first line in red, the rest as it is.
    def error(msg)
      first, rest = msg.split("\n", 2)
      $stderr.puts "#{paint("rusp:", "bold red", $stderr)} #{paint(first.to_s, "red", $stderr)}#{rest ? "\n" + rest : ""}"
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def home_short(path)
      h = Dir.home.to_s
      !h.empty? && path.start_with?(h + "/") ? "~" + path.delete_prefix(h) : path
    end

    # The bytes downloaded so far by this process (the closing line counts them).
    @fetched = 0
    @t0 = nil

    def fetched
      @fetched
    end

    def start_clock
      @t0 ||= now
    end

    def elapsed
      @t0 ? now - @t0 : 0.0
    end

    # " (12.3 MB in 2.1s)" for the download just made; counts it in the total.
    def took
      bytes, secs = RuspInstaller.last_fetch
      @fetched += bytes
      " (#{RuspInstaller.size_text(bytes)} in #{secs.round(1)}s)"
    end

    # What to do about a failed download, in one line.
    def fix_hint(why, cache = "")
      if why.match?(/No space left|ENOSPC|Disk quota/i)
        "Free some disk space#{cache.empty? ? "" : " in #{cache}"}, then run the command again."
      elsif why.match?(/sha256|bytes, but/)
        "The file is not the one this gem expects (a cut download or a wrong mirror): run the command again; " \
          "if it keeps failing, report it."
      elsif why.match?(/HTTP|getaddrinfo|resolve|Timeout|timed out|SSL|refused|unreachable|reset|EOF|connect/i)
        "Check the network connection (or HTTPS_PROXY), then run the command again: what is installed stays."
      else
        "Run the command again: it resumes where it stopped."
      end
    end

    # The cache holds programs Rusp runs: a directory another user owns or
    # can write to would let them plant one, for instance with
    # RUSP_CACHE_DIR or XDG_CACHE_HOME under /tmp. Directories are made
    # 0700; anything not ours, or writable by group or others, is refused
    # (ours is tightened). Raises Error.
    def private!(path, dir)
      return if Gem.win_platform? # (no POSIX owners and modes: the profile directory is the user's)
      st = File.lstat(path)
      if st.symlink? || !st.owned?
        raise Error, "#{path} is #{st.symlink? ? "a symbolic link" : "owned by another user"}; refusing to use it " \
                     "(set RUSP_CACHE_DIR to a directory of your own)"
      end
      return unless (st.mode & 0o022) != 0
      File.chmod(dir ? 0o700 : (st.mode & 0o755), path)
    end

    # dir made (with its missing parents under stop) and private.
    def private_dir(dir, stop = File.dirname(dir))
      unless File.directory?(dir)
        parent = File.dirname(dir)
        private_dir(parent, stop) if parent != dir && !File.directory?(parent) && parent.start_with?(stop)
        FileUtils.mkdir_p(dir, mode: 0o700)
      end
      private!(dir, true)
    end

    # The line before a download: what, its size, why.
    def announce(what, asset, why)
      size = asset ? RuspInstaller.size_text(asset["size"].to_i) : "?"
      say "#{paint("Downloading", "bold")} #{what} (#{size})#{why.empty? ? "" : ": #{why}"}"
      RuspInstaller.announced = true
    end

    # Spinel `rev` with Fluxpinel installed into root/<full rev>/ from the
    # toolchain's asset for this platform (once per revision). Answers the
    # spinel path; nil when there is no asset for this platform (the caller
    # builds it from source); raises Error when the download fails.
    def spinel!(tc, rev, root, why, version, from: "", quiet: false, repo: "")
      full, asset = tc.spinel_asset(rev, RuspInstaller.platform)
      return nil unless asset
      private_dir(root)
      dest = File.join(root, full)
      bin = File.join(dest, RuspInstaller.exe("spinel"))
      return bin if File.executable?(bin) && File.exist?(File.join(dest, RuspInstaller.exe("bin/fluxpinel")))
      start_clock
      announce("Spinel #{full[0, 12]} with Fluxpinel", asset, why) unless quiet
      notes = []
      unless RuspInstaller.get(asset, from, dest, notes, version, "Spinel #{full[0, 12]}")
        raise Error, notes.last.to_s
      end
      mark = File.join(dest, ".rusp-repository")
      File.write(mark, "#{tc.data["spinel_repo"] || repo}\n") unless File.exist?(mark) # (an asset from before the pin named its repository)
      item "ok", "Spinel #{full[0, 12]} with Fluxpinel: downloaded, sha256 verified, installed in #{dest}#{took}"
      bin
    end

    # The prebuilt SQLite for this platform into dest (the directory
    # vendor/sqlite/build.sh keeps its libraries in). Answers true when it
    # is there; false when there is no asset for this platform; raises
    # Error when the download fails.
    def sqlite!(tc, dest, why, version, from: "", quiet: false)
      return true if File.exist?(File.join(dest, "librusp_sqlite3.a"))
      _key, asset = tc.sqlite(RuspInstaller.platform)
      return false unless asset
      private_dir(File.dirname(dest))
      start_clock
      announce("SQLite for #{RuspInstaller.platform}", asset, why) unless quiet
      notes = []
      FileUtils.rm_rf(dest) # (a directory with no library in it: build.sh's leftovers)
      raise Error, notes.last.to_s unless RuspInstaller.get(asset, from, dest, notes, version, "SQLite")
      item "ok", "SQLite: downloaded, sha256 verified (no compile)#{took}"
      true
    end

    # The prebuilt language server for this platform into dest (rusp-lsp,
    # or rusp-lsp.exe, inside). Answers its path; nil when the toolchain
    # lists none for this platform; raises Error when the download fails.
    def lsp!(tc, dest, why, version, from: "", quiet: false)
      asset = tc.lsp(RuspInstaller.platform)
      return nil unless asset
      bin = File.join(dest, RuspInstaller.exe("rusp-lsp"))
      return bin if File.file?(bin)
      private_dir(File.dirname(dest))
      start_clock
      announce("the language server, rusp-lsp", asset, why) unless quiet
      notes = []
      FileUtils.rm_rf(dest)
      raise Error, notes.last.to_s unless RuspInstaller.get(asset, from, dest, notes, version, "rusp-lsp")
      raise Error, "#{asset["name"]} holds no #{File.basename(bin)}" unless File.file?(bin)
      item "ok", "rusp-lsp: downloaded, sha256 verified (no compile)#{took}" unless quiet
      bin
    end

    # The SQLite source (vendor/sqlite/sqlite3.c and sqlite3.h, which the
    # gem leaves out) into dest, for a machine with no prebuilt SQLite.
    # Answers true when it is there; false when the toolchain lists none.
    def sqlite_source!(tc, dest, why, version, from: "")
      return true if File.exist?(File.join(dest, "sqlite3.c"))
      _key, asset = tc.sqlite("source")
      return false unless asset
      start_clock
      announce("the SQLite source", asset, why)
      notes = []
      tmp = "#{dest}.source-#{Process.pid}"
      FileUtils.rm_rf(tmp)
      raise Error, notes.last.to_s unless RuspInstaller.get(asset, from, tmp, notes, version, "SQLite source")
      %w[sqlite3.c sqlite3.h].each { |f| FileUtils.mv(File.join(tmp, f), File.join(dest, f)) if File.exist?(File.join(tmp, f)) }
      FileUtils.rm_rf(tmp)
      item "ok", "SQLite source: downloaded, sha256 verified#{took}"
      true
    end

    SOURCE_BUILD = "~10 min, needs gcc, make, libffi-dev, pkg-config"

    # A failed Spinel download. On a terminal: retry it (answers :retry),
    # build from source (:build) or quit; else says both commands, and exits.
    def download_failed(what, why, cache = "")
      error "could not download #{what}: #{why}\n#{paint(fix_hint(why, cache), "dim", $stderr)}"
      if $stdin.tty? && $stdout.tty?
        print "#{paint("[r]", "bold")}etry download / #{paint("[b]", "bold")}uild Spinel from source (#{SOURCE_BUILD}) / #{paint("[q]", "bold")}uit [R/b/q] "
        $stdout.flush
        a = $stdin.gets.to_s.strip.downcase
        return :retry if a.empty? || a.start_with?("r")
        return :build if a.start_with?("b")
        exit(1)
      end
      say "\nRetry the download:\n\n  rusp check --fix\n\nor build Spinel from source (#{SOURCE_BUILD}):\n\n  rusp check --fix --build-spinel"
      exit(1)
    end

    def on_path(name)
      exts = Gem.win_platform? ? ENV["PATHEXT"].to_s.split(";") + [""] : [""]
      ENV["PATH"].to_s.split(File::PATH_SEPARATOR).each do |dir|
        exts.each do |x|
          f = File.join(dir, name + x)
          return f if File.file?(f) && File.executable?(f)
        end
      end
      nil
    end

    def cc
      name = ENV["CC"].to_s.split(" ").first
      on_path(name.nil? || name.empty? ? "cc" : name)
    end

    # The build tools a source build of Spinel needs, and the command that
    # installs the missing ones ("" when nothing is missing).
    def build_tools_missing
      missing = %w[git make].reject { |t| on_path(t) }
      missing << "a C compiler" unless cc
      if RUBY_PLATFORM.include?("linux")
        missing << "pkg-config" unless on_path("pkg-config")
        missing << "libffi" if on_path("pkg-config") && !system("pkg-config", "--exists", "libffi", out: File::NULL, err: File::NULL)
      end
      return ["", ""] if missing.empty?
      cmd = if RUBY_PLATFORM.include?("darwin") then "xcode-select --install"
            elsif on_path("apt-get") then "sudo apt install git make gcc pkg-config libffi-dev"
            elsif on_path("dnf") then "sudo dnf install git make gcc pkgconf-pkg-config libffi-devel"
            elsif on_path("pacman") then "sudo pacman -S --needed git make gcc pkgconf libffi"
            elsif on_path("apk") then "sudo apk add git make gcc musl-dev pkgconf libffi-dev"
            elsif on_path("brew") then "brew install git make gcc pkg-config libffi"
            else "install git, make, a C compiler, pkg-config and libffi's development files"
            end
      [missing.join(", "), cmd]
    end

    STAGES = { "clone" => "Cloning %s", "deps" => "Building the runtime (make deps)", "spinel" => "Building Spinel (make)",
               "fluxpinel" => "Building Fluxpinel (make fluxpinel)", "build" => "Building Spinel" }.freeze

    def label_for(stage, repo)
      format(STAGES[stage] || stage, repo.sub(%r{\Ahttps://github\.com/}, "").sub(/\.git\z/, ""))
    end

    # Builds Spinel `rev` from source with cli/spinel_install.sh into root,
    # one line per stage with its elapsed time (git's own progress while
    # cloning); the compiler output goes to a log, shown when a stage fails.
    def build_spinel_staged(rev, script, root, repo, wanted_repo)
      require "open3"
      gone, cmd = build_tools_missing
      unless gone.empty?
        error "building Spinel from source needs #{gone}\n#{paint("Install them: #{cmd}  (then run the command again)", "dim", $stderr)}"
        exit(1)
      end
      private_dir(root)
      log = File.join(root, "build-#{rev[0, 12]}.log")
      say "#{paint("Building Spinel #{rev[0, 12]} from source", "bold")} #{paint("(the log: #{log})", "dim")}"
      tty = $stdout.tty?
      stage = ""
      t0 = now
      t_all = now
      extra = ""
      finish = lambda do |ok|
        next if stage.empty?
        $stdout.print "\r\e[2K" if tty
        mark = utf8? ? (ok ? paint("✓", "green") : paint("✗", "red")) : (ok ? "ok  " : "FAIL")
        say "  #{mark} #{label_for(stage, repo)} #{paint("(#{(now - t0).round}s)", "dim")}"
      end
      ok = false
      File.open(log, "w") do |lf|
        Open3.popen2e({ "RUSP_STAGES" => "1" }, "sh", script, rev, root, repo, "fluxpinel", wanted_repo) do |_in, io, th|
          buf = +""
          loop do
            ready = IO.select([io], nil, nil, 0.5)
            if ready
              chunk = begin
                io.readpartial(4096)
              rescue EOFError
                break
              end
              lf.write(chunk)
              buf << chunk
              while (i = buf.index(/[\r\n]/))
                line = buf.slice!(0, i + 1).strip
                if (m = line.match(/\A::rusp-stage (\w+)\z/))
                  finish.call(true)
                  stage = m[1]
                  t0 = now
                  extra = ""
                  say "  #{paint("-", "dim")} #{label_for(stage, repo)}" unless tty
                elsif stage == "clone" && line.match?(/\A(Receiving|Resolving|remote:|Counting|Compressing)/)
                  extra = line.sub(/\Aremote: /, "")
                end
              end
            end
            $stdout.print "\r\e[2K  #{paint(utf8? ? "…" : "...", "cyan")} #{label_for(stage.empty? ? "build" : stage, repo)}  #{(now - t0).round}s  #{paint(extra[0, 60], "dim")}" if tty
            $stdout.flush
          end
          ok = th.value.success?
        end
      end
      finish.call(ok)
      unless ok
        tail = File.readlines(log).last(15).join
        $stderr.puts tail
        error "the build of Spinel #{rev[0, 12]} failed (its log: #{log})\n#{paint("Fix what the log names, then run `rusp check --fix --build-spinel` again.", "dim", $stderr)}"
        exit(1)
      end
      say "  Spinel built in #{((now - t_all) / 60).floor}m #{((now - t_all) % 60).round}s"
    end
  end
end
