# Why a prebuilt program (spinel, Fluxpinel, the rusp command) does not
# start on this machine, in words a user can act on: the program is run
# once, and the dynamic loader's complaint is read back as the library or
# system version it wants and the package that provides it on this
# distribution. The launcher (exe/rusp, from the installed framework) and
# the rusp command (rusp check, rusp server) both use it.
module RuspLoad
  # "" when the program starts (or fails for another reason than loading);
  # otherwise what is missing and how to install it.
  #: (String) -> String
  def self.problem(bin)
    # (once per binary as it is: the preloader's commands inherit the answer)
    key = File.file?(bin) ? "#{bin} #{File.size(bin)} #{File.mtime(bin).to_f}" : bin
    @problems ||= {}
    @problems[key] ||= explain(bin, run(bin), os_family)
  end

  # What bin prints when run with --version (the loader's message when it
  # cannot start; the error when it cannot be run at all).
  #: (String) -> String
  def self.run(bin)
    IO.popen([bin, "--version"], err: [:child, :out]) { |io| io.read }.to_s
  rescue SystemCallError => e
    e.message
  end

  # The loader's message (out) of bin, explained for a system of family
  # (debian, fedora, arch, suse, alpine, macos or "").
  #: (String, String, String) -> String
  def self.explain(bin, out, family)
    name = File.basename(bin)
    lib = out[/error while loading shared libraries: ([^:\s]+): cannot open shared object file/, 1].to_s
    unless lib.empty?
      return "#{name} needs the shared library #{lib}, which this system does not have.\n" +
             install_hint(lib, family)
    end
    glibc = out[/version `GLIBC_([0-9.]+)' not found/, 1].to_s
    unless glibc.empty?
      return "#{name} needs glibc #{glibc} or newer; this system has glibc #{glibc_version}.\n" \
             "Rusp's prebuilt toolchain needs glibc 2.28 or newer (Debian 10, Ubuntu 18.10, RHEL 8, Fedora 29 and later): " \
             "update the system, or set SPINEL to a Spinel built on it (docs/installation.md)."
    end
    if out.include?("not found (required by") && out.include?("version `")
      return "#{name} needs a newer system library: #{out.lines.first.to_s.strip}"
    end
    dylib = out[/Library not loaded: (\S+)/, 1].to_s
    unless dylib.empty?
      return "#{name} needs #{dylib}, which this Mac does not have.\n" + install_hint(File.basename(dylib), family)
    end
    mac = out[/built for macOS ([0-9.]+) which is newer than running OS/, 1].to_s
    unless mac.empty?
      return "#{name} needs macOS #{mac} or newer; update macOS, or set SPINEL to a Spinel built on this Mac (docs/installation.md)."
    end
    if family == "alpine" || (out.include?("No such file or directory") && !Dir.glob("/lib/ld-musl-*").empty?)
      return "#{name} is built for glibc, and this system uses musl (Alpine): build Spinel from source (docs/installation.md#alpine-and-musl)."
    end
    ""
  end

  # The package that provides lib, and the command that installs it.
  #: (String, String) -> String
  def self.install_hint(lib, family)
    pkg = package(lib, family)
    cmd = case family
          when "debian" then "sudo apt install"
          when "fedora" then "sudo dnf install"
          when "arch" then "sudo pacman -S"
          when "suse" then "sudo zypper install"
          when "alpine" then "sudo apk add"
          when "macos" then "brew install"
          else ""
          end
    return "Install it with: #{cmd} #{pkg}" if !pkg.empty? && !cmd.empty?
    case family
    when "debian" then "Find the package that provides it with: apt-file search #{lib}"
    when "fedora" then "Find the package that provides it with: dnf provides '*/#{lib}'"
    when "arch" then "Find the package that provides it with: pacman -F #{lib}"
    when "suse" then "Find the package that provides it with: zypper search --provides #{lib}"
    else "Install the package of your system that provides #{lib}."
    end
  end

  # The package of family that holds lib ("" when not known).
  #: (String, String) -> String
  def self.package(lib, family)
    base = lib.sub(/\.so(\.[0-9.]*)?\z/, "").sub(/(\.[0-9]+)*\.dylib\z/, "")
    major = lib[/\.so\.([0-9]+)/, 1].to_s
    case base
    when "libcrypt"
      return { "debian" => "libcrypt1", "fedora" => "libxcrypt-compat", "arch" => "libxcrypt-compat", "suse" => "libcrypt1" }[family].to_s if major == "1"
      { "debian" => "libcrypt1", "fedora" => "libxcrypt", "arch" => "libxcrypt", "suse" => "libcrypt1" }[family].to_s
    when "libffi"
      { "debian" => "libffi#{major}", "fedora" => "libffi", "arch" => "libffi", "suse" => "libffi#{major}", "macos" => "libffi" }[family].to_s
    when "libssl", "libcrypto"
      if major == "1"
        { "debian" => "libssl1.1", "fedora" => "openssl1.1", "arch" => "openssl-1.1", "suse" => "libopenssl1_1" }[family].to_s
      else
        { "debian" => "libssl3", "fedora" => "openssl-libs", "arch" => "openssl", "suse" => "libopenssl3", "macos" => "openssl@3" }[family].to_s
      end
    when "libz"
      { "debian" => "zlib1g", "fedora" => "zlib", "arch" => "zlib", "suse" => "libz1" }[family].to_s
    when "libyaml-0"
      { "debian" => "libyaml-0-2", "fedora" => "libyaml", "arch" => "libyaml", "suse" => "libyaml-0-2" }[family].to_s
    when "libgcc_s"
      { "debian" => "libgcc-s1", "fedora" => "libgcc", "arch" => "gcc-libs", "suse" => "libgcc_s1" }[family].to_s
    else ""
    end
  end

  # debian, fedora, arch, suse, alpine (from /etc/os-release's ID and
  # ID_LIKE), macos, or "".
  #: () -> String
  def self.os_family
    return "macos" if RUBY_PLATFORM.include?("darwin")
    text = File.exist?("/etc/os-release") ? File.read("/etc/os-release") : ""
    ids = ""
    text.each_line do |l|
      ids += " " + l.split("=", 2)[1].to_s.delete("\"'").strip if l.start_with?("ID=") || l.start_with?("ID_LIKE=")
    end
    ids = " #{ids} "
    return "debian" if ids.include?(" debian ") || ids.include?(" ubuntu ")
    return "fedora" if ids.include?(" fedora ") || ids.include?(" rhel ") || ids.include?(" centos ")
    return "arch" if ids.include?(" arch ")
    return "suse" if ids.include?("suse")
    return "alpine" if ids.include?(" alpine ")
    ""
  end

  #: () -> String
  def self.glibc_version
    v = run_quiet(["getconf", "GNU_LIBC_VERSION"])[/([0-9]+\.[0-9]+)/, 1].to_s
    v.empty? ? "unknown" : v
  end

  #: (Array[String]) -> String
  def self.run_quiet(argv)
    IO.popen(argv, err: File::NULL) { |io| io.read }.to_s
  rescue SystemCallError
    ""
  end
end
