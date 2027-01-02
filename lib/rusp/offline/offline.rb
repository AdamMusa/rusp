# Offline support: what lets a page keep working without the network and
# catch up when it comes back (docs/offline.md).
#
#   # config/initializers/offline.rb (rusp generate pwa writes it)
#   Rusp.offline                                  # the defaults below
#   Rusp.offline ttl: 2 * 86_400, sync: "/rusp/sync", broadcast: "rusp:offline"
#
# It adds, as one middleware:
#
# * Idempotency-Key: a POST, PUT, PATCH or DELETE that carries the header is
#   run once. The first request with a key claims it in a table shared by
#   every worker (lib/rusp/offline/idempotency.rb) and its response is kept
#   for `ttl` seconds; a request repeating the key gets that response again
#   (with `Idempotent-Replayed: true`) without running, a request still
#   running under the key a 409, and a different request under a used key a
#   422. Responses of 500 and above, 429s and requests the server parks for
#   a retry are not kept: the key can run again.
# * The batch endpoint (`sync:`): POST {"requests": [...]} runs each request
#   in turn through the app (and so through the key table) and answers
#   their results in one JSON document. The outbox replays through it.
# * Change broadcasts (`broadcast:`): after a replayed write succeeds, a
#   Turbo Stream `refresh` goes to that stream, so the other tabs and
#   devices showing the app (`turbo_stream_from "rusp:offline"` in the
#   layout) load the change.
#
# The page side (the service worker, the outbox, the conflict handler) is
# lib/rusp/assets/rusp-offline.js; the PWA files are served by
# Rusp::PwaController (lib/rusp/offline/pwa_controller.rb).
require_relative "idempotency"

module Rusp
  class OfflineSettings
    attr_reader :store #: Rusp::IdempotencyStore?
    attr_reader :ttl_ms #: Integer
    attr_reader :run_ms #: Integer
    attr_reader :sync_path #: String
    attr_reader :stream #: String
    attr_reader :batch_max #: Integer

    #: (Rusp::IdempotencyStore?, Integer, Integer, String, String, Integer) -> void
    def initialize(store, ttl_ms, run_ms, sync_path, stream, batch_max)
      @store = store
      @ttl_ms = ttl_ms
      @run_ms = run_ms
      @sync_path = sync_path
      @stream = stream
      @batch_max = batch_max
    end
  end

  module Offline
    REFRESH = "<turbo-stream action=\"refresh\"></turbo-stream>"
    PRECACHED = %w[.css .js .mjs .woff2 .woff .ttf .svg .ico .webmanifest]
    SUB_HEADERS = %w[content-type accept x-csrf-token x-requested-with authorization]
    INHERITED = %w[cookie authorization x-csrf-token user-agent x-forwarded-for x-forwarded-proto x-forwarded-host x-real-ip origin]
    VERBS = %w[POST PUT PATCH DELETE]

    $rusp_offline = nil
    $rusp_offline_config_js = ""
    $rusp_offline_sw_js = ""
    $rusp_offline_sw = ""

    #: () -> Rusp::OfflineSettings?
    def self.settings
      $rusp_offline
    end

    # A positive Integer from the environment, else `fallback`.
    #: (String, Integer) -> Integer
    def self.env_int(name, fallback)
      v = ENV[name].to_s.strip
      return fallback if v.empty?
      n = v.to_i
      n > 0 ? n : fallback
    end

    # Two timestamps as the same instant, to the precision both carry
    # ("2026-12-26 10:00:00.123456" and "2026-12-26T10:00:00.123Z" match):
    # the `_updated_at` precondition (lib/rusp/offline/conflicts.rb).
    #: (String, String) -> bool
    def self.same_time?(a, b)
      x = a.delete("^0-9")
      y = b.delete("^0-9")
      n = x.size < y.size ? x.size : y.size
      return a == b if n < 14
      x[0, n] == y[0, n]
    end

    # The answer of the middleware itself (a refusal), as JSON.
    #: (Integer, String, String) -> Rusp::Response
    def self.refusal(status, message, retry_after)
      r = Response.new
      r.status = status
      r.content_type = "application/json; charset=utf-8"
      r.body = JSON.generate({ "error" => message, "status" => status })
      r.headers["Retry-After"] = retry_after unless retry_after.empty?
      # the 409 for a key still running: its after hook must leave the
      # other request's claim alone
      r.headers["X-Rusp-Idempotency"] = "running" if status == 409
      r
    end

    # The kept form of a response: "status content type\nName: value\n...\n\n"
    # (no line inside is empty, so the first blank line ends it).
    #: (Rusp::Response) -> String
    def self.head_of(response)
      s = +""
      s << response.status.to_s << " " << response.content_type.to_s.delete("\n") << "\n"
      response.headers.each do |k, v|
        next if k == "X-Request-Id" || k == "Date"
        s << k << ": " << v.delete("\n") << "\n"
      end
      s << "\n"
      s
    end

    # A kept response (IdempotencyStore#fetch) as a Response again; nil
    # when the bytes are not one.
    #: (String) -> Rusp::Response?
    def self.replay(data)
      return nil if data.bytesize < 4
      whole = data.byteslice(0, 1) == "F"
      rest = data.byteslice(1, data.bytesize - 1).to_s
      cut = rest.index("\n\n")
      return nil if cut.nil?
      lines = rest.byteslice(0, cut).to_s.split("\n")
      return nil if lines.empty?
      first = lines[0].to_s
      sp = first.index(" ")
      return nil if sp.nil?
      r = Response.new
      r.status = first[0, sp].to_s.to_i
      r.content_type = first[(sp + 1)..].to_s.dup.force_encoding(Encoding::UTF_8)
      h = r.headers
      i = 1
      while i < lines.size
        line = lines[i].to_s.dup.force_encoding(Encoding::UTF_8)
        sep = line.index(": ")
        h[line[0, sep].to_s] = line[(sep + 2)..].to_s if sep
        i += 1
      end
      h["Idempotent-Replayed"] = "true"
      h["X-Rusp-Replay-Truncated"] = "1" unless whole
      body = whole ? rest.byteslice(cut + 2, rest.bytesize - cut - 2).to_s : ""
      r.body = body.dup.force_encoding(Encoding::UTF_8)
      r
    end

    # Runs a key's request or answers for it (the middleware's before).
    #: (Rusp::Request, Rusp::OfflineSettings, Rusp::IdempotencyStore, String) -> Rusp::Response?
    def self.claim(request, s, st, key)
      fp = IdempotencyStore.fingerprint(request.request_method, request.target, request["authorization"].to_s, request.body)
      code = st.claim(key, fp, s.run_ms)
      return nil if code == IdempotencyStore::CLAIMED
      if code == IdempotencyStore::DONE
        r = Offline.replay(st.fetch(key))
        return r unless r.nil?
        return Offline.refusal(503, "the kept response for this Idempotency-Key expired; send the request again", "1")
      end
      return Offline.refusal(409, "a request with this Idempotency-Key is still running", "1") if code == IdempotencyStore::RUNNING
      return Offline.refusal(422, "this Idempotency-Key was used for a different request", "") if code == IdempotencyStore::MISMATCH
      return Offline.refusal(400, "the Idempotency-Key header must be 1 to 200 bytes", "") if code == IdempotencyStore::INVALID
      Offline.refusal(503, "too many requests running under Idempotency-Keys; try again", "1")
    end

    # Keeps or drops a key's response (the middleware's after).
    #: (Rusp::Request, Rusp::Response, Rusp::OfflineSettings, Rusp::IdempotencyStore, String) -> void
    def self.finish(request, response, s, st, key)
      if response.equal?(App::PARKED) || !response.stream.nil?
        st.release(key) # run again later (a parked write), or nothing to keep
        return
      end
      return if response.headers["X-Rusp-Idempotency"].to_s == "running" # the other request's claim
      code = response.status
      if code >= 500 || code == 429
        st.release(key)
        return
      end
      kept = st.complete(key, Offline.head_of(response), response.rusp_raw_body, s.ttl_ms)
      return if kept == 0 || code >= 400 || s.stream.empty?
      return if request["x-rusp-replay"].nil? || !request["x-rusp-batch"].nil?
      Rusp.broadcast(s.stream, REFRESH)
    end

    # Does a header value stay on its line?
    #: (String) -> bool
    def self.header_safe?(v)
      !v.include?("\r") && !v.include?("\n") && !v.include?("\0")
    end

    # POST <sync path> {"requests": [{"id", "method", "url", "headers", "body", "idempotency_key"}]}
    # -> {"results": [{"id", "status", "location", "content_type", "body", "replayed"}]}
    #: (Rusp::Request, Rusp::OfflineSettings) -> Rusp::Response
    def self.batch(request, s)
      doc = begin
        JSON.parse_untrusted(request.body)
      rescue JSON::ParserError
        nil
      end
      return Offline.refusal(400, "expected {\"requests\": [...]}", "") unless doc.is_a?(Hash)
      list = doc["requests"]
      return Offline.refusal(400, "expected {\"requests\": [...]}", "") unless list.is_a?(Array)
      return Offline.refusal(413, "at most #{s.batch_max} requests per batch", "") if list.size > s.batch_max
      results = [{ "id" => "" }]
      results.pop
      changed = false
      list.each do |item|
        res = item.is_a?(Hash) ? Offline.batch_one(request, s, item) : Offline.batch_error("", 400, "not an object")
        code = res["status"].to_s.to_i
        changed = true if code >= 200 && code < 400 && res["replayed"].to_s != "true"
        results << res
      end
      Rusp.broadcast(s.stream, REFRESH) if changed && !s.stream.empty?
      r = Response.new
      r.content_type = "application/json; charset=utf-8"
      r.body = JSON.generate({ "results" => results })
      r
    end

    #: (String, Integer, String) -> Hash[String, String]
    def self.batch_error(id, status, message)
      { "id" => id, "status" => status.to_s, "location" => "", "content_type" => "application/json; charset=utf-8",
        "body" => JSON.generate({ "error" => message, "status" => status }), "replayed" => "false" }
    end

    # One request of a batch, run through the whole app (middleware,
    # routing, CSRF, the action) as if it had come on its own, with the
    # batch's cookies and credentials.
    #: (Rusp::Request, Rusp::OfflineSettings, untyped) -> Hash[String, String]
    def self.batch_one(outer, s, item)
      id = item["id"].to_s
      verb = item["method"].to_s.upcase
      url = item["url"].to_s
      return Offline.batch_error(id, 400, "method must be POST, PUT, PATCH or DELETE") unless VERBS.include?(verb)
      if !url.start_with?("/") || url.start_with?("//") || url.match?(/[\s\x00-\x1f]/) || url.split("?").first.to_s == s.sync_path
        return Offline.batch_error(id, 400, "url must be a path of this app")
      end
      body = item["body"].to_s
      key = item["idempotency_key"].to_s
      return Offline.batch_error(id, 400, "bad idempotency_key") unless key.empty? || (Offline.header_safe?(key) && key.bytesize <= 200)
      head = +"#{verb} #{url} HTTP/1.1\r\nHost: #{outer.host.to_s}\r\n"
      given = item["headers"]
      seen = [""]
      seen.pop
      if given.is_a?(Hash)
        given.each do |k, v|
          name = k.to_s.downcase
          val = v.to_s
          next unless SUB_HEADERS.include?(name) && Offline.header_safe?(val)
          head << name << ": " << val << "\r\n"
          seen << name
        end
      end
      INHERITED.each do |name|
        next if seen.include?(name)
        v = outer[name]
        head << name << ": " << v << "\r\n" if v && Offline.header_safe?(v)
      end
      head << "idempotency-key: " << key << "\r\n" unless key.empty?
      head << "x-rusp-replay: 1\r\nx-rusp-batch: 1\r\n"
      head << "content-length: " << body.bytesize.to_s << "\r\n\r\n"
      parser = Parser.new(1 << 30, 1 << 30)
      req = parser.parse((head + body).b, 0)
      return Offline.batch_error(id, 400, "the request could not be read") if req.nil?
      res = APP.call(req)
      return Offline.batch_error(id, 503, "busy; send it again") if res.equal?(App::PARKED)
      res.materialize_stream unless res.stream.nil?
      text = res.body.to_s.dup.force_encoding(Encoding::UTF_8)
      text = text.scrub("?") unless text.valid_encoding?
      text = text[0, 65_536].to_s if text.bytesize > 65_536
      replayed = res.headers["Idempotent-Replayed"].to_s == "true"
      { "id" => id, "status" => res.status.to_s, "location" => res.headers["Location"].to_s,
        "content_type" => res.content_type.to_s, "body" => text, "replayed" => replayed ? "true" : "false" }
    end

    # ---- the PWA files ---------------------------------------------------------------

    # app/javascript/offline_config.js (as a classic script) and
    # app/views/pwa/service-worker.js, embedded by `rusp build` (tmp/rusp/offline.rb).
    #: (String, String) -> void
    def self.sources(config_js, sw_js)
      $rusp_offline_config_js = config_js
      $rusp_offline_sw_js = sw_js
      $rusp_offline_sw = ""
    end

    # The service worker as served: the app's assets to keep (their
    # fingerprinted names), Rusp's runtime, the config, the app's file.
    # Made once per process; it changes whenever an asset does, so the
    # browser installs the new worker after a deploy.
    #: () -> String
    def self.service_worker_js
      done = $rusp_offline_sw
      return done unless done.empty?
      urls = [""]
      urls.pop
      ASSET_PATHS.each do |_plain, fp|
        ext = File.extname(fp).downcase
        urls << Rusp.with_asset_host(fp) if PRECACHED.include?(ext) && !fp.start_with?("/rusp/")
      end
      urls.sort!
      body = +""
      body << "self.RUSP_PRECACHE = " << JSON.generate(urls) << ";\n"
      body << "importScripts(" << JSON.generate(Rusp.asset_path("/rusp-offline.js")) << ");\n"
      body << $rusp_offline_config_js << "\n" << $rusp_offline_sw_js << "\n"
      version = Digest::SHA256.hexdigest(body)[0, 16].to_s
      out = +"// Served by Rusp (app/views/pwa/service-worker.js, app/javascript/offline_config.js).\n"
      out << "self.RUSP_OFFLINE_VERSION = " << JSON.generate(version) << ";\n" << body
      $rusp_offline_sw = out
      out
    end
  end

  # The middleware Rusp.offline adds.
  class OfflineMiddleware < Middleware
    #: (Rusp::OfflineSettings) -> void
    def initialize(settings)
      @settings = settings
    end

    #: (Rusp::Request) -> Rusp::Response?
    def before(request)
      verb = request.request_method
      return nil if verb == "GET" || verb == "HEAD" || verb == "OPTIONS"
      s = @settings
      return Offline.batch(request, s) if verb == "POST" && !s.sync_path.empty? && request.path == s.sync_path
      st = s.store
      return nil if st.nil?
      key = request["idempotency-key"]
      return nil if key.nil? || key.empty?
      Offline.claim(request, s, st, key)
    end

    #: (Rusp::Request, Rusp::Response) -> void
    def after(request, response)
      verb = request.request_method
      return if verb == "GET" || verb == "HEAD" || verb == "OPTIONS"
      s = @settings
      st = s.store
      return if st.nil?
      key = request["idempotency-key"]
      return if key.nil? || key.empty?
      Offline.finish(request, response, s, st, key)
    end
  end

  # Turns offline support on (config/initializers/offline.rb). ttl: seconds a
  # key's response is kept (RUSP_IDEMPOTENCY_TTL); slots and response_bytes
  # size the key table (RUSP_IDEMPOTENCY_SLOTS, RUSP_IDEMPOTENCY_BYTES);
  # sync: the batch endpoint's path ("" for none); broadcast: the stream
  # told after a replayed write ("" for none); idempotency: false leaves
  # keys to the app.
  def self.offline(idempotency: true, ttl: 86_400, sync: "/rusp/sync", broadcast: "rusp:offline", slots: 4096,
                   response_bytes: 8192, batch: 100)
    return nil unless $rusp_offline.nil?
    store = nil
    if idempotency
      st = IdempotencyStore.new(Offline.env_int("RUSP_IDEMPOTENCY_SLOTS", slots.to_i),
                                Offline.env_int("RUSP_IDEMPOTENCY_BYTES", response_bytes.to_i))
      raise Error, "Rusp.offline: the Idempotency-Key table could not be mapped" unless st.ready?
      store = st
    end
    ttl_ms = Offline.env_int("RUSP_IDEMPOTENCY_TTL", ttl.to_i) * 1000
    s = OfflineSettings.new(store, ttl_ms, 60_000, sync.to_s, broadcast.to_s, batch.to_i)
    $rusp_offline = s
    Rusp.use(OfflineMiddleware.new(s))
    nil
  end
end
