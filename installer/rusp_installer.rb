# frozen_string_literal: true

# The rusp gem's installer: what `rusp check --fix` downloads, and how it
# is checked and put in place. The gem holds only the launcher (exe/rusp),
# this file and toolchain.json; everything else is a release asset:
#
#   rusp-framework-<version>.tar.gz          lib/, cli/, vendor/sqlite, gems/, SPINEL_VERSION
#   rusp-cli-<version>-<platform>.tar.gz     the rusp command, compiled
#   spinel-<rev>-<platform>.tar.gz           Spinel, Fluxpinel and the runtime they compile with
#   sqlite-<key>-<platform>.tar.gz           the vendored SQLite compiled as Rusp compiles it
#                                            (key: a hash of vendor/sqlite, its flags included)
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
require "net/http"
require "rubygems/package"
require "tmpdir"
begin
  require "openssl"
rescue LoadError
  nil # no TLS here: https downloads fail and --fix builds from source
end
require "uri"
require "zlib"

module RuspInstaller
  class Error < StandardError; end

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
      @io.puts "  downloading #{label} (#{RuspInstaller.size_text(@total)})" unless @tty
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

  # [bytes, seconds] of the last download (for the line saying it is done).
  @last_fetch = [0, 0.0]
  class << self
    attr_accessor :last_fetch
  end

  # Fetches an asset into dir and checks it against the gem's record.
  # Answers the file; raises Error saying what is wrong.
  def self.fetch(asset, from, dir, version, label = nil)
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

  TRANSIENT = [Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ECONNABORTED, Errno::ETIMEDOUT, Errno::EPIPE,
               Errno::EHOSTUNREACH, Errno::ENETUNREACH, EOFError, Timeout::Error, Net::OpenTimeout, Net::ReadTimeout,
               SocketError, (defined?(OpenSSL) ? OpenSSL::SSL::SSLError : EOFError)].freeze

  # download, up to ATTEMPTS times, each one resuming where the last stopped.
  def self.download_retrying(uri, out, bar)
    File.binwrite(out, "")
    attempt = 1
    begin
      download(uri, out, 0, bar)
    rescue Transient, *TRANSIENT => e
      raise Error, "#{uri}: #{e.message} (#{attempt} attempts)" if attempt >= ATTEMPTS
      attempt += 1
      bar.note("#{e.message}; retrying (#{attempt}/#{ATTEMPTS})...")
      sleep(attempt - 1)
      retry
    end
  end

  def self.download(uri, out, hops, bar)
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
