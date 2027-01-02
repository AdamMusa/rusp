# JavaScript frontends (React, Vue, Svelte, Solid, ... through Vite, or any
# package.json with a build script), built once by `rusp build` with the
# JavaScript runtime of the build machine and embedded in the binary. The
# production server gets one file: no Node, no node_modules, no dist/.
#
#   frontend/package.json + vite.config.js     (or app/frontend/, or the app root)
#   rusp build    -> runs `vite build` once (node or bun, whichever the lockfile
#                     says), embeds tmp/rusp/frontend/dist under /vite/ (hashed files
#                     immutable, a gzip copy of each text file), turns the manifest
#                     into tmp/rusp/vite.rb for vite_javascript_tag & co.
#   rusp server   -> starts Vite's dev server beside the app (its own process
#                     group, restarted if it dies, stopped with the app); the
#                     helpers point at it (HMR).
#
# Rusp never installs packages: without node_modules it stops and prints
# the install command.
#
# An app laid out for vite-plugin-ruby (config/vite.json beside a root
# package.json) keeps that layout: its sourceCodeDir is the frontend's
# source root (the entries' manifest keys are relative to it), its
# development `port` is the dev server's (RUSP_VITE_PORT overrides), and
# Rusp's own base (/vite/), output directory and manifest win over the
# plugin's publicOutputDir.
module RuspCLI
  FRONTEND_DIRS = ["frontend", "app/frontend", "."]
  VITE_CONFIGS = ["vite.config.ts", "vite.config.js", "vite.config.mjs", "vite.config.mts", "vite.config.cjs", "vite.config.cts"]
  FRONTEND_SOURCE_EXTS = [".js", ".jsx", ".ts", ".tsx", ".mjs", ".mts", ".css", ".scss", ".sass", ".less", ".vue", ".svelte"]
  GZIP_TYPES = [".js", ".mjs", ".css", ".html", ".svg", ".json", ".map", ".txt", ".xml", ".wasm", ".ico"]

  # The frontend's directory ("" when the app has none): the first of
  # frontend/, app/frontend/, the app root with a package.json that has a
  # Vite config or a "build" script.
  #: () -> String
  def self.frontend_dir
    FRONTEND_DIRS.each do |d|
      pj = File.join(d, "package.json")
      next unless File.file?(pj)
      return d unless frontend_vite_config(d).empty?
      return d if File.read(pj).match?(/"build"\s*:/)
    end
    ""
  end

  # A setting of config/vite.json for env (its "all" section, then the
  # environment's), "" when unset or when the app has no such file.
  #: (String, String) -> String
  def self.frontend_vite_json(key, env)
    path = "config/vite.json"
    return "" unless File.file?(path)
    data = begin
      YAML.load(File.read(path))
    rescue StandardError
      nil
    end
    return "" unless data.is_a?(Hash)
    v = ""
    ["all", env].each do |sec|
      h = data[sec]
      next unless h.is_a?(Hash)
      x = h[key]
      v = x.to_s unless x.nil? || x.is_a?(Hash) || x.is_a?(Array)
    end
    v
  end

  # Where the frontend's sources are, as Vite's root sees them: the
  # frontend directory, or config/vite.json's sourceCodeDir under it.
  #: (String) -> String
  def self.frontend_source_root(dir)
    scd = frontend_vite_json("sourceCodeDir", "development")
    return dir if scd.empty?
    root = dir == "." ? scd : File.join(dir, scd)
    Dir.exist?(root) ? root : dir
  end

  # The dev server's port: RUSP_VITE_PORT, else config/vite.json's
  # development port, else 5173.
  #: () -> String
  def self.frontend_dev_port
    port = ENV["RUSP_VITE_PORT"].to_s
    port = frontend_vite_json("port", "development") if port.empty?
    port = "5173" unless port.match?(/\A\d+\z/)
    port
  end

  #: (String) -> String
  def self.frontend_vite_config(dir)
    VITE_CONFIGS.each do |c|
      f = File.join(dir, c)
      return f if File.file?(f)
    end
    ""
  end

  #: (String) -> bool
  def self.command_exists?(name)
    system("sh", "-c", "command -v \"$1\" >/dev/null 2>&1", "sh", name) ? true : false
  end

  # The package manager the frontend uses, by its lockfile
  # (RUSP_JS_RUNTIME=bun|node overrides): "bun", "pnpm", "yarn" or "npm".
  #: (String) -> String
  def self.frontend_package_manager(dir)
    rt = ENV["RUSP_JS_RUNTIME"].to_s
    return "bun" if rt == "bun"
    if rt != "node"
      return "bun" if (File.exist?(File.join(dir, "bun.lockb")) || File.exist?(File.join(dir, "bun.lock"))) && command_exists?("bun")
    end
    return "pnpm" if File.exist?(File.join(dir, "pnpm-lock.yaml")) && command_exists?("pnpm")
    return "yarn" if File.exist?(File.join(dir, "yarn.lock")) && command_exists?("yarn")
    return "npm" if command_exists?("npm") && command_exists?("node")
    return "bun" if command_exists?("bun")
    ""
  end

  # The program that runs Vite's own script: node for npm/pnpm/yarn projects, bun for bun's.
  #: (String) -> String
  def self.frontend_js(pm)
    pm == "bun" ? "bun" : "node"
  end

  #: (String) -> String
  def self.frontend_install_command(pm)
    case pm
    when "bun" then "bun install"
    when "pnpm" then "pnpm install --frozen-lockfile"
    when "yarn" then "yarn install --frozen-lockfile"
    else "npm ci"
    end
  end

  # Stops the build when the frontend's packages are not installed: Rusp
  # never fetches them itself.
  #: (String, String) -> void
  def self.frontend_require_packages(dir, pm)
    die("frontend in #{dir}/: no JavaScript runtime found (install Node.js or Bun on the build machine)") if pm.empty?
    return if Dir.exist?(File.join(dir, "node_modules"))
    die("frontend in #{dir}/: node_modules is missing. Install the packages once on this build machine:\n" \
        "  (cd #{dir} && #{frontend_install_command(pm)})\n" \
        "Rusp does not fetch packages itself; the binary it builds needs none of them.")
  end

  # The config Rusp runs Vite with: the app's own vite.config plus
  # base, manifest and output directory (build), or port, origin and CORS
  # (dev server). It lives in node_modules/.rusp/ so that `import "vite"`
  # resolves to the app's Vite; after a build it writes the manifest as
  # tab-separated lines Rusp reads (rusp-manifest.tsv).
  VITE_WRAPPER = <<~'JS'
    // Written by `rusp build` / `rusp server`. Do not edit.
    import { loadConfigFromFile, mergeConfig, version as viteVersion } from "vite"
    import { existsSync, readFileSync, writeFileSync } from "node:fs"
    import { join } from "node:path"

    const e = process.env

    export default async (env) => {
      const loaded = e.RUSP_VITE_USER_CONFIG ? await loadConfigFromFile(env, e.RUSP_VITE_USER_CONFIG, e.RUSP_VITE_ROOT) : null
      const user = loaded ? loaded.config : {}
      const base = user.base && user.base !== "/" && user.base !== "./" ? user.base : "/vite/"
      const rusp = { root: user.root || e.RUSP_VITE_ROOT, base, plugins: [ruspSettings(env, base), ruspManifest(base)] }
      return mergeConfig(user, rusp)
    }

    // Rusp's base, output directory, manifest and dev server, applied after
    // every other plugin's config hook (one may set its own, as
    // vite-plugin-ruby does from config/vite.json).
    function ruspSettings(env, base) {
      return {
        name: "rusp-settings",
        enforce: "post",
        config() {
          const port = Number(e.RUSP_VITE_PORT || 5173)
          if (env.command === "build") return { base, build: { manifest: true, outDir: e.RUSP_VITE_OUT_DIR, emptyOutDir: true } }
          // the client's socket port: server.ws from Vite 8.1, server.hmr before
          const [major, minor] = String(viteVersion || "0.0").split(".").map(Number)
          const sock = major > 8 || (major === 8 && minor >= 1) ? { ws: { clientPort: port } } : { hmr: { clientPort: port } }
          return { base, server: { port, strictPort: true, origin: e.RUSP_VITE_ORIGIN, cors: true, ...sock } }
        },
      }
    }

    function ruspManifest(base) {
      return {
        name: "rusp-manifest",
        apply: "build",
        closeBundle() {
          const out = e.RUSP_VITE_OUT_DIR
          let file = join(out, ".vite", "manifest.json")
          if (!existsSync(file)) file = join(out, "manifest.json")
          if (!existsSync(file)) return
          const m = JSON.parse(readFileSync(file, "utf8"))
          const clean = (s) => String(s).replace(/[\t\n,]/g, "")
          let tsv = `base\t${base}\n`
          for (const [key, c] of Object.entries(m)) {
            tsv += [clean(key), clean(c.file), (c.css || []).map(clean).join(","), (c.imports || []).map(clean).join(","), c.isEntry ? "1" : "0"].join("\t") + "\n"
          }
          writeFileSync(e.RUSP_VITE_MANIFEST, tsv)
        },
      }
    }
  JS

  #: (String) -> String
  def self.frontend_wrapper(dir)
    wdir = File.join(dir, "node_modules/.rusp")
    mkdir_p(wdir)
    path = File.join(wdir, "vite.config.mjs")
    File.write(path, VITE_WRAPPER) unless File.exist?(path) && File.read(path) == VITE_WRAPPER
    File.expand_path(path)
  end

  # Every source file of the frontend (not node_modules), with its mtime:
  # a frontend whose sources did not change is not built again.
  #: (String) -> String
  def self.frontend_stamp(dir)
    s = +""
    src = frontend_source_root(dir)
    if src != dir
      Dir.glob(File.join(src, "**/*")).sort.each do |f|
        s << f << " " << File.mtime(f).to_f.to_s << "\n" unless File.directory?(f)
      end
    end
    Dir.children(dir).sort.each do |c|
      next if c == "node_modules" || c == "dist" || c == "build" || c.start_with?(".")
      path = File.join(dir, c)
      files = File.directory?(path) ? Dir.glob(File.join(path, "**/*")).sort : [path]
      next if dir == "." && !File.directory?(path) && !c.match?(/\.(json|js|mjs|cjs|ts|mts|html)\z/)
      next if dir == "." && File.directory?(path) && !%w[src frontend javascript public].include?(c)
      files.each do |f|
        next if File.directory?(f)
        s << f << " " << File.mtime(f).to_f.to_s << "\n"
      end
    end
    s
  end

  # Runs argv in dir with env; true on success.
  #: (Hash[String, String], Array[String], String) -> bool
  def self.frontend_run(env, argv, dir)
    pid = Process.spawn(env, *argv, chdir: dir)
    _, st = Process.wait2(pid)
    st.success?
  end

  # Source files a template may name as entries (aliases, development).
  #: (String) -> Array[String]
  def self.frontend_sources(dir)
    out = [""]
    out.pop
    dir = frontend_source_root(dir)
    Dir.children(dir).sort.each do |c|
      next if c == "node_modules" || c == "dist" || c == "build" || c.start_with?(".")
      path = File.join(dir, c)
      next unless File.directory?(path)
      Dir.glob(File.join(path, "**/*")).sort.each do |f|
        next if File.directory?(f)
        out << f.delete_prefix(dir + "/") if FRONTEND_SOURCE_EXTS.include?(File.extname(f).downcase)
      end
    end
    out << "index.html" if File.file?(File.join(dir, "index.html"))
    out
  end

  # The names a template may use for the manifest key `key`
  # ("src/main.jsx": itself, "src/main", "main.jsx", "main").
  #: (String) -> Array[String]
  def self.frontend_aliases(key)
    out = [key]
    ext = File.extname(key)
    bare = ext.empty? ? key : key[0, key.size - ext.size].to_s
    out << bare
    ["src/entrypoints/", "entrypoints/", "src/", "app/frontend/", "frontend/"].each do |pre|
      if key.start_with?(pre)
        out << key.delete_prefix(pre)
        out << bare.delete_prefix(pre)
      end
    end
    out << File.basename(key)
    out << File.basename(bare)
    out.uniq
  end

  # The frontend's files to embed, as [url, file, gzip file or "", Cache-Control or ""];
  # writes tmp/rusp/vite.rb. Empty when the app has no frontend.
  #: (bool) -> Array[Array[String]]
  def self.compile_frontend(dev)
    out = [["", "", "", ""]].first(0)
    dir = frontend_dir
    code = +"# Generated by `rusp build` from the frontend. Do not edit.\n"
    if dir.empty?
      File.write("#{gen_dir}/vite.rb", code)
      return out
    end
    vite = !frontend_vite_config(dir).empty?
    devserver = ENV["RUSP_VITE_DEV_SERVER"].to_s.delete_suffix("/")
    pm = frontend_package_manager(dir)
    if dev && vite && !devserver.empty?
      # `rusp server`: Vite's dev server serves the sources; the helpers
      # point at it. Only the single-page app's index.html is embedded,
      # its script tags pointing at the dev server too.
      base = "/vite/"
      code << "Rusp.vite_base(#{base.dump})\n"
      code << "Rusp.build_asset_version(\"dev\")\n"
      frontend_sources(dir).each do |k|
        frontend_aliases(k).each { |a| code << "Rusp.vite_alias(#{a.dump}, #{k.dump})\n" }
      end
      idx = File.join(dir, "index.html")
      if File.file?(idx)
        mkdir_p("#{gen_dir}/frontend")
        html = frontend_dev_index(File.read(idx), devserver + base.delete_suffix("/"), File.read(File.join(dir, "package.json")).include?("@vitejs/plugin-react"))
        # (named by its content: an embedded blob's compiled C is cached by
        # its path, so a changed file needs a new name to be seen)
        Dir.glob("#{gen_dir}/frontend/dev-index*.html").each { |f| File.delete(f) }
        dev_index = "#{gen_dir}/frontend/dev-index-#{Rusp::Digest::SHA256.hexdigest(html)[0, 12]}.html"
        File.write(dev_index, html)
        out << [base + "index.html", dev_index, "", "no-cache"]
      end
      File.write("#{gen_dir}/vite.rb", code)
      status("frontend", "#{dir}/ served by Vite's dev server at #{devserver}")
      return out
    end
    frontend_require_packages(dir, pm)
    root = File.expand_path(dir)
    dist = File.expand_path("#{gen_dir}/frontend/dist")
    tsv = File.expand_path("#{gen_dir}/frontend/rusp-manifest.tsv")
    stampf = "#{gen_dir}/frontend/stamp"
    stamp = frontend_stamp(dir) + pm + "\n" + (vite ? "vite" : "script") + "\n"
    mkdir_p("#{gen_dir}/frontend")
    fresh = File.exist?(stampf) && File.read(stampf) == stamp && Dir.exist?(dist) && (!vite || File.exist?(tsv))
    if fresh
      status("frontend", "#{dir}/ unchanged since the last build")
    elsif vite
      js = frontend_js(pm)
      bin = File.join(root, "node_modules/vite/bin/vite.js")
      die("frontend in #{dir}/: node_modules/vite is missing; (cd #{dir} && #{frontend_install_command(pm)})") unless File.exist?(bin)
      env = { "RUSP_VITE_USER_CONFIG" => File.expand_path(frontend_vite_config(dir)), "RUSP_VITE_ROOT" => root,
              "RUSP_VITE_OUT_DIR" => dist, "RUSP_VITE_MANIFEST" => tsv, "NODE_ENV" => "production" }
      File.delete(tsv) if File.exist?(tsv)
      status("frontend", "vite build (#{js}) in #{dir}/")
      t0 = Time.now
      ok = frontend_run(env, [js, bin, "build", "--config", frontend_wrapper(dir), "--logLevel", "warn"], root)
      die("frontend build failed (see above)") unless ok && File.exist?(tsv)
      status("frontend", "built in #{(Time.now - t0).round(1)}s")
      File.write(stampf, stamp)
    else
      # Any other frontend: its own build script, output in dist/ (or
      # build/, or package.json's "rusp": { "outDir": "..." }).
      status("frontend", "#{pm} run build in #{dir}/")
      ok = frontend_run({ "NODE_ENV" => "production" }, [pm, "run", "build"], root)
      die("frontend build failed (see above)") unless ok
      od = File.read(File.join(dir, "package.json")).match(/"outDir"\s*:\s*"([^"]+)"/)
      src = od ? File.join(dir, od[1].to_s) : (Dir.exist?(File.join(dir, "dist")) ? File.join(dir, "dist") : File.join(dir, "build"))
      die("frontend build wrote no #{src}/ (set \"rusp\": { \"outDir\": \"...\" } in package.json)") unless Dir.exist?(src)
      system("rm", "-rf", dist)
      mkdir_p(File.dirname(dist))
      system("cp", "-R", src, dist)
      File.write(stampf, stamp)
    end
    base = "/"
    if vite
      body = +""
      File.read(tsv).each_line do |line|
        f = line.chomp.split("\t", -1)
        if f[0] == "base"
          base = f[1].to_s
          next
        end
        next if f.size < 5
        body << "Rusp.vite_chunk(#{f[0].to_s.dump}, #{f[1].to_s.dump}, #{f[2].to_s.dump}, #{f[3].to_s.dump})\n"
      end
      # aliases: entries' first, so "app" names an entry before a chunk
      [true, false].each do |entries|
        File.read(tsv).each_line do |line|
          f = line.chomp.split("\t", -1)
          next if f.size < 5 || (f[4] == "1") != entries || f[0].to_s.start_with?("_") # (shared chunks: no names)
          frontend_aliases(f[0].to_s).each { |a| body << "Rusp.vite_alias(#{a.dump}, #{f[0].to_s.dump})\n" }
        end
      end
      version = Rusp::Digest::SHA256.hexdigest(File.read(tsv))[0, 16]
      code << "Rusp.vite_base(#{base.dump})\n" << body
      code << "Rusp.build_asset_version(#{version.dump})\n"
    end
    File.write("#{gen_dir}/vite.rb", code)
    gzdir = "#{gen_dir}/frontend/gz"
    system("rm", "-rf", gzdir)
    Dir.glob(File.join(dist, "**/*"), File::FNM_DOTMATCH).sort.each do |f|
      next if File.directory?(f)
      rel = f.delete_prefix(dist + "/")
      next if rel.start_with?(".vite/") || rel == "manifest.json" && vite
      url = base + rel
      cc = ""
      cc = "no-cache" if rel.end_with?(".html")
      cc = "public, max-age=31536000, immutable" if vite && rel.start_with?("assets/")
      gz = ""
      if GZIP_TYPES.include?(File.extname(f).downcase) && File.size(f) > 1024
        gz = File.join(gzdir, rel + ".gz")
        mkdir_p(File.dirname(gz))
        system("sh", "-c", "gzip -9 -n -c \"$1\" > \"$2\"", "sh", f, gz)
        gz = "" if !File.exist?(gz) || File.size(gz) >= File.size(f)
      end
      out << [url, f, gz, cc]
    end
    status("frontend", "#{out.size} files embedded under #{base}") unless dev
    out
  end

  # The single-page app's index.html for the dev server: Vite's client
  # (and plugin-react's preamble) first, its own script and stylesheet
  # URLs on the dev server.
  #: (String, String, bool) -> String
  def self.frontend_dev_index(html, origin, react)
    pre = +"\n    <script type=\"module\" src=\"#{origin}/@vite/client\"></script>\n"
    if react
      pre << "    <script type=\"module\">\n" \
             "import RefreshRuntime from \"#{origin}/@react-refresh\"\n" \
             "RefreshRuntime.injectIntoGlobalHook(window)\n" \
             "window.$RefreshReg$ = () => {}\n" \
             "window.$RefreshSig$ = () => (type) => type\n" \
             "window.__vite_plugin_react_preamble_installed__ = true\n" \
             "    </script>\n"
    end
    h = html.sub(/<head[^>]*>/) { |m| m + pre }
    h = h.gsub(/(<script\b[^>]*\bsrc=")\/(?!\/)/) { |m| m.delete_suffix("/") + origin + "/" }
    h.gsub(/(<link\b[^>]*\bhref=")\/(?!\/)/) { |m| m.delete_suffix("/") + origin + "/" }
  end

  # Does the app need rusp/view/vite (a Vite frontend, or a vite_ helper)?
  #: () -> bool
  def self.vite_used?
    return true if !frontend_dir.empty? && !frontend_vite_config(frontend_dir).empty?
    app_glob("app/**/*.erb").each { |f| return true if File.read(f).include?("vite_") }
    false
  end

  # ---- rusp server: the frontend's dev server -------------------------------------

  # Starts Vite's dev server (or the package's "dev" script) in its own
  # process group, so stopping it stops everything it started. 0 when the
  # app has no frontend to serve.
  #: () -> Integer
  def self.frontend_dev_start
    dir = frontend_dir
    return 0 if dir.empty? || ENV["RUSP_VITE"] == "0"
    pm = frontend_package_manager(dir)
    unless Dir.exist?(File.join(dir, "node_modules"))
      status("note", "#{dir}/node_modules is missing, so the frontend's dev server is not started:")
      status("", "(cd #{dir} && #{frontend_install_command(pm)})")
      return 0
    end
    root = File.expand_path(dir)
    if frontend_vite_config(dir).empty?
      return 0 unless File.read(File.join(dir, "package.json")).match?(/"dev"\s*:/)
      return Process.spawn(pm, "run", "dev", chdir: root, pgroup: true)
    end
    port = frontend_dev_port
    origin = ENV["RUSP_VITE_DEV_SERVER"].to_s
    env = { "RUSP_VITE_USER_CONFIG" => File.expand_path(frontend_vite_config(dir)), "RUSP_VITE_ROOT" => root,
            "RUSP_VITE_PORT" => port, "RUSP_VITE_ORIGIN" => origin }
    bin = File.join(root, "node_modules/vite/bin/vite.js")
    Process.spawn(env, frontend_js(pm), bin, "--config", frontend_wrapper(dir), chdir: root, pgroup: true)
  end

  # Under `rusp server`: sets RUSP_VITE_DEV_SERVER (inherited by the
  # builds and the app) when the app has a Vite frontend.
  #: () -> void
  def self.frontend_dev_env
    dir = frontend_dir
    return if dir.empty? || frontend_vite_config(dir).empty? || ENV["RUSP_VITE"] == "0"
    return unless Dir.exist?(File.join(dir, "node_modules"))
    port = frontend_dev_port
    ENV["RUSP_VITE_DEV_SERVER"] = "http://localhost:#{port}" if ENV["RUSP_VITE_DEV_SERVER"].to_s.empty?
  end

  # TERM to the process group, then KILL after two seconds.
  #: (Integer) -> void
  def self.stop_group(pid)
    return if pid <= 0
    begin
      Process.kill("TERM", -pid)
    rescue StandardError
      nil
    end
    i = 0
    while i < 40
      done = begin
        Process.wait(pid, Process::WNOHANG)
      rescue StandardError
        pid
      end
      return unless done.nil?
      sleep 0.05
      i += 1
    end
    begin
      Process.kill("KILL", -pid)
      Process.wait(pid)
    rescue StandardError
      nil
    end
  end

  #: (Integer) -> void
  def self.stop_child(pid)
    return if pid <= 0
    begin
      # (Windows: Ruby sends a process there no TERM; KILL ends it)
      Process.kill(windows_host? ? "KILL" : "TERM", pid)
      Process.wait(pid)
    rescue StandardError
      nil
    end
  end
end
