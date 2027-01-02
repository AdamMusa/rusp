# What `rusp server` changes in the running app without restarting it, on
# the interpreter (Fluxpinel) only: `rusp build` loads this file into the
# sources `rusp server` runs, never into a compiled build.
#
# * A template edit: `rusp server` writes tmp/rusp/views.rb alone (`rusp build
#   --views`, and tmp/rusp/live.rb with the live views' templates); each
#   worker loads them again before its next request, or before its live
#   views render again (the view methods are redefined in place).
# * A method edit in a controller, helper, model, job or mailer (the file's
#   shape unchanged, no method removed): `rusp server` writes the files'
#   methods to tmp/rusp/dev_patch.rb, each in its class; each worker loads it
#   before its next request, and a worker forked later loads it too.
# * A stylesheet edit: stylesheets under app/assets are served from the
#   disk (any digest in the URL), so nothing is rebuilt; the page swaps them.
# * A script edit: the import map's files under app/javascript and
#   vendor/javascript are served from the disk too (never cached), so
#   nothing is rebuilt; the page registers an edited Stimulus controller
#   again.
module Rusp
  module DevReload
    VIEWS = File.join(Dir.pwd, "tmp/rusp/views.rb")
    $rusp_dev_views_mtime = File.exist?(VIEWS) ? File.mtime(VIEWS).to_f : 0.0

    # Loads tmp/rusp/views.rb again when `rusp server` wrote it since.
    #: () -> void
    def self.views
      return unless File.exist?(VIEWS)
      t = File.mtime(VIEWS).to_f
      return if t == $rusp_dev_views_mtime
      $rusp_dev_views_mtime = t
      begin
        load VIEWS
      rescue Exception => e # (a template that compiles but doesn't load: the previous views stay)
        Rusp.log("reloading the views failed: #{e.class}: #{e.message}")
      end
    end

    LIVE = File.join(Dir.pwd, "tmp/rusp/live.rb")
    $rusp_dev_live_mtime = File.exist?(LIVE) ? File.mtime(LIVE).to_f : 0.0

    # Loads tmp/rusp/live.rb (the live views' templates, statics and dispatch)
    # again when `rusp server` wrote it since.
    #: () -> void
    def self.live
      return unless File.exist?(LIVE)
      t = File.mtime(LIVE).to_f
      return if t == $rusp_dev_live_mtime
      $rusp_dev_live_mtime = t
      begin
        load LIVE
      rescue Exception => e # (the previous live templates stay)
        Rusp.log("reloading the live views failed: #{e.class}: #{e.message}")
      end
    end

    PATCH = File.join(Dir.pwd, "tmp/rusp/dev_patch.rb")
    $rusp_dev_patch_mtime = File.exist?(PATCH) ? File.mtime(PATCH).to_f : 0.0

    # Loads tmp/rusp/dev_patch.rb (the methods edited since the app booted:
    # `rusp server` writes it) when it changed; a method that doesn't load
    # leaves the previous ones and shows its error on the page.
    #: () -> void
    def self.methods
      return unless File.exist?(PATCH)
      t = File.mtime(PATCH).to_f
      return if t == $rusp_dev_patch_mtime
      $rusp_dev_patch_mtime = t
      err = File.join(DevLoop::STATE, "boot.txt")
      begin
        load PATCH
        File.delete(err) if File.exist?(err) && File.read(err).start_with?("reloading the edited methods")
      rescue Exception => e
        msg = "reloading the edited methods failed: #{e.class}: #{e.message}\n#{(e.backtrace || []).first(8).join("\n")}"
        Rusp.log(msg)
        File.write(err, msg) if Dir.exist?(DevLoop::STATE)
      end
    end

    # /assets/name-<digest>.css (or /assets/name.css) -> app/assets/**/name.css, "" when none.
    #: (String) -> String
    def self.stylesheet(path)
      m = path.match(%r{\A/assets/(.+?)(?:-[0-9a-f]{8,64})?\.css\z})
      return "" if m.nil?
      name = m[1].to_s
      return "" if name.include?("..")
      Dir.glob(File.join(Dir.pwd, "app/assets/**", name + ".css")).sort.first.to_s
    end

    # /assets/controllers/x-<digest>.js -> app/javascript/controllers/x.js
    # (or vendor/javascript/...), "" when no such file.
    #: (String) -> String
    def self.script(path)
      m = path.match(%r{\A/assets/(.+?)(?:-[0-9a-f]{8,64})?\.(m?js)\z})
      return "" if m.nil?
      name = m[1].to_s + "." + m[2].to_s
      return "" if name.include?("..")
      ["app/javascript/", "vendor/javascript/"].each do |root|
        f = File.join(Dir.pwd, root + name)
        return f if File.file?(f)
      end
      ""
    end

    # Any other file the pages load (images, fonts, icons, media...), as it
    # is on disk now: /assets/x.png (or its fingerprinted name,
    # /assets/x-<digest>.png) -> app/assets/<kind>/x.png, /x.png ->
    # public/x.png; "" when there is none. An edited, new or renamed file is
    # served without a rebuild.
    #: (String) -> String
    def self.file(path)
      return "" unless path.start_with?("/") && !path.include?("..") && !path.include?("\0")
      return stylesheet(path) if path.end_with?(".css")
      return script(path) if path.end_with?(".js") || path.end_with?(".mjs")
      plain = path.sub(/-[0-9a-f]{16}(\.[A-Za-z0-9]+)\z/, "\\1")
      [path, plain].each do |p|
        if p.start_with?("/assets/")
          name = p.delete_prefix("/assets/")
          Dir.glob(File.join(Dir.pwd, "app/assets/*/")).sort.each do |d|
            f = d + name
            return f if File.file?(f)
          end
        end
        f = File.join(Dir.pwd, "public" + p)
        return f if File.file?(f)
      end
      ""
    end
  end

  # The stylesheets and scripts served from disk keep their plain URL in
  # the pages (/assets/application.css): their edits change nothing Turbo
  # tracks in a page (data-turbo-track), so a refresh after a later reload
  # still morphs. Everything else keeps its digest.
  def self.asset_path(name, ext = "")
    n = name.to_s
    return n if n.start_with?("http://") || n.start_with?("https://") || n.start_with?("//") || n.start_with?("data:")
    path = "/" + n.delete_prefix("/")
    path += ext if !ext.empty? && File.extname(path).empty?
    plain = ASSET_PATHS.key?(path) ? path : "/assets" + path
    # (a file on disk keeps its plain URL: served from disk as it is now,
    # and the page swaps it by that URL when it changes; one added since the
    # app booted has no fingerprint yet)
    return Rusp.with_asset_host(plain) unless DevReload.file(plain).empty?
    return Rusp.with_asset_host(path) if plain != path && !DevReload.file(path).empty?
    Rusp.with_asset_host(ASSET_PATHS[path] || ASSET_PATHS["/assets" + path] || path)
  end

  def self.dev_hot_load
    DevReload.views
    DevReload.live
    DevReload.methods
  end

  # Stylesheets, scripts and every other file the pages load, from disk
  # (DevReload.file): an edit shows on the next request, no rebuild. Like
  # the embedded assets, they write no request log lines.
  def self.dev_hot(request)
    dev_hot_load
    verb = request.request_method
    return nil unless verb == "GET" || verb == "HEAD"
    path = request.path
    return nil if File.extname(path).empty? || path.start_with?("/rusp/")
    file = DevReload.file(path)
    return nil if file.empty?
    RequestLog.quiet unless $rusp_rl.nil?
    DevLoop.response(200, Rusp.mime_type(file), File.binread(file))
  end
end
