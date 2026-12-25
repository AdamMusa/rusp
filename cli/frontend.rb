# JavaScript frontends (React, Vue, Svelte, Solid, ... through Vite, or any
# package.json with a build script), built once by `facet build` with the
# JavaScript runtime of the build machine and embedded in the binary. The
# production server gets one file: no Node, no node_modules, no dist/.
#
#   frontend/package.json + vite.config.js     (or app/frontend/, or the app root)
#   facet build    -> runs `vite build` once (node or bun, whichever the lockfile
#                     says), embeds build/frontend/dist under /vite/ (hashed files
#                     immutable, a gzip copy of each text file), turns the manifest
#                     into build/vite.rb for vite_javascript_tag & co.
#   facet server   -> starts Vite's dev server beside the app (its own process
#                     group, restarted if it dies, stopped with the app); the
#                     helpers point at it (HMR).
#
# Facet never installs packages: without node_modules it stops and prints
# the install command.
module FacetCLI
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
  # (FACET_JS_RUNTIME=bun|node overrides): "bun", "pnpm", "yarn" or "npm".
  #: (String) -> String
  def self.frontend_package_manager(dir)
    rt = ENV["FACET_JS_RUNTIME"].to_s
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

  # Stops the build when the frontend's packages are not installed: Facet
  # never fetches them itself.
  #: (String, String) -> void
  def self.frontend_require_packages(dir, pm)
    die("frontend in #{dir}/: no JavaScript runtime found (install Node.js or Bun on the build machine)") if pm.empty?
    return if Dir.exist?(File.join(dir, "node_modules"))
    die("frontend in #{dir}/: node_modules is missing. Install the packages once on this build machine:\n" \
        "  (cd #{dir} && #{frontend_install_command(pm)})\n" \
        "Facet does not fetch packages itself; the binary it builds needs none of them.")
  end

  # The config Facet runs Vite with: the app's own vite.config plus
  # base, manifest and output directory (build), or port, origin and CORS
  # (dev server). It lives in node_modules/.facet/ so that `import "vite"`
  # resolves to the app's Vite; after a build it writes the manifest as
  # tab-separated lines Facet reads (facet-manifest.tsv).
  VITE_WRAPPER = <<~'JS'
    // Written by `facet build` / `facet server`. Do not edit.
    import { loadConfigFromFile, mergeConfig } from "vite"
    import { existsSync, readFileSync, writeFileSync } from "node:fs"
    import { join } from "node:path"

    const e = process.env

    export default async (env) => {
      const loaded = e.FACET_VITE_USER_CONFIG ? await loadConfigFromFile(env, e.FACET_VITE_USER_CONFIG, e.FACET_VITE_ROOT) : null
      const user = loaded ? loaded.config : {}
      const base = user.base && user.base !== "/" && user.base !== "./" ? user.base : "/vite/"
      const facet = { root: user.root || e.FACET_VITE_ROOT, base, plugins: [facetManifest(base)] }
      if (env.command === "build") {
        facet.build = { manifest: true, outDir: e.FACET_VITE_OUT_DIR, emptyOutDir: true }
      } else {
        facet.server = { port: Number(e.FACET_VITE_PORT || 5173), strictPort: true, origin: e.FACET_VITE_ORIGIN, cors: true }
      }
      return mergeConfig(user, facet)
    }

    function facetManifest(base) {
      return {
        name: "facet-manifest",
        apply: "build",
        closeBundle() {
          const out = e.FACET_VITE_OUT_DIR
          let file = join(out, ".vite", "manifest.json")
          if (!existsSync(file)) file = join(out, "manifest.json")
          if (!existsSync(file)) return
          const m = JSON.parse(readFileSync(file, "utf8"))
          const clean = (s) => String(s).replace(/[\t\n,]/g, "")
          let tsv = `base\t${base}\n`
          for (const [key, c] of Object.entries(m)) {
            tsv += [clean(key), clean(c.file), (c.css || []).map(clean).join(","), (c.imports || []).map(clean).join(","), c.isEntry ? "1" : "0"].join("\t") + "\n"
          }
          writeFileSync(e.FACET_VITE_MANIFEST, tsv)
        },
      }
    }
  JS

  #: (String) -> String
  def self.frontend_wrapper(dir)
    wdir = File.join(dir, "node_modules/.facet")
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
  # ("src/inertia.jsx": itself, "src/inertia", "inertia.jsx", "inertia").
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
  # writes build/vite.rb. Empty when the app has no frontend.
  #: (bool) -> Array[Array[String]]
  def self.compile_frontend(dev)
    out = [["", "", "", ""]].first(0)
    dir = frontend_dir
    code = +"# Generated by `facet build` from the frontend. Do not edit.\n"
    if dir.empty?
      File.write("build/vite.rb", code)
      return out
    end
    vite = !frontend_vite_config(dir).empty?
    devserver = ENV["FACET_VITE_DEV_SERVER"].to_s.delete_suffix("/")
    pm = frontend_package_manager(dir)
    if dev && vite && !devserver.empty?
      # `facet server`: Vite's dev server serves the sources; the helpers
      # point at it. Only the single-page app's index.html is embedded,
      # its script tags pointing at the dev server too.
      base = "/vite/"
      code << "Facet.vite_base(#{base.dump})\n"
      code << "Facet.inertia_build_version(\"dev\") if $facet_inertia\n"
      frontend_sources(dir).each do |k|
        frontend_aliases(k).each { |a| code << "Facet.vite_alias(#{a.dump}, #{k.dump})\n" }
      end
      idx = File.join(dir, "index.html")
      if File.file?(idx)
        mkdir_p("build/frontend")
        html = frontend_dev_index(File.read(idx), devserver + base.delete_suffix("/"), File.read(File.join(dir, "package.json")).include?("@vitejs/plugin-react"))
        # (named by its content: an embedded blob's compiled C is cached by
        # its path, so a changed file needs a new name to be seen)
        Dir.glob("build/frontend/dev-index*.html").each { |f| File.delete(f) }
        dev_index = "build/frontend/dev-index-#{Facet::Digest::SHA256.hexdigest(html)[0, 12]}.html"
        File.write(dev_index, html)
        out << [base + "index.html", dev_index, "", "no-cache"]
      end
      File.write("build/vite.rb", code)
      say "    frontend  #{dir}/ served by Vite's dev server at #{devserver}"
      return out
    end
    frontend_require_packages(dir, pm)
    root = File.expand_path(dir)
    dist = File.expand_path("build/frontend/dist")
    tsv = File.expand_path("build/frontend/facet-manifest.tsv")
    stampf = "build/frontend/stamp"
    stamp = frontend_stamp(dir) + pm + "\n" + (vite ? "vite" : "script") + "\n"
    mkdir_p("build/frontend")
    fresh = File.exist?(stampf) && File.read(stampf) == stamp && Dir.exist?(dist) && (!vite || File.exist?(tsv))
    if fresh
      say "    frontend  #{dir}/ unchanged since the last build"
    elsif vite
      js = frontend_js(pm)
      bin = File.join(root, "node_modules/vite/bin/vite.js")
      die("frontend in #{dir}/: node_modules/vite is missing; (cd #{dir} && #{frontend_install_command(pm)})") unless File.exist?(bin)
      env = { "FACET_VITE_USER_CONFIG" => File.expand_path(frontend_vite_config(dir)), "FACET_VITE_ROOT" => root,
              "FACET_VITE_OUT_DIR" => dist, "FACET_VITE_MANIFEST" => tsv, "NODE_ENV" => "production" }
      File.delete(tsv) if File.exist?(tsv)
      say "    frontend  vite build (#{js}) in #{dir}/"
      t0 = Time.now
      ok = frontend_run(env, [js, bin, "build", "--config", frontend_wrapper(dir), "--logLevel", "warn"], root)
      die("frontend build failed (see above)") unless ok && File.exist?(tsv)
      say "    frontend  built in #{(Time.now - t0).round(1)}s"
      File.write(stampf, stamp)
    else
      # Any other frontend: its own build script, output in dist/ (or
      # build/, or package.json's "facet": { "outDir": "..." }).
      say "    frontend  #{pm} run build in #{dir}/"
      ok = frontend_run({ "NODE_ENV" => "production" }, [pm, "run", "build"], root)
      die("frontend build failed (see above)") unless ok
      od = File.read(File.join(dir, "package.json")).match(/"outDir"\s*:\s*"([^"]+)"/)
      src = od ? File.join(dir, od[1].to_s) : (Dir.exist?(File.join(dir, "dist")) ? File.join(dir, "dist") : File.join(dir, "build"))
      die("frontend build wrote no #{src}/ (set \"facet\": { \"outDir\": \"...\" } in package.json)") unless Dir.exist?(src)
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
        body << "Facet.vite_chunk(#{f[0].to_s.dump}, #{f[1].to_s.dump}, #{f[2].to_s.dump}, #{f[3].to_s.dump})\n"
      end
      # aliases: entries' first, so "app" names an entry before a chunk
      [true, false].each do |entries|
        File.read(tsv).each_line do |line|
          f = line.chomp.split("\t", -1)
          next if f.size < 5 || (f[4] == "1") != entries || f[0].to_s.start_with?("_") # (shared chunks: no names)
          frontend_aliases(f[0].to_s).each { |a| body << "Facet.vite_alias(#{a.dump}, #{f[0].to_s.dump})\n" }
        end
      end
      version = Facet::Digest::SHA256.hexdigest(File.read(tsv))[0, 16]
      code << "Facet.vite_base(#{base.dump})\n" << body
      code << "Facet.inertia_build_version(#{version.dump}) if $facet_inertia\n"
    end
    File.write("build/vite.rb", code)
    gzdir = "build/frontend/gz"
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
    say "    frontend  #{out.size} files embedded under #{base}" unless dev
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

  # Does the app use Inertia (render inertia:, inertia_share, render_inertia)?
  #: () -> bool
  def self.inertia_used?
    (Dir.glob("app/**/*.rb") + Dir.glob("lib/**/*.rb")).each do |f|
      return true if File.read(f).match?(/\brender[\s(]+inertia:|\brender_inertia\b|\binertia_share\b/)
    end
    false
  end

  # Does the app need facet/view/vite (a Vite frontend, or a vite_ helper)?
  #: () -> bool
  def self.vite_used?
    return true if !frontend_dir.empty? && !frontend_vite_config(frontend_dir).empty?
    Dir.glob("app/**/*.erb").each { |f| return true if File.read(f).include?("vite_") }
    false
  end

  # `render inertia: "X", props: {...}` -> `render_inertia inertia: "X", props: {...}`
  # (render's keywords stay as they are); `inertia_share do` (a block of
  # shared props in a controller class) -> `def facet_inertia_shared`, its
  # `end` closing the method. Line for line, so file:line stays right.
  #: (String) -> String
  def self.gen_inertia(src)
    return src unless src.include?("inertia")
    out = +""
    src.each_line do |line|
      l = line.gsub(/\brender(\s*\(\s*|\s+)inertia:/) { |m| "render_inertia" + m[6..].to_s }
      l = l.sub(/\A(\s*)inertia_share\s+do\s*(#.*)?\n?\z/) { |m| m[/\A\s*/].to_s + "def facet_inertia_shared\n" }
      out << l
    end
    out
  end

  # ---- facet server: the frontend's dev server -------------------------------------

  # Starts Vite's dev server (or the package's "dev" script) in its own
  # process group, so stopping it stops everything it started. 0 when the
  # app has no frontend to serve.
  #: () -> Integer
  def self.frontend_dev_start
    dir = frontend_dir
    return 0 if dir.empty? || ENV["FACET_VITE"] == "0"
    pm = frontend_package_manager(dir)
    unless Dir.exist?(File.join(dir, "node_modules"))
      say "        note  #{dir}/node_modules is missing, so the frontend's dev server is not started:"
      say "              (cd #{dir} && #{frontend_install_command(pm)})"
      return 0
    end
    root = File.expand_path(dir)
    if frontend_vite_config(dir).empty?
      return 0 unless File.read(File.join(dir, "package.json")).match?(/"dev"\s*:/)
      return Process.spawn(pm, "run", "dev", chdir: root, pgroup: true)
    end
    port = ENV["FACET_VITE_PORT"].to_s
    port = "5173" if port.empty?
    origin = ENV["FACET_VITE_DEV_SERVER"].to_s
    env = { "FACET_VITE_USER_CONFIG" => File.expand_path(frontend_vite_config(dir)), "FACET_VITE_ROOT" => root,
            "FACET_VITE_PORT" => port, "FACET_VITE_ORIGIN" => origin }
    bin = File.join(root, "node_modules/vite/bin/vite.js")
    Process.spawn(env, frontend_js(pm), bin, "--config", frontend_wrapper(dir), chdir: root, pgroup: true)
  end

  # Under `facet server`: sets FACET_VITE_DEV_SERVER (inherited by the
  # builds and the app) when the app has a Vite frontend.
  #: () -> void
  def self.frontend_dev_env
    dir = frontend_dir
    return if dir.empty? || frontend_vite_config(dir).empty? || ENV["FACET_VITE"] == "0"
    return unless Dir.exist?(File.join(dir, "node_modules"))
    port = ENV["FACET_VITE_PORT"].to_s
    port = "5173" if port.empty?
    ENV["FACET_VITE_DEV_SERVER"] = "http://localhost:#{port}" if ENV["FACET_VITE_DEV_SERVER"].to_s.empty?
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
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue StandardError
      nil
    end
  end
end
