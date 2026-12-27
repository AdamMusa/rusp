# Offline support (docs/offline.md):
#
#   rusp generate pwa        (or: rusp generate offline)
#
# writes the progressive web app's files -- app/views/pwa/manifest.json.erb,
# app/views/pwa/service-worker.js, app/javascript/offline_config.js, the
# outbox Stimulus controller, config/initializers/offline.rb -- and wires
# them in: the two PWA routes, the import map pins, the layout's manifest
# link, change stream and offline indicator, the conflict rescue in
# ApplicationController.
#
# `rusp build` compiles the offline layer in only for an app that has those
# files or calls Rusp.offline (offline_used?): lib/rusp/offline/*, the
# manifest template and the service worker's sources (build/offline.rb).
# Any other app's build is what it was without this file.
module RuspCLI
  OFFLINE_SW = <<~'JS'
    // The app's service worker, served at /service-worker (config/routes.rb).
    // Rusp loads its offline runtime and app/javascript/offline_config.js
    // first; this line turns on the caching and the outbox (docs/offline.md
    // in Rusp).
    RuspOffline.serviceWorker(self.RUSP_OFFLINE_CONFIG)

    // Handlers of your own go below, for example web push (Rusp::WebPush):
    //
    // self.addEventListener("push", (event) => {
    //   const { title, options } = event.data.json()
    //   event.waitUntil(self.registration.showNotification(title, options))
    // })
  JS

  OFFLINE_CONFIG = <<~'JS'
    // What the service worker keeps for offline reading and how the outbox
    // sends writes made offline (docs/offline.md in Rusp). The page imports
    // it (the outbox controller); the service worker gets it too, so keep it
    // one `export default` of plain values and functions, with no imports.
    export default {
      // Caching per route; the first rule that matches a GET wins. A match is
      // a path prefix, a RegExp, a function (url, request) or { accept, path }.
      // Strategies: network-first (timeout: ms before a kept copy is shown),
      // cache-first, stale-while-revalidate, network-only, cache-only. After
      // these come Rusp's: fingerprinted assets cache-first, pages
      // network-first, JSON stale-while-revalidate.
      routes: [
        // { match: "/admin", strategy: "network-only" },
        { match: { accept: "text/html" }, strategy: "network-first", timeout: 3000 },
        { match: { accept: "application/json" }, strategy: "stale-while-revalidate" },
      ],

      // Pages kept from the first visit on (the app's CSS, JavaScript, fonts
      // and icons are kept anyway), and the page shown for one never visited.
      precache: ["/"],
      offlinePage: null,

      outbox: {
        exclude: [],              // writes never queued, e.g. "/session"
        syncPath: "/rusp/sync",   // Rusp.offline's batch endpoint (null: one request each)
        retry: { base: 2000, max: 300000 },
      },

      // A replayed change met a newer version on the server (HTTP 409).
      // conflict: { label, url, fields (what was sent), server (the record now) }.
      // Return "client" to send yours again over theirs, "keep" to decide
      // later (RuspOffline.resolve(conflict.id, "server" | "client")),
      // anything else keeps the server's and tells the user.
      onConflict(conflict) {
        return "server"
      },
    }
  JS

  OFFLINE_CONTROLLER = <<~'JS'
    // The offline indicator and "Sync now" (rusp generate pwa; docs/offline.md
    // in Rusp). RuspOffline.page does the work -- the outbox, retries,
    // optimistic rows, conflicts -- and this controller shows its state:
    // change the words and the markup as you like.
    import { Controller } from "@hotwired/stimulus"
    import "rusp-offline"
    import config from "offline_config"

    export default class extends Controller {
      static targets = ["status", "button", "discard"]

      connect() {
        this.outbox = window.RuspOffline.page(config, { render: (state) => this.render(state) })
      }

      disconnect() {
        this.outbox.stop()
      }

      sync() {
        this.outbox.sync()
      }

      discard() {
        this.outbox.discardFailed()
      }

      render(state) {
        const parts = []
        if (!state.online) parts.push("Offline")
        if (state.syncing) parts.push("Syncing…")
        else if (state.pending) parts.push(`${state.pending} change${state.pending == 1 ? "" : "s"} waiting to sync`)
        if (state.failed) parts.push(`${state.failed} not saved`)
        if (state.message) parts.push(state.message)
        this.element.hidden = parts.length == 0
        if (this.hasStatusTarget) this.statusTarget.textContent = parts.join(" · ")
        if (this.hasButtonTarget) this.buttonTarget.hidden = !state.pending || !state.online || state.syncing
        if (this.hasDiscardTarget) this.discardTarget.hidden = !state.failed
      }
    }
  JS

  OFFLINE_INITIALIZER = <<~'RUBY'
    # Offline support (rusp generate pwa; docs/offline.md in Rusp): a write
    # carrying an Idempotency-Key runs once, the outbox replays in batches at
    # /rusp/sync, and after a replay the other tabs (turbo_stream_from
    # "rusp:offline" in the layout) refresh. Options: ttl: (seconds a key's
    # response is kept), sync:, broadcast:, slots:, response_bytes:.
    Rusp.offline
  RUBY

  OFFLINE_HEAD = "  <link rel=\"manifest\" href=\"<%= pwa_manifest_path %>\">\n" \
                 "  <meta name=\"theme-color\" content=\"#0b5cad\">\n" \
                 "  <%= turbo_stream_from \"rusp:offline\" %>\n"

  OFFLINE_BODY = "  <div id=\"outbox\" class=\"outbox\" data-controller=\"outbox\" data-turbo-permanent hidden>\n" \
                 "    <span data-outbox-target=\"status\"></span>\n" \
                 "    <button type=\"button\" data-outbox-target=\"button\" data-action=\"outbox#sync\" hidden>Sync now</button>\n" \
                 "    <button type=\"button\" data-outbox-target=\"discard\" data-action=\"outbox#discard\" hidden>Discard</button>\n" \
                 "  </div>\n"

  OFFLINE_CSS = "\n/* offline indicator and rows waiting to sync (rusp generate pwa) */\n" \
                ".outbox { position: fixed; bottom: 16px; left: 50%; transform: translateX(-50%); background: #1d1d1f; color: #fff; " \
                "padding: 8px 14px; border-radius: 999px; font-size: 14px; display: flex; gap: 10px; align-items: center; z-index: 50; }\n" \
                ".outbox[hidden] { display: none; }\n" \
                ".outbox button { padding: 4px 10px; font-size: 13px; }\n" \
                "html[data-offline] body { filter: saturate(0.6); }\n" \
                ".outbox-pending { opacity: 0.6; font-style: italic; }\n"

  # The web app manifest template (app/views/pwa/manifest.json.erb).
  #: (String) -> String
  def self.offline_manifest(name)
    title = camelize(name.gsub(/[^A-Za-z0-9_]/, "_"))
    "{\n" \
    "  \"name\": \"#{title}\",\n" \
    "  \"short_name\": \"#{title}\",\n" \
    "  \"icons\": [\n" \
    "    { \"src\": \"<%= asset_path \"icon.svg\" %>\", \"type\": \"image/svg+xml\", \"sizes\": \"any\" },\n" \
    "    { \"src\": \"<%= asset_path \"icon.svg\" %>\", \"type\": \"image/svg+xml\", \"sizes\": \"any\", \"purpose\": \"maskable\" }\n" \
    "  ],\n" \
    "  \"start_url\": \"/\",\n" \
    "  \"display\": \"standalone\",\n" \
    "  \"scope\": \"/\",\n" \
    "  \"description\": \"#{title}.\",\n" \
    "  \"theme_color\": \"#0b5cad\",\n" \
    "  \"background_color\": \"#fafafa\"\n" \
    "}\n"
  end

  # `rusp generate pwa` / `rusp generate offline`.
  def self.gen_pwa
    die("not a Rusp app (no config/routes.rb here)") unless File.exist?("config/routes.rb")
    write("app/views/pwa/manifest.json.erb", offline_manifest(app_name))
    write("app/views/pwa/service-worker.js", OFFLINE_SW)
    write("app/javascript/offline_config.js", OFFLINE_CONFIG)
    write("app/javascript/controllers/outbox_controller.js", OFFLINE_CONTROLLER)
    write("config/initializers/offline.rb", OFFLINE_INITIALIZER)
    add_route("  get \"/manifest.json\", to: \"rusp/pwa#manifest\", as: :pwa_manifest\n")
    add_route("  get \"/service-worker\", to: \"rusp/pwa#service_worker\", as: :pwa_service_worker\n")
    add_route("  cable \"/cable\"\n") unless File.read("config/routes.rb").match?(/^\s*cable\b/)
    offline_pins
    offline_layout
    offline_rescue
    css = "app/assets/stylesheets/application.css"
    if File.exist?(css) && !File.read(css).include?(".outbox")
      File.write(css, File.read(css) + OFFLINE_CSS)
      say "      append  #{css}"
    end
    say "\nOffline support is in. Next:\n" \
        "  - a model's lock_version column turns on conflict checks: add `<%= f.hidden_field :lock_version %>`\n" \
        "    to its form and permit :lock_version (docs/offline.md#conflicts)\n" \
        "  - forms can show a row before the server has it: data-offline-target, data-offline-template\n" \
        "    and data-offline-redirect (docs/offline.md#writing-offline)\n" \
        "  - bin/rusp build, open the app, go offline in the browser's devtools and try it"
  end

  # config/importmap.rb: Rusp's runtime and the config, for the outbox controller.
  def self.offline_pins
    path = "config/importmap.rb"
    unless File.exist?(path)
      say "        note  no config/importmap.rb: pin \"rusp-offline\" and \"offline_config\" in your JavaScript setup"
      return
    end
    src = File.read(path)
    add = +""
    add << "pin \"rusp-offline\", to: \"rusp-offline.js\"            # vendored with Rusp (docs/offline.md)\n" unless src.include?("\"rusp-offline\"")
    add << "pin \"offline_config\"\n" unless src.include?("\"offline_config\"")
    return if add.empty?
    File.write(path, src + (src.end_with?("\n") || src.empty? ? "" : "\n") + add)
    say "      append  #{path}"
  end

  # The layout: the manifest link and the change stream in <head>, the
  # indicator first in <body>; rusp.js applies the stream when Turbo is not
  # on the page.
  def self.offline_layout
    path = "app/views/layouts/application.html.erb"
    unless File.exist?(path)
      say "        note  no #{path}: add the manifest link, turbo_stream_from \"rusp:offline\" and the outbox element (docs/offline.md)"
      return
    end
    src = File.read(path)
    return if src.include?("pwa_manifest_path")
    head = OFFLINE_HEAD
    turbo = src.include?("turbo_include_tag") || (File.exist?("config/importmap.rb") && File.read("config/importmap.rb").include?("@hotwired/turbo"))
    head += "  <%= rusp_javascript_tag %>\n" unless turbo || src.include?("rusp_javascript_tag")
    out = src
    i = out.index("</head>")
    out = out[0, i].to_s + head + out[i..].to_s if i
    m = out.match(/<body[^>]*>\n?/)
    if m
      j = out.index(m[0].to_s).to_i + m[0].to_s.length
      out = out[0, j].to_s + OFFLINE_BODY + out[j..].to_s
    end
    File.write(path, out)
    say "      insert  #{path}"
  end

  # ApplicationController answers Rusp::StaleObjectError (lock_version) as a
  # conflict; an app without models gets the line when it has some.
  def self.offline_rescue
    path = "app/controllers/application_controller.rb"
    return unless File.exist?(path)
    src = File.read(path)
    return if src.include?("render_offline_conflict")
    unless Dir.exist?("app/models") && !Dir.glob("app/models/**/*.rb").empty? || !Dir.glob("db/migrate/*.rb").empty?
      say "        note  once the app has models, add to ApplicationController:\n" \
          "              rescue_from Rusp::StaleObjectError, with: :render_offline_conflict"
      return
    end
    m = src.match(/^class ApplicationController\b[^\n]*\n/)
    return if m.nil?
    j = src.index(m[0].to_s).to_i + m[0].to_s.length
    File.write(path, src[0, j].to_s + "  rescue_from Rusp::StaleObjectError, with: :render_offline_conflict\n" + src[j..].to_s)
    say "      insert  #{path}"
  end

  # ---- rusp build ----------------------------------------------------------------

  # Does the app use offline support: the PWA files, or Rusp.offline in its
  # code? RUSP_OFFLINE=1 forces the layer in.
  #: () -> bool
  def self.offline_used?
    return true if ENV["RUSP_OFFLINE"] == "1"
    return true if File.exist?("app/views/pwa/service-worker.js") || File.exist?("app/views/pwa/manifest.json.erb")
    app_source_match?(/\bRusp\.offline\b/)
  end

  # The PWA controller, for the dispatch generator (compile_dispatch).
  #: () -> Array[String]
  def self.offline_dispatch_files
    return [""].first(0) unless offline_used?
    [File.join(RUSP_HOME, "lib/rusp/offline/pwa_controller.rb")]
  end

  # The requires of the offline layer (before config/initializers, which
  # call Rusp.offline) and build/offline.rb.
  #: (String, String, String, bool) -> void
  def self.offline_requires(m, lib, root, uses_db)
    return unless offline_used?
    m << "require_relative #{File.join(lib, "rusp/offline/offline").dump}\n"
    m << "require_relative #{File.join(lib, "rusp/offline/pwa_controller").dump}\n"
    m << "require_relative #{File.join(lib, "rusp/offline/conflicts").dump}\n" if uses_db
    compile_offline
    m << "require_relative #{File.join(root, "build/offline").dump}\n"
  end

  # build/offline.rb: the manifest template as a method, the service
  # worker's sources (the config as a classic script, the app's file).
  def self.compile_offline
    mf = "app/views/pwa/manifest.json.erb"
    msrc = File.exist?(mf) ? File.read(mf) : "{\n  \"name\": #{camelize(app_name.gsub(/[^A-Za-z0-9_]/, "_")).dump},\n  \"start_url\": \"/\",\n  \"display\": \"standalone\",\n  \"scope\": \"/\"\n}\n"
    sw = "app/views/pwa/service-worker.js"
    swsrc = File.exist?(sw) ? File.read(sw) : "RuspOffline.serviceWorker(self.RUSP_OFFLINE_CONFIG)\n"
    cf = "app/javascript/offline_config.js"
    csrc = "self.RUSP_OFFLINE_CONFIG = {};\n"
    if File.exist?(cf)
      raw = File.read(cf)
      die("#{cf}: the service worker loads it as a plain script; keep it free of import lines") if raw.match?(/^\s*import\s/)
      die("#{cf}: expected `export default { ... }`") unless raw.match?(/^export default\s/)
      csrc = raw.sub(/^export default\s+/, "self.RUSP_OFFLINE_CONFIG = ")
    end
    if File.exist?(sw) && File.exist?("config/importmap.rb") && !File.read("config/importmap.rb").include?("\"rusp-offline\"")
      die("config/importmap.rb: pin \"rusp-offline\", to: \"rusp-offline.js\" (the service worker loads Rusp's runtime from it)")
    end
    code = +"# Generated by `rusp build` from app/views/pwa and #{cf}. Do not edit.\n"
    code << "class Rusp::Controller\n  #: (String) -> String\n  def rusp_pwa_manifest(__o)\n"
    code << compile_erb(msrc, mf, "view", "pwa.manifest", true)
    code << "    __o\n  end\nend\n\n"
    code << "Rusp::Offline.sources(#{csrc.dump}, #{swsrc.dump})\n"
    code << "Rusp::CONTROLLERS[\"Rails::PwaController\"] = Rusp::PwaController\n"
    File.write("build/offline.rb", code)
  end
end
